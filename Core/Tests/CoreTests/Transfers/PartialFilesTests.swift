// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

private func text(_ name: FileName) -> String {
    String(decoding: name.bytes, as: UTF8.self)
}

@Suite("Partial files: their names and the mark to resume them")
struct PartialFilesTests {
    @Test("Hashes bytes with FNV-1a of 64 bits, the same in every run")
    func hashesWithFNV() {
        #expect(StableHash.fnv1a64([]) == 0xcbf2_9ce4_8422_2325)
        #expect(StableHash.fnv1a64(Array("a".utf8)) == 0xaf63_dc4c_8601_ec8c)
    }

    @Test("Names a local partial file after its file, with .part at the end")
    func namesALocalPartialFile() {
        #expect(text(PartialName.local(for: name("x.zip"))) == "x.zip.part")
    }

    @Test("Gives a local partial file a short name when the long one would pass 255 bytes")
    func shortensALocalName() {
        let long = name(String(repeating: "a", count: 251))
        let short = text(PartialName.local(for: long))
        #expect(short.hasPrefix(".sftp-"))
        #expect(short.hasSuffix(".part"))
        #expect(short.count == 6 + 16 + 5)
        #expect(PartialName.local(for: long) == PartialName.local(for: long))
        #expect(text(PartialName.local(for: name(String(repeating: "a", count: 250)))) == String(repeating: "a", count: 250) + ".part")
    }

    @Test("Gives other names for a local partial file when the first one is taken by something else")
    func givesOtherLocalNames() {
        #expect(text(PartialName.local(for: name("x.zip"), attempt: 0)) == "x.zip.part")
        #expect(text(PartialName.local(for: name("x.zip"), attempt: 1)) == "x.zip.1.part")
        #expect(text(PartialName.local(for: name("x.zip"), attempt: 2)) == "x.zip.2.part")
        let long = name(String(repeating: "a", count: 249))
        let other = text(PartialName.local(for: long, attempt: 1))
        #expect(other.hasPrefix(".sftp-") && other.hasSuffix(".part"))
        #expect(PartialName.local(for: long, attempt: 1) != PartialName.local(for: long, attempt: 2))
    }

    @Test("Names a temporary file on the server hidden, with the mark of the original")
    func namesARemoteTemporaryFile() {
        #expect(text(PartialName.remote(for: name("c.php"), marker: 0xAB)) == ".c.php.00000000000000ab.part")
    }

    @Test("Gives a temporary file on the server a short name that still changes with the mark")
    func shortensARemoteName() {
        let long = name(String(repeating: "b", count: 233))
        let first = text(PartialName.remote(for: long, marker: 1))
        #expect(first.hasPrefix(".sftp-") && first.hasSuffix(".part") && first.count == 27)
        #expect(PartialName.remote(for: long, marker: 1) != PartialName.remote(for: long, marker: 2))
        #expect(text(PartialName.remote(for: name(String(repeating: "b", count: 232)), marker: 1)).count == 255)
    }

    @Test("Writes the mark of a partial file as 20 bytes, big-endian, and reads it back")
    func writesTheMark() {
        let record = ResumeRecord(size: 0x0102_0304_0506_0708, modified: 0x0A0B_0C0D, safe: 0x1112_1314_1516_1718)
        #expect(record.bytes == [1, 2, 3, 4, 5, 6, 7, 8, 0x0A, 0x0B, 0x0C, 0x0D, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18])
        #expect(ResumeRecord(bytes: record.bytes) == record)
    }

    @Test("Refuses a mark of 19 or 21 bytes")
    func refusesAMarkOfTheWrongSize() {
        #expect(ResumeRecord(bytes: Array(repeating: 0, count: 19)) == nil)
        #expect(ResumeRecord(bytes: Array(repeating: 0, count: 21)) == nil)
    }
}
