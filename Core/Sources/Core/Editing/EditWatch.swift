// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Dispatch
import Foundation

/// Tells when the file of a copy has been saved and then left quiet.
///
/// It watches `file/` (a file put in, renamed or taken away) and `file/<name>` (a write, a change of its attributes, the
/// file taken away) with `kqueue`, on a queue of its own, and attaches to the name again whenever another file takes its
/// place. Both are opened only to be told of their changes (`O_EVTONLY`), from the open `file/` and never following a
/// link. It reads nothing and changes nothing: what was saved is for `EditCopy.snapshot()` to say.
public final class EditWatch: Sendable {
    /// How long nothing has to change before a save counts as ended.
    public static let quiet: Duration = .milliseconds(300)

    /// How long changes without a pause last before `onBusy`.
    public static let stillSaving: Duration = .seconds(5)

    private let watcher: Watcher

    /// Watches `file/` and `file/<name>` with `kqueue`, attaching again to the name whenever the file is replaced or removed.
    ///
    /// `onChange` is called on the first change after a quiet spell, before the wait; `onQuiet` once `quiet` passes with
    /// no change after one or more; `onBusy` once, after `stillSaving` of changes without a pause. Never calls back on
    /// the main thread, and never twice at once.
    public convenience init(
        _ copy: EditCopy, onChange: @escaping @Sendable () -> Void = {}, onQuiet: @escaping @Sendable () -> Void,
        onBusy: @escaping @Sendable () -> Void
    ) {
        self.init(copy, onChange: onChange, onQuiet: onQuiet, onBusy: onBusy, beforeQuiet: {})
    }

    /// Watches as the public one does, and calls `beforeQuiet` when a wait ends, before looking again at the file.
    init(
        _ copy: EditCopy, onChange: @escaping @Sendable () -> Void = {}, onQuiet: @escaping @Sendable () -> Void,
        onBusy: @escaping @Sendable () -> Void, beforeQuiet: @escaping @Sendable () -> Void
    ) {
        watcher = Watcher(
            files: copy.fileFolder, name: copy.record.name.bytes, onChange: onChange, onQuiet: onQuiet, onBusy: onBusy,
            beforeQuiet: beforeQuiet
        )
        watcher.start()
    }

    deinit {
        watcher.stop()
    }

    /// Stops watching: no call starts once this returns, and what it opened is closed right after.
    ///
    /// It waits for a call under way to end, unless it is made from that call: a call must never wait for the thread
    /// that cancels.
    public func cancel() {
        watcher.stop()
    }
}

/// The state of a watch, used only on its own queue.
private final class Watcher: @unchecked Sendable {
    /// What a look at a file saw: enough to tell that it changed in any way.
    struct Stamp: Equatable {
        let identity: LocalIdentity
        let size: off_t
        let modified: Int
        let modifiedNanoseconds: Int
        let changed: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            identity = LocalIdentity(info)
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    /// What a look at `file/<name>` and at `file/` saw.
    struct Look: Equatable {
        var file: Stamp?
        var folder: Stamp?
    }

    static let quiet = nanoseconds(EditWatch.quiet)
    static let stillSaving = nanoseconds(EditWatch.stillSaving)
    static var folderEvents: DispatchSource.FileSystemEvent { [.write, .rename, .delete] }
    static var fileEvents: DispatchSource.FileSystemEvent { [.write, .extend, .attrib, .delete, .rename, .link, .revoke] }

    private let files: LocalFolder
    private let name: [UInt8]
    private let onChange: @Sendable () -> Void
    private let onQuiet: @Sendable () -> Void
    private let onBusy: @Sendable () -> Void
    private let beforeQuiet: @Sendable () -> Void
    private let queue = DispatchQueue(label: "edit watch")
    private let onItsQueue = DispatchSpecificKey<Bool>()

