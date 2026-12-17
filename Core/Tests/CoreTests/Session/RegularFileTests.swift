// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Testing
@testable import Core

@Suite("Regular file", .timeLimit(.minutes(1)), .onOwnThreads)
struct RegularFileTests {
    private static func makeFolder() throws -> URL {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("regular-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        let real = try #require(realpath(made.path, nil))
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    private static func descriptors(at path: String) -> Int {
        var found = 0
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else {
                continue
            }
            let length = buffer.firstIndex(of: 0) ?? buffer.count
            if String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self) == path {
                found += 1
            }
        }
        return found
    }

    private static func result(_ path: String, upTo limit: Int) -> Result<[UInt8], RegularFile.Problem> {
        Result { try RegularFile.read(path, upTo: limit) }.mapError { $0 as! RegularFile.Problem }
    }

    @Test("Reads a file of the size of the limit")
    func readsUpToTheLimit() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("ten")
        try Data("0123456789".utf8).write(to: file)

        #expect(try RegularFile.read(file.path, upTo: 10) == Array("0123456789".utf8))
        #expect(Self.descriptors(at: file.path) == 0)
    }

    @Test("Refuses a file one byte over the limit")
    func refusesOverTheLimit() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("ten")
        try Data("0123456789".utf8).write(to: file)

        #expect(Self.result(file.path, upTo: 9) == .failure(.tooLarge))
        #expect(Self.descriptors(at: file.path) == 0)
    }

    @Test("Reads an empty file as no bytes")
    func readsEmpty() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("empty")
        try Data().write(to: file)

        #expect(try RegularFile.read(file.path, upTo: 0) == [])
    }

    @Test("Says a path that is not there is missing, a dangling link included")
    func saysMissing() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("dangling").path, withDestinationPath: "nowhere")

        #expect(Self.result(folder.appendingPathComponent("absent").path, upTo: 10) == .failure(.missing))
        #expect(Self.result(folder.appendingPathComponent("dangling").path, upTo: 10) == .failure(.missing))
    }

    @Test("Refuses a folder")
    func refusesAFolder() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(Self.result(folder.path, upTo: 10) == .failure(.notRegular))
        #expect(Self.descriptors(at: folder.path) == 0)
    }

    @Test("Refuses a named pipe nobody writes to without waiting for a writer")
    func refusesAPipe() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let pipe = folder.appendingPathComponent("pipe").path
        try #require(mkfifo(pipe, 0o600) == 0)

        let done = Latch<Result<[UInt8], RegularFile.Problem>>()
        Thread.detachNewThread {
            done.set(Self.result(pipe, upTo: 10))
        }
        let answer = done.wait(until: Date(timeIntervalSinceNow: 10))
        if answer == nil {
            // A reader stuck opening the pipe is let go by a writer, so the test fails without hanging.
            let writer = open(pipe, O_WRONLY | O_NONBLOCK)
            if writer >= 0 {
                close(writer)
            }
        }

        #expect(answer == .failure(.notRegular))
        _ = done.wait(until: Date(timeIntervalSinceNow: 10))
        #expect(Self.descriptors(at: pipe) == 0)
    }

    @Test("Follows a symbolic link to a regular file")
    func followsALink() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("target")
        try Data("hello".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "target")

        #expect(try RegularFile.read(folder.appendingPathComponent("link").path, upTo: 10) == Array("hello".utf8))
        #expect(Self.descriptors(at: file.path) == 0)
    }

    @Test("Refuses a path with a NUL without opening the shorter path before it")
    func refusesANul() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("short")
        try Data("secret".utf8).write(to: file)

        #expect(Self.result(file.path + "\0.json", upTo: 10) == .failure(.failed(errno: EINVAL)))
    }

    @Test("Says why it cannot open a file it may not read")
    func saysWhyItCannotOpen() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("closed")
        try Data("x".utf8).write(to: file)
        try #require(chmod(file.path, 0o200) == 0)

        #expect(Self.result(file.path, upTo: 10) == .failure(.failed(errno: EACCES)))
    }
}
