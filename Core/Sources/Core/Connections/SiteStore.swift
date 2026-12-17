// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// Why the store did not write a change.
public enum SiteStoreError: Error, Equatable, Sendable {
    /// The file of sites was written by a newer app, and it is never touched.
    case newerVersion
    /// The file of sites could not be read whole and could not be moved aside, so nothing was written over it.
    case cannotSetAside
    /// The folder or a file could not be made or written, with this `errno`.
    case cannotWrite(errno: Int32)
    /// The file already holds as many sites as it is read with, so a new one was not added.
    case full
    /// The file with the change would have more bytes than a file is read with, so it was not written.
    case tooLarge
    /// Another program, which does not take the lock of the folder, wrote the file each time the change was about to be
    /// written, so it was not.
    case changedMeanwhile
    /// Another store kept the lock of the folder for the second a change asks for it, so nothing was written.
    case busy
}

/// Keeps the saved sites and the recent entries in two files of a folder of this Mac.
///
/// Every change reads the file again, applies itself and writes a new file in place of the old
/// one, so a site another store added since this one last loaded is kept. A change holds the lock of
/// the folder from reading to renaming, so two stores never change a file at once; the lock is asked
/// for without waiting, a few times in a second, and a change that does not get it writes nothing.
/// Reading to show takes no lock. If a program that takes no lock wrote the file between the reading
/// and the writing, the change is made again on what it wrote. A file
/// that was not understood is never written over: one of a newer version is left as it is, and one
/// that could not be read whole is moved aside before the first change. A file that is a link to a
/// regular file is written where the link leads, and the link stays.
public final class SiteStore: Sendable {
    /// What was found in the file of sites.
    public enum SitesState: Equatable, Sendable {
        /// There is no file yet.
        case missing
        /// Read, with this many sites skipped because they did not pass their rules.
        case read(skipped: Int)
        /// It is not a regular file, it could not be read or it is not a file of sites.
        case unreadable
        /// It was written by a newer app, with this version.
        case newerVersion(Int)
    }

    /// A change to the saved sites.
    public enum Change: Sendable {
        /// Adds a site, or puts it in place of the one with its id.
        case put(SavedSite)
        /// Takes away the site with this id, if there is one.
        case remove(UUID)
    }

    /// The sites once a change was written, and where the file that was not understood was moved, if it was.
    public struct Applied: Equatable, Sendable {
        /// The sites in the file now, in its order.
        public let sites: [SavedSite]
        /// The path the file that was not understood was moved to.
        public let setAside: String?
    }

    /// The name of the file of saved sites.
    public static let sitesName = "sites.json"

    /// The name of the file of recent entries.
    public static let recentsName = "recents.json"

    // How many names a file set aside tries, the first without a number and then `-2` onwards.
    static let setAsideNumbers = 100

    /// How many times a change is made again on what another program wrote meanwhile, before it gives up.
    static let retries = 3

    /// The name of the file of the folder whose lock a change holds.
    public static let lockName = ".lock"

    /// The nanoseconds a change asks for the lock of the folder for, before it gives up: a second.
    static let lockPatience: UInt64 = 1_000_000_000

    /// The microseconds a change waits before it asks for the lock again: short, since another store holds it only for
    /// a few milliseconds and the lock goes to whoever asks first once it is let go.
    static let lockPause: useconds_t = 1_000

    /// The folder the two files are kept in.
    public let folder: URL

    private let now: @Sendable () -> Date
    private let beforeReplacing: @Sendable () -> Void

    /// Creates a store for a folder, which it makes when it first writes.
    public convenience init(folder: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.init(folder: folder, now: now, beforeReplacing: {})
    }

    // Takes what to do once a new file is written and before it takes the place of the old one, for a test to write
    // the old one meanwhile.
    init(folder: URL, now: @escaping @Sendable () -> Date, beforeReplacing: @escaping @Sendable () -> Void) {
        self.folder = folder
        self.now = now
        self.beforeReplacing = beforeReplacing
    }

    /// Returns the saved sites and what was found in their file.
    public func loadSites() -> (sites: [SavedSite], state: SitesState) {
        switch readSites(at: path(Self.sitesName)) {
        case .missing:
            ([], .missing)
        case .read(let sites, let skipped):
            (sites, .read(skipped: skipped))
        case .unreadable:
            ([], .unreadable)
        case .newer(let version):
            ([], .newerVersion(version))
        }
    }

