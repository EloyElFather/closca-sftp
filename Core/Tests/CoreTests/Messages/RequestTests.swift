// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Test("Encodes INIT as its type and the version, without an id")
func encodesInit() {
    let packet = Request.initialize(version: 3).encoded()
    #expect(packet == [0x01, 0x00, 0x00, 0x00, 0x03])
}

@Test("Encodes REALPATH as its type, the id and the path")
func encodesRealPath() {
    let packet = Request.realPath(id: 1, path: [0x2E]).encoded()
    #expect(packet == [0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x2E])
}

@Test("Encodes OPENDIR as its type, the id and the path")
func encodesOpenDirectory() {
    let packet = Request.openDirectory(id: 2, path: [0x2F, 0x74, 0x6D, 0x70]).encoded()
    #expect(packet == [0x0B, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x04, 0x2F, 0x74, 0x6D, 0x70])
}

@Test("Encodes READDIR as its type, the id and the handle")
func encodesReadDirectory() {
    let packet = Request.readDirectory(id: 3, handle: [0x00, 0x00, 0x00, 0x00]).encoded()
    #expect(packet == [0x0C, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00])
}

@Test("Encodes CLOSE as its type, the id and the handle")
func encodesClose() {
    let packet = Request.close(id: 5, handle: [0xAA, 0xBB]).encoded()
    #expect(packet == [0x04, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x02, 0xAA, 0xBB])
}

@Test("Encodes STAT as its type, the id and the path")
func encodesStat() {
    let packet = Request.stat(id: 7, path: [0x2F, 0x61]).encoded()
    #expect(packet == [0x11, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x61])
}

@Test("Encodes a path that is not valid UTF-8 byte for byte")
func encodesNonUTF8Path() {
    let packet = Request.openDirectory(id: 0x0102_0304, path: [0xFF, 0x00, 0xFE]).encoded()
    #expect(packet == [0x0B, 0x01, 0x02, 0x03, 0x04, 0x00, 0x00, 0x00, 0x03, 0xFF, 0x00, 0xFE])
}

@Test("Encodes LSTAT as its type, the id and the path")
func encodesLinkStat() {
    let packet = Request.linkStat(id: 7, path: [0x2F, 0x61]).encoded()
    #expect(packet == [0x07, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x61])
}

@Test("Encodes SETSTAT as its type, the id, the path and the attributes")
func encodesSetStat() {
    let packet = Request.setStat(id: 7, path: [0x2F, 0x61], attributes: FileAttributes(permissions: 0o644)).encoded()
    #expect(packet == [
        0x09, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x61,
        0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x01, 0xA4,
    ])
}

@Test("Encodes REMOVE as its type, the id and the path")
func encodesRemove() {
    let packet = Request.remove(id: 7, path: [0x2F, 0x61]).encoded()
    #expect(packet == [0x0D, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x61])
}

@Test("Encodes MKDIR as its type, the id, the path and the attributes")
func encodesMakeDirectory() {
    let packet = Request.makeDirectory(id: 7, path: [0x2F, 0x61], attributes: FileAttributes()).encoded()
    #expect(packet == [0x0E, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x61, 0x00, 0x00, 0x00, 0x00])
}

@Test("Encodes OPEN as its type, the id, the path, the flags and the attributes")
func encodesOpen() {
    let packet = Request.open(
        id: 7, path: [0x2F, 0x61], flags: [.write, .create, .exclusive], attributes: FileAttributes()
    ).encoded()
    #expect(packet == [
        0x03, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x61,
        0x00, 0x00, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x00,
    ])
}

@Test("Gives the flags of OPEN the values of the standard")
func openFlagValues() {
    #expect(OpenFlags.read.rawValue == 0x01)
    #expect(OpenFlags.write.rawValue == 0x02)
    #expect(OpenFlags.append.rawValue == 0x04)
    #expect(OpenFlags.create.rawValue == 0x08)
    #expect(OpenFlags.truncate.rawValue == 0x10)
    #expect(OpenFlags.exclusive.rawValue == 0x20)
}

@Test("Encodes RMDIR as its type, the id and the path")
func encodesRemoveDirectory() {
    let packet = Request.removeDirectory(id: 7, path: [0x2F, 0x61]).encoded()
    #expect(packet == [0x0F, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x61])
}

@Test("Encodes RENAME as its type, the id, the old path and the new one")
func encodesRename() {
    let packet = Request.rename(id: 7, from: [0x2F, 0x61], to: [0x2F, 0x62]).encoded()
    #expect(packet == [
        0x12, 0x00, 0x00, 0x00, 0x07,
        0x00, 0x00, 0x00, 0x02, 0x2F, 0x61,
        0x00, 0x00, 0x00, 0x02, 0x2F, 0x62,
    ])
}

@Test("Encodes READLINK as its type, the id and the path")
func encodesReadLink() {
    let packet = Request.readLink(id: 7, path: [0x2F, 0x61]).encoded()
    #expect(packet == [0x13, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x61])
}

@Test("Encodes READ as its type, the id, the handle, the offset and the length")
func encodesRead() {
    let packet = Request.read(id: 7, handle: [0x68], offset: 0x0102030405060708, length: 32_768).encoded()
    #expect(packet == [
        0x05, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x01, 0x68,
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x00, 0x00, 0x80, 0x00,
    ])
}

@Test("Encodes WRITE as its type, the id, the handle, the offset and the data")
func encodesWrite() {
    let packet = Request.write(id: 7, handle: [0x68], offset: 1, data: [0xAA, 0xBB]).encoded()
    #expect(packet == [
        0x06, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x01, 0x68,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0xAA, 0xBB,
    ])
}

private func string(_ text: String) -> [UInt8] {
    let bytes = Array(text.utf8)
    return [0, 0, 0, UInt8(bytes.count)] + bytes
}

@Test("Encodes FSTAT as its type, the id and the handle")
func encodesFileStat() {
    #expect(Request.fileStat(id: 7, handle: [0x68]).encoded() == [0x08, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x01, 0x68])
}

@Test("Encodes FSETSTAT as its type, the id, the handle and the attributes")
func encodesFileSetStat() {
    let packet = Request.fileSetStat(id: 7, handle: [0x68], attributes: FileAttributes(permissions: 0o600)).encoded()
    #expect(packet == [0x0A, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x01, 0x68, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x01, 0x80])
}

@Test("Encodes posix-rename as an EXTENDED request with both paths")
func encodesPosixRename() {
    let packet = Request.posixRename(id: 7, from: [0x2F, 0x61], to: [0x2F, 0x62]).encoded()
    #expect(packet == [0xC8, 0x00, 0x00, 0x00, 0x07] + string("posix-rename@openssh.com")
        + [0x00, 0x00, 0x00, 0x02, 0x2F, 0x61, 0x00, 0x00, 0x00, 0x02, 0x2F, 0x62])
}

@Test("Encodes fsync as an EXTENDED request with the handle")
func encodesFsync() {
    let packet = Request.fsync(id: 7, handle: [0x68]).encoded()
    #expect(packet == [0xC8, 0x00, 0x00, 0x00, 0x07] + string("fsync@openssh.com") + [0x00, 0x00, 0x00, 0x01, 0x68])
}

@Test("Encodes limits as an EXTENDED request with nothing more")
func encodesLimits() {
    #expect(Request.limits(id: 7).encoded() == [0xC8, 0x00, 0x00, 0x00, 0x07] + string("limits@openssh.com"))
}
