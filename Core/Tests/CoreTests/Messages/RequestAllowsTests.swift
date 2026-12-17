// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

private enum Kind: CaseIterable {
    case ok, failure, endOfFile, handle, data, name, attributes, extendedReply

    var response: Response {
        switch self {
        case .ok: .status(id: 1, code: .ok, message: [], languageTag: [])
        case .failure: .status(id: 1, code: .failure, message: [], languageTag: [])
        case .endOfFile: .status(id: 1, code: .endOfFile, message: [], languageTag: [])
        case .handle: .handle(id: 1, handle: [0x68])
        case .data: .data(id: 1, data: [0x01])
        case .name: .name(id: 1, entries: [NameEntry(filename: [0x61], longname: [], attributes: FileAttributes())])
        case .attributes: .attributes(id: 1, attributes: FileAttributes())
        case .extendedReply: .extendedReply(id: 1, data: [])
        }
    }
}

private func allowedKinds(_ request: Request) -> Set<Kind> {
    Set(Kind.allCases.filter { request.allows($0.response) })
}

private let path: [UInt8] = [0x2F, 0x61]

@Test("Lets OPEN and OPENDIR be answered with a handle or a refusal")
func allowsHandleReplies() {
    let expected: Set<Kind> = [.handle, .failure, .endOfFile]
    #expect(allowedKinds(.open(id: 1, path: path, flags: [.read], attributes: FileAttributes())) == expected)
    #expect(allowedKinds(.openDirectory(id: 1, path: path)) == expected)
}

@Test("Lets READDIR, REALPATH and READLINK be answered with names or a refusal")
func allowsNameReplies() {
    let expected: Set<Kind> = [.name, .failure, .endOfFile]
    #expect(allowedKinds(.readDirectory(id: 1, handle: [0x68])) == expected)
    #expect(allowedKinds(.realPath(id: 1, path: path)) == expected)
    #expect(allowedKinds(.readLink(id: 1, path: path)) == expected)
}

@Test("Lets STAT and LSTAT be answered with attributes or a refusal")
func allowsAttributeReplies() {
    let expected: Set<Kind> = [.attributes, .failure, .endOfFile]
    #expect(allowedKinds(.stat(id: 1, path: path)) == expected)
    #expect(allowedKinds(.linkStat(id: 1, path: path)) == expected)
}

@Test("Lets the requests that only change something be answered with any STATUS")
func allowsStatusReplies() {
    let expected: Set<Kind> = [.ok, .failure, .endOfFile]
    #expect(allowedKinds(.close(id: 1, handle: [0x68])) == expected)
    #expect(allowedKinds(.setStat(id: 1, path: path, attributes: FileAttributes())) == expected)
    #expect(allowedKinds(.remove(id: 1, path: path)) == expected)
    #expect(allowedKinds(.makeDirectory(id: 1, path: path, attributes: FileAttributes())) == expected)
    #expect(allowedKinds(.removeDirectory(id: 1, path: path)) == expected)
    #expect(allowedKinds(.rename(id: 1, from: path, to: [0x2F, 0x62])) == expected)
}

@Test("Lets nothing answer INIT, whose VERSION the session handles")
func allowsNothingForInit() {
    #expect(allowedKinds(.initialize(version: 3)).isEmpty)
    #expect(!Request.initialize(version: 3).allows(.version(3, extensions: [])))
}

@Test("Puts no data in flight with the requests that carry none")
func costsNothingWithoutData() {
    let requests: [Request] = [
        .initialize(version: 3), .realPath(id: 1, path: path), .stat(id: 1, path: path),
        .open(id: 1, path: path, flags: [.read], attributes: FileAttributes()), .close(id: 1, handle: [0x68]),
        .readDirectory(id: 1, handle: [0x68]), .rename(id: 1, from: path, to: path),
    ]
    #expect(requests.allSatisfy { $0.dataCost == 0 })
}

@Test("Lets READ be answered with data or a refusal, the end of the file included")
func allowsDataReplies() {
    #expect(allowedKinds(.read(id: 1, handle: [0x68], offset: 0, length: 4)) == [.data, .failure, .endOfFile])
}

@Test("Lets WRITE be answered with any STATUS")
func allowsWriteReplies() {
    #expect(allowedKinds(.write(id: 1, handle: [0x68], offset: 0, data: [1])) == [.ok, .failure, .endOfFile])
}

@Test("Puts in flight the length a READ asks for and the bytes a WRITE carries")
func costsTheDataItMoves() {
    #expect(Request.read(id: 1, handle: [0x68], offset: 0, length: 32_768).dataCost == 32_768)
    #expect(Request.write(id: 1, handle: [0x68], offset: 0, data: [1, 2, 3]).dataCost == 3)
}

@Test("Lets FSTAT be answered with attributes or a refusal")
func allowsFileStatReplies() {
    #expect(allowedKinds(.fileStat(id: 1, handle: [0x68])) == [.attributes, .failure, .endOfFile])
}

@Test("Lets FSETSTAT be answered with any STATUS")
func allowsFileSetStatReplies() {
    #expect(allowedKinds(.fileSetStat(id: 1, handle: [0x68], attributes: FileAttributes())) == [.ok, .failure, .endOfFile])
}

@Test("Lets an EXTENDED request be answered with an EXTENDED_REPLY or any STATUS")
func allowsExtendedReplies() {
    #expect(allowedKinds(.limits(id: 1)) == [.extendedReply, .ok, .failure, .endOfFile])
}