    /// Returns the recent entries, or none if their file is missing or was not understood.
    public func loadRecents() -> RecentList {
        guard let bytes = try? RegularFile.read(path(Self.recentsName), upTo: SiteFile.maxBytes),
              let decoded = try? RecentList.decode(bytes)
        else {
            return RecentList()
        }
        return decoded.list
    }

    /// Reads the file of sites again, applies a change and writes the result in its place.
    ///
    /// - Throws: `SiteStoreError`.
    public func apply(_ change: Change) throws -> Applied {
        try makeFolder()
        let lock = try takeLock()
        defer { close(lock) }
        for _ in 0...Self.retries {
            let file = locate(Self.sitesName)
            let seen = Self.identity(of: file)
            var sites: [SavedSite]
            let settingAside: Bool
            switch readSites(at: file) {
            case .missing:
                sites = []
                settingAside = false
            case .read(let read, let skipped):
                sites = read
                settingAside = skipped > 0
            case .unreadable:
                sites = []
                settingAside = true
            case .newer:
                throw SiteStoreError.newerVersion
            }
            switch change {
            case .put(let site):
                if let index = sites.firstIndex(where: { $0.id == site.id }) {
                    sites[index] = site
                } else {
                    // One more would be skipped when the file is next read, and the file set aside.
                    guard sites.count < SiteFile.maxSites else {
                        throw SiteStoreError.full
                    }
                    sites.append(site)
                }
            case .remove(let id):
                sites.removeAll { $0.id == id }
            }
            let bytes = SiteFile.encode(sites)
            // A file the next reading would refuse whole is never written.
            guard bytes.count <= SiteFile.maxBytes else {
                throw SiteStoreError.tooLarge
            }
            if case .written(let setAside) = try write(bytes, to: file, ifStill: seen, settingAside: settingAside) {
                return Applied(sites: sites, setAside: setAside)
            }
        }
        throw SiteStoreError.changedMeanwhile
    }

    /// Reads the recent entries again, changes them and writes the result in their place.
    ///
    /// A file that was not understood is written over: the list makes itself again. One of a newer version is not.
    /// Twenty entries of the longest targets take less than 32 KiB, far from what the file is read with.
    ///
    /// - Throws: `SiteStoreError`.
    public func updateRecents(_ update: @Sendable (inout RecentList) -> Void) throws -> RecentList {
        try makeFolder()
        let lock = try takeLock()
        defer { close(lock) }
        for _ in 0...Self.retries {
            let file = locate(Self.recentsName)
            let seen = Self.identity(of: file)
            var list = RecentList()
            if let bytes = try? RegularFile.read(file, upTo: SiteFile.maxBytes) {
                do {
                    list = try RecentList.decode(bytes).list
                } catch SiteFile.Problem.newerVersion {
                    throw SiteStoreError.newerVersion
                } catch {
                    list = RecentList()
                }
            }
            update(&list)
            if case .written = try write(list.encoded(), to: file, ifStill: seen, settingAside: false) {
                return list
            }
        }
        throw SiteStoreError.changedMeanwhile
    }

    // MARK: - Reading

    private enum Read {
        case missing
        case read([SavedSite], skipped: Int)
        case unreadable
        case newer(Int)
    }

    private func readSites(at file: String) -> Read {
        let bytes: [UInt8]
        do {
            bytes = try RegularFile.read(file, upTo: SiteFile.maxBytes)
        } catch RegularFile.Problem.missing {
            return .missing
        } catch {
            return .unreadable
        }
        do {
            let decoded = try SiteFile.decode(bytes)
            return .read(decoded.sites, skipped: decoded.skipped)
        } catch SiteFile.Problem.newerVersion(let version) {
            return .newer(version)
        } catch {
            return .unreadable
        }
    }

    // MARK: - Writing

    private func path(_ name: String) -> String {
        folder.appendingPathComponent(name).path
    }

    // The file a name of the folder leads to: the regular file a link there leads to, so that the link stays; anything
    // else is the name itself, which writing makes a regular file, leaving whatever a link led to as it was.
    private func locate(_ name: String) -> String {
        let plain = path(name)
        var info = stat()
        guard stat(plain, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let real = realpath(plain, nil) else {
            return plain
        }
        defer { free(real) }
        return String(cString: real)
    }

    // What tells a file from another that took its place, or from itself written again, as `stat` says it.
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
    }

