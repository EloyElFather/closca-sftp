// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Dispatch
import Foundation

/// Saves a file as each of several editors does.
enum FakeEditor {
    /// VS Code and vim: truncates the file and writes it, keeping its inode.
    case inPlace
    /// Xcode: writes a temporary file beside it, then renames it over the file.
    case replacing
    /// TextEdit: writes a temporary file beside it, exchanges the two, and removes the old one.
    case swapping
    /// Xcode, once: two replacements 115 ms apart, the first with the first half of the bytes.
    case replacingTwice
    /// Truncates the file and writes the first half of the bytes, waits, and writes the rest.
    case slowInPlace(pause: Duration)

    /// When one change to the disk began and ended, in nanoseconds of `DispatchTime`.
    struct Change: Equatable {
        let start: UInt64
        let end: UInt64
    }

    static let betweenTwoSaves: Duration = .milliseconds(115)

    /// Saves bytes to a path, and returns each of its changes to the disk in order.
    @discardableResult
    func save(_ bytes: [UInt8], to path: [UInt8]) throws -> [Change] {
        switch self {
        case .inPlace:
            return try Self.writeOver(path, [bytes])
        case .replacing:
            return try Self.replace(path, with: bytes)
        case .swapping:
            return try Self.swap(path, with: bytes)
        case .replacingTwice:
            let first = try Self.replace(path, with: Array(bytes.prefix(bytes.count / 2)))
            Self.sleep(Self.betweenTwoSaves)
            return try first + Self.replace(path, with: bytes)
        case .slowInPlace(let pause):
            let half = bytes.count / 2
            return try Self.writeOver(path, [Array(bytes.prefix(half)), Array(bytes.dropFirst(half))], pause: pause)
        }
    }

    static func sleep(_ duration: Duration) {
        let (seconds, attoseconds) = duration.components
        usleep(useconds_t(seconds * 1_000_000 + attoseconds / 1_000_000_000_000))
    }

    static func now() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    private static func changing(_ body: () throws -> Void) throws -> Change {
        let start = now()
        try body()
        return Change(start: start, end: now())
    }

    private static func check(_ result: Int32) throws {
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func text(_ path: [UInt8]) -> String {
        String(decoding: path, as: UTF8.self)
    }

    private static func writeAll(_ bytes: [UInt8], to descriptor: Int32) throws {
        var written = 0
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + written, $0.count - written) }
            guard count > 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            written += count
        }
    }

    // Truncates the file and writes each part, waiting between two of them.
    private static func writeOver(_ path: [UInt8], _ parts: [[UInt8]], pause: Duration = .zero) throws -> [Change] {
        var descriptor: Int32 = -1
        var changes = [try changing {
            descriptor = open(text(path), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
            try check(descriptor >= 0 ? 0 : -1)
        }]
        defer { close(descriptor) }
        for (index, part) in parts.enumerated() where !part.isEmpty {
            if index > 0 {
                sleep(pause)
            }
            changes.append(try changing { try writeAll(part, to: descriptor) })
        }
        return changes
    }

    // Writes a new file beside the one at the path, with a name of its own.
    private static func writeBeside(_ path: [UInt8], _ bytes: [UInt8]) throws -> (path: [UInt8], changes: [Change]) {
        let temporary = path + Array(".sb-\(UInt32.random(in: 0...UInt32.max))".utf8)
        var descriptor: Int32 = -1
        var changes = [try changing {
            descriptor = open(text(temporary), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            try check(descriptor >= 0 ? 0 : -1)
        }]
        defer { close(descriptor) }
        if !bytes.isEmpty {
            changes.append(try changing { try writeAll(bytes, to: descriptor) })
        }
        return (temporary, changes)
    }

    private static func replace(_ path: [UInt8], with bytes: [UInt8]) throws -> [Change] {
        let (temporary, changes) = try writeBeside(path, bytes)
        return try changes + [changing { try check(rename(text(temporary), text(path))) }]
    }

    private static func swap(_ path: [UInt8], with bytes: [UInt8]) throws -> [Change] {
        let (temporary, changes) = try writeBeside(path, bytes)
        return try changes + [
            changing { try check(renamex_np(text(temporary), text(path), UInt32(RENAME_SWAP))) },
            changing { try check(unlink(text(temporary))) },
        ]
    }
}