    private var folder: DispatchSourceFileSystemObject?
    private var file: DispatchSourceFileSystemObject?
    private var attached: LocalIdentity?
    private var timer: DispatchSourceTimer?
    private var seen = Look()
    // When the changes without a pause began, in nanoseconds of `DispatchTime`.
    private var burst: UInt64?
    private var toldBusy = false
    private var stopped = false

    init(
        files: LocalFolder, name: [UInt8], onChange: @escaping @Sendable () -> Void, onQuiet: @escaping @Sendable () -> Void,
        onBusy: @escaping @Sendable () -> Void, beforeQuiet: @escaping @Sendable () -> Void
    ) {
        self.files = files
        self.name = name
        self.onChange = onChange
        self.onQuiet = onQuiet
        self.onBusy = onBusy
        self.beforeQuiet = beforeQuiet
        queue.setSpecific(key: onItsQueue, value: true)
    }

    /// Opens `file/` and `file/<name>` to be told of their changes, before it returns.
    func start() {
        queue.sync {
            let descriptor = openat(files.descriptor, ".", O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
            if descriptor >= 0 {
                folder = source(on: descriptor, for: Self.folderEvents)
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [self] in waited() }
            timer.schedule(deadline: .distantFuture)
            timer.resume()
            self.timer = timer
            seen = look()
            follow(seen.file?.identity)
        }
    }

    /// Cancels the timer and the sources, whose descriptors close as their cancelling ends.
    func stop() {
        onQueue {
            guard !stopped else {
                return
            }
            stopped = true
            timer?.cancel()
            timer = nil
            file?.cancel()
            file = nil
            attached = nil
            folder?.cancel()
            folder = nil
        }
    }

    private func onQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: onItsQueue) == true {
            body()
        } else {
            queue.sync(execute: body)
        }
    }

    // A source for a descriptor opened to watch, which closes it once cancelled.
    private func source(on descriptor: Int32, for events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject {
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: queue)
        source.setEventHandler { [self] in changed() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    // Attaches to the file that has the name now, unless it is the one attached to: one put in its place is another.
    private func follow(_ there: LocalIdentity?) {
        if let attached, attached == there {
            return
        }
        file?.cancel()
        file = nil
        attached = nil
        // A named pipe would wait for a writer without O_NONBLOCK.
        let descriptor = EditCopy.withName(name) { openat(files.descriptor, $0, O_EVTONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else {
            return
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            close(descriptor)
            return
        }
        attached = LocalIdentity(info)
        file = source(on: descriptor, for: Self.fileEvents)
    }

    private func look() -> Look {
        var info = stat()
        let file = EditCopy.withName(name) { fstatat(files.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0 ? Stamp(info) : nil
        let folder = fstat(files.descriptor, &info) == 0 ? Stamp(info) : nil
        return Look(file: file, folder: folder)
    }

    // Takes a change: attaches again if the file is another, starts the wait over, says the first change of a burst at
    // once, and says when saving goes on too long.
    private func changed() {
        guard !stopped else {
            return
        }
        seen = look()
        follow(seen.file?.identity)
        let now = DispatchTime.now()
        let began = burst ?? now.uptimeNanoseconds
        let first = burst == nil
        burst = began
        timer?.schedule(deadline: now + .nanoseconds(Self.quiet), leeway: .milliseconds(10))
        if first {
            deliver(onChange)
        }
        if !toldBusy, now.uptimeNanoseconds - began >= UInt64(Self.stillSaving) {
            toldBusy = true
            deliver(onBusy)
        }
    }

    // Ends a wait: a change not yet heard, seen by looking again, starts it over; otherwise the save has ended.
    private func waited() {
        guard !stopped else {
            return
        }
        beforeQuiet()
        guard look() == seen else {
            changed()
            return
        }
        burst = nil
        toldBusy = false
        deliver(onQuiet)
    }

    private func deliver(_ call: @escaping @Sendable () -> Void) {
        guard !stopped else {
            return
        }
        call()
    }

    private static func nanoseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
    }
}