    // The identity of the file at a path, or `nil` if there is none.
    private static func identity(of file: String) -> Identity? {
        var info = stat()
        guard stat(file, &info) == 0 else {
            return nil
        }
        return Identity(
            device: info.st_dev,
            inode: info.st_ino,
            size: info.st_size,
            seconds: info.st_mtimespec.tv_sec,
            nanoseconds: info.st_mtimespec.tv_nsec
        )
    }

    // Whether a new file took the place of the old one, or another program wrote the old one after it was read.
    private enum Outcome {
        case written(setAside: String?)
        case changed
    }

    // Takes the lock of the folder, asking without waiting every millisecond for a second at most, and returns the
    // descriptor that holds it: closing it lets the lock go, and so does the end of the process. The file is opened only
    // if it is a regular file.
    private func takeLock() throws -> Int32 {
        let descriptor = open(path(Self.lockName), O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else {
            throw SiteStoreError.cannotWrite(errno: errno)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw SiteStoreError.cannotWrite(errno: EFTYPE)
        }
        let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + Self.lockPatience
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else {
                let failure = errno
                close(descriptor)
                throw SiteStoreError.cannotWrite(errno: failure)
            }
            guard clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline else {
                close(descriptor)
                throw SiteStoreError.busy
            }
            usleep(Self.lockPause)
        }
        return descriptor
    }

    private func makeFolder() throws {
        guard mkdir(folder.path, 0o700) == 0 || errno == EEXIST else {
            throw SiteStoreError.cannotWrite(errno: errno)
        }
    }

    // Writes a whole new file beside the old one and, if the old one is still the one that was read, moves it aside if
    // asked and only then puts the new one in its place; if another program wrote it meanwhile, writes nothing.
    private func write(_ bytes: [UInt8], to file: String, ifStill seen: Identity?, settingAside: Bool) throws -> Outcome {
        let temporary = try writeTemporary(bytes, beside: file)
        beforeReplacing()
        // A second barrier, for a program that does not take the lock: another store of this app is never here at the
        // same time. Between this look and the end of the rename (130 to 160 µs measured, up to 480) such a program
        // could still write the file.
        guard Self.identity(of: file) == seen else {
            unlink(temporary)
            return .changed
        }
        var setAside: String?
        if settingAside {
            do {
                setAside = try setAsideSites(file)
            } catch {
                unlink(temporary)
                throw error
            }
        }
        guard rename(temporary, file) == 0 else {
            let failure = errno
            unlink(temporary)
            throw SiteStoreError.cannotWrite(errno: failure)
        }
        return .written(setAside: setAside)
    }

    // Writes the bytes to a new file beside another that only its owner can read, forced to the disk.
    private func writeTemporary(_ bytes: [UInt8], beside file: String) throws -> String {
        let folder = (file as NSString).deletingLastPathComponent
        let name = (file as NSString).lastPathComponent
        let temporary = folder + "/." + name + "." + String(format: "%08x", UInt32.random(in: .min ... .max))
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else {
            throw SiteStoreError.cannotWrite(errno: errno)
        }
        var failure: Int32?
        var written = 0
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + written, $0.count - written) }
            if count < 0 {
                guard errno == EINTR else {
                    failure = errno
                    break
                }
                continue
            }
            written += count
        }
        if failure == nil, fsync(descriptor) != 0 {
            failure = errno
        }
        if close(descriptor) != 0, failure == nil {
            failure = errno
        }
        if let failure {
            unlink(temporary)
            throw SiteStoreError.cannotWrite(errno: failure)
        }
        return temporary
    }

    // Moves the file of sites to a name of its own beside it, never over another file, and returns its path.
    private func setAsideSites(_ file: String) throws -> String {
        let base = file + ".unreadable-" + stamp(now())
        for number in 1...Self.setAsideNumbers {
            let name = number == 1 ? base : base + "-\(number)"
            if renamex_np(file, name, UInt32(RENAME_EXCL)) == 0 {
                return name
            }
            guard errno == EEXIST else {
                throw SiteStoreError.cannotSetAside
            }
        }
        throw SiteStoreError.cannotSetAside
    }

    // Writes a date as `yyyyMMdd-HHmmss` in the time zone of this Mac.
    private func stamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d-%02d%02d%02d",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0
        )
    }
}
