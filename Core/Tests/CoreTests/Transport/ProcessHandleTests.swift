// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
import os
@testable import Core

@Suite("Process handle", .timeLimit(.minutes(1)), .onOwnThreads)
struct ProcessHandleTests {
    private func process(_ path: String, _ arguments: [String] = []) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        return process
    }

    @Test("Signals only a running process that has an identifier of its own", arguments: [
        (identifier: 4321, isRunning: true, expected: true),
        (identifier: 4321, isRunning: false, expected: false),
        (identifier: 0, isRunning: true, expected: false),
        (identifier: -1, isRunning: true, expected: false),
    ] as [(identifier: Int32, isRunning: Bool, expected: Bool)])
    func signalsOnlyRunningProcess(identifier: Int32, isRunning: Bool, expected: Bool) {
        #expect(ProcessHandle.isSafeToSignal(identifier, isRunning: isRunning) == expected)
    }

    @Test("Sends no signal to a process that was never launched")
    func sendsNothingBeforeLaunch() {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let handle = ProcessHandle(watching: process("/bin/sleep", ["30"])) { _, signal in
            sent.withLock { $0.append(signal) }
            return 0
        }

        handle.terminate()

        #expect(sent.withLock { $0 } == [])
        #expect(handle.waitForExit(upTo: 0.05) == nil)
    }

    @Test("Sends no signal to a process that has already ended")
    func sendsNothingAfterExit() throws {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let process = process("/usr/bin/true")
        let handle = ProcessHandle(watching: process) { _, signal in
            sent.withLock { $0.append(signal) }
            return 0
        }
        try process.run()
        endIfStuck(process)
        #expect(handle.waitForExit(upTo: 5) == .exited(0))

        handle.terminate()

        #expect(sent.withLock { $0 } == [])
    }

    @Test("Asks the process to end, and does not kill one that obeys")
    func doesNotKillObedientProcess() throws {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let process = process("/bin/sleep", ["30"])
        let handle = ProcessHandle(watching: process) { identifier, signal in
            sent.withLock { $0.append(signal) }
            return signal == SIGTERM ? kill(identifier, signal) : 0
        }
        try process.run()
        endIfStuck(process)

        handle.terminate()

        #expect(handle.waitForExit(upTo: 5) == .signaled(SIGTERM))
        Thread.sleep(forTimeInterval: ProcessHandle.killDelay + 0.5)
        #expect(sent.withLock { $0 } == [SIGTERM])
    }

    @Test("Comes back from ending a process only when the process is gone")
    func terminateAndWaitReturnsAfterExit() throws {
        let process = process("/bin/sleep", ["30"])
        let handle = ProcessHandle(watching: process)
        try process.run()
        endIfStuck(process)

        handle.terminateAndWait()

        #expect(!process.isRunning)
        #expect(handle.waitForExit(upTo: 0) == .signaled(SIGTERM))
    }

    @Test("Reports the identifier of the process it watches")
    func reportsIdentifier() throws {
        let process = process("/bin/sleep", ["30"])
        let handle = ProcessHandle(watching: process)
        try process.run()
        endIfStuck(process)
        defer { handle.terminate() }

        #expect(handle.identifier > 0)
        #expect(handle.identifier == process.processIdentifier)
    }

    @Test("Leads a group of its own once launched, as a process launched by this program does")
    func leadsGroup() throws {
        let process = process("/bin/sleep", ["30"])
        let handle = ProcessHandle(watching: process)
        try process.run()
        endIfStuck(process)
        defer { handle.terminateAndWait() }

        handle.noteLaunched()

        #expect(handle.leadsGroup)
        #expect(getpgid(process.processIdentifier) == process.processIdentifier)
    }

    @Test("Ends the process and what it launched, as a group, and returns once the process is gone")
    func endsGroup() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("process-group-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let child = folder.appendingPathComponent("child")
        let process = process("/bin/sh", ["-c", "/bin/sleep 30 & echo $! > \(FakeSSH.quoted(child.path)); wait"])
        let handle = ProcessHandle(watching: process)
        try process.run()
        endIfStuck(process)
        handle.noteLaunched()
        try #require(waitUntil { (try? String(contentsOf: child, encoding: .utf8))?.hasSuffix("\n") == true })
        let sleeper = try #require(Int32(try String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(sleeper, SIGKILL) }

        handle.terminateAndWait()

        #expect(!process.isRunning)
        #expect(FakeSSH.waitForEnd(of: sleeper))
    }

    @Test("Signals the group of a process that leads it, and the process alone when it does not", arguments: [true, false])
    func signalsGroupOnlyOfLeader(leads: Bool) throws {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let process = process("/bin/sleep", ["30"])
        let handle = ProcessHandle(watching: process, kill: { identifier, signal in
            sent.withLock { $0.append(identifier) }
            return kill(abs(identifier), signal)
        }, groupOf: { leads ? $0 : $0 + 1 })
        try process.run()
        endIfStuck(process)
        handle.noteLaunched()

        handle.terminateAndWait()

        let pid = process.processIdentifier
        #expect(sent.withLock { $0 } == [leads ? -pid : pid])
        #expect(handle.leadsGroup == leads)
    }

    @Test("Never signals a group before it knows the process leads it")
    func signalsAloneBeforeKnowingGroup() throws {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let process = process("/bin/sleep", ["30"])
        let handle = ProcessHandle(watching: process) { identifier, signal in
            sent.withLock { $0.append(identifier) }
            return kill(abs(identifier), signal)
        }
        try process.run()
        endIfStuck(process)

        handle.terminateAndWait()

        #expect(sent.withLock { $0 } == [process.processIdentifier])
    }

    @Test("Takes neither the first process nor a process with no identifier for a group to signal", arguments: [
        (identifier: 1, group: 1), (identifier: 0, group: 0), (identifier: -5, group: -5),
    ] as [(identifier: Int32, group: Int32)])
    func refusesSystemGroups(identifier: Int32, group: Int32) {
        #expect(!ProcessHandle.leads(identifier, group: group))
    }
}
