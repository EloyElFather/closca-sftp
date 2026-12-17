// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser

struct FileModeTests {
    @Test("Tells the kind of file and writes the mode as ls does", arguments: [
        (0o040755, FileItem.Kind.directory, "drwxr-xr-x"),
        (0o100644, .file, "-rw-r--r--"),
        (0o120777, .link, "lrwxrwxrwx"),
        (0o060660, .other, "brw-rw----"),
        (0o020620, .other, "crw--w----"),
        (0o010644, .other, "prw-r--r--"),
        (0o140755, .other, "srwxr-xr-x"),
        (0o104755, .file, "-rwsr-xr-x"),
        (0o102755, .file, "-rwxr-sr-x"),
        (0o041777, .directory, "drwxrwxrwt"),
        (0o104644, .file, "-rwSr--r--"),
        (0o102644, .file, "-rw-r-Sr--"),
        (0o041776, .directory, "drwxrwxrwT"),
        (0o000644, .unknown, "?rw-r--r--"),
        (0o170644, .unknown, "?rw-r--r--"),
        (0o100000, .file, "----------"),
    ] as [(UInt32, FileItem.Kind, String)])
    func describesMode(mode: UInt32, kind: FileItem.Kind, symbolic: String) {
        #expect(FileMode.kind(of: mode) == kind)
        #expect(FileMode.symbolic(mode) == symbolic)
    }

    @Test("Takes a file without a mode for one of unknown kind")
    func describesMissingMode() {
        #expect(FileMode.kind(of: nil) == .unknown)
    }

    @Test("Ignores the bits above the type and the permissions", arguments: [
        (0xFFFF_0000 | 0o040755, FileItem.Kind.directory, "drwxr-xr-x"),
        (0xFFFF_FFFF, .unknown, "?rwsrwsrwt"),
    ] as [(UInt32, FileItem.Kind, String)])
    func ignoresHighBits(mode: UInt32, kind: FileItem.Kind, symbolic: String) {
        #expect(FileMode.kind(of: mode) == kind)
        #expect(FileMode.symbolic(mode) == symbolic)
    }
}
