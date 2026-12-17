// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Copying a file from a server that misbehaves", .timeLimit(.minutes(1)), .onOwnThreads)
struct FileCopyHostileTests {
    private static let mebibyte = 1 << 20

    private func server(with files: [String: MemorySFTPServer.Node] = [:]) -> MemorySFTPServer {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        for (path, node) in files {
            server.put(node, at: path)
        }
        return server
    }

    private func reads(_ server: MemorySFTPServer) -> [(offset: UInt64, length: UInt32)] {
        server.requests.compactMap {
            if case .read(_, _, let offset, let length) = $0 { return (offset, length) }
            return nil
        }
    }

    private func writes(_ server: MemorySFTPServer) -> [(offset: UInt64, count: Int)] {
        server.requests.compactMap {
            if case .write(_, _, let offset, let data) = $0 { return (offset, data.count) }
            return nil
        }
    }

    private func data(at path: String, on server: MemorySFTPServer) -> [UInt8]? {
        if case .file(let file)? = server.node(at: path) {
            return file.data
        }
        return nil
    }

    private func file(at path: String, on server: MemorySFTPServer) -> MemorySFTPServer.File? {
        if case .file(let file)? = server.node(at: path) {
            return file
        }
        return nil
    }

    // A disk of 1 GiB with this many bytes free: its floor is 2 % of it, about 20 MiB.
    private static func smallDisk(free: UInt64) -> CopyRunner.DiskSpace {
        CopyRunner.DiskSpace(free: free, total: 1 << 30)
    }

    // MARK: Downloading

    @Test("Never asks past the size the server announced, however much it sends")
    func neverReadsPastTheAnnouncedSize() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.endless = true
        let session = try SFTPSession(transport: server.transport())

        let outcome = try copyOne(try .download("data.bin", from: "/srv", to: local), session: session).get()

        let size = UInt64(Self.mebibyte)
        #expect(outcome.grew)
        #expect(reads(server).allSatisfy { $0.offset + UInt64($0.length) <= size || ($0.offset == size && $0.length == 1) })
        #expect(reads(server).filter { $0.offset >= size }.count == 1)
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Reads to the end of a file whose size the server does not give")
    func readsToTheEndWithoutASize() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(3 * Self.mebibyte + 5)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.reportsSize = false
        let session = try SFTPSession(transport: server.transport())
        var started: [UInt64?] = []

        let outcome = try copyOne(try .download("data.bin", from: "/srv", to: local), session: session) { event in
            if case .started(_, let size) = event {
                started.append(size)
            }
        }.get()

        #expect(started == [nil])
        #expect(outcome.bytes == UInt64(data.count))
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Stops a file without a size before the disk is full, and removes its partial file")
    func stopsBeforeTheDiskIsFull() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/endless": .file(.init(data: []))])
        server.reportsSize = false
        server.endless = true
        let session = try SFTPSession(transport: server.transport())
        let checks = OSAllocatedUnfairLock(initialState: 0)

        let result = copyOne(try .download("endless", from: "/srv", to: local), session: session, freeSpace: { _ in
            Self.smallDisk(free: checks.withLock { $0 += 1; return $0 } <= 2 ? 100 << 20 : 1 << 20)
        })

        #expect(result == .failure(.noSpace))
        #expect(reads(server).allSatisfy { $0.offset + UInt64($0.length) <= UInt64(16 * Self.mebibyte) })
        #expect(Fixtures.names(in: local).isEmpty)
    }

    @Test("Leaves 2 % of the disk free, never less than 16 MiB nor more than 1 GiB")
    func keepsAFloorFree() {
        let gibibyte: UInt64 = 1 << 30
        #expect(FileDownload.floor(onDiskOf: 1_000 * gibibyte) == gibibyte)
        #expect(FileDownload.floor(onDiskOf: 10 * gibibyte) == gibibyte / 5)
        #expect(FileDownload.floor(onDiskOf: 2 * gibibyte) == gibibyte / 25)
        #expect(FileDownload.floor(onDiskOf: gibibyte) == gibibyte / 50)
        #expect(FileDownload.floor(onDiskOf: 100 << 20) == 16 << 20)
        #expect(FileDownload.floor(onDiskOf: .max) == gibibyte)
    }

    @Test("Refuses a file whose size fits on the disk but would leave less than its floor, before asking for any data", arguments: [false, true])
    func refusesWhatWouldLeaveTooLittle(enough: Bool) throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        let session = try SFTPSession(transport: server.transport())
        let total: UInt64 = 100 << 30
        let free = UInt64(Self.mebibyte) + FileDownload.floor(onDiskOf: total) - (enough ? 0 : 1)

        let result = copyOne(try .download("data.bin", from: "/srv", to: local), session: session, freeSpace: { _ in
            CopyRunner.DiskSpace(free: free, total: total)
        })

        if enough {
            #expect(throws: Never.self) { try result.get() }
            #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
        } else {
            #expect(result == .failure(.noSpace))
            #expect(reads(server).isEmpty)
            #expect(Fixtures.names(in: local).isEmpty)
        }
    }

    @Test("Stops a file without a size once the next stretch would leave less than the floor of a large disk")
    func stopsAtTheFloorOfALargeDisk() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/endless": .file(.init(data: []))])
        server.reportsSize = false
        server.endless = true
        let session = try SFTPSession(transport: server.transport())
        let total: UInt64 = 100 << 30
        let floor = FileDownload.floor(onDiskOf: total)
        let checks = OSAllocatedUnfairLock(initialState: 0)

        let result = copyOne(try .download("endless", from: "/srv", to: local), session: session, freeSpace: { _ in
            // Past the third look the disk is almost full, so that a download that does not keep the floor still ends.
            let free: UInt64 = switch checks.withLock({ $0 += 1; return $0 }) {
            case ...2: floor + 2 * FileDownload.stretch - 1
            case 3: floor + FileDownload.stretch - 1
            default: 1 << 20
            }
            return CopyRunner.DiskSpace(free: free, total: total)
        })

        #expect(result == .failure(.noSpace))
        #expect(!reads(server).isEmpty)
        #expect(reads(server).allSatisfy { $0.offset + UInt64($0.length) <= UInt64(16 * Self.mebibyte) })
        #expect(Fixtures.names(in: local).isEmpty)
    }

    @Test("Refuses a file without a size before asking for anything when the disk has no room for a first stretch")
    func refusesWithoutRoomForAStretch() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/endless": .file(.init(data: []))])
        server.reportsSize = false
        server.endless = true
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .download("endless", from: "/srv", to: local), session: session, freeSpace: { _ in Self.smallDisk(free: 10 << 20) })

        #expect(result == .failure(.noSpace))
        #expect(reads(server).isEmpty)
        #expect(Fixtures.names(in: local).isEmpty)
    }

    @Test("Takes a file without a size only when the disk has room for a first stretch above its floor, refusing it before asking for any data otherwise", arguments: [false, true])
    func needsRoomForAFirstStretchAboveTheFloor(enough: Bool) throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.reportsSize = false
        let session = try SFTPSession(transport: server.transport())
        let total: UInt64 = 100 << 30
        let free = FileDownload.floor(onDiskOf: total) + FileDownload.stretch - (enough ? 0 : 1)

        let result = copyOne(try .download("data.bin", from: "/srv", to: local), session: session, freeSpace: { _ in
            CopyRunner.DiskSpace(free: free, total: total)
        })

        if enough {
            #expect(throws: Never.self) { try result.get() }
            #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
        } else {
            #expect(result == .failure(.noSpace))
            #expect(reads(server).isEmpty)
            #expect(Fixtures.names(in: local).isEmpty)
        }
    }

    @Test("Asks again for what a short read left out")
    func asksAgainForWhatAShortReadLeft() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.shortReads = true
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .download("data.bin", from: "/srv", to: local), session: session)

        #expect(throws: Never.self) { try result.get() }
        #expect(reads(server).contains { $0.offset % 32_768 == 16_384 })
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Gives up a download whose server answers every read with one byte after a few dozen reads, and removes its partial file")
    func givesUpOnAServerThatStalls() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/data.bin": .file(.init(data: Fixtures.randomBytes(200_000)))])
        server.readSize = { _, _ in 1 }
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .download("data.bin", from: "/srv", to: local), session: session)

        #expect(result == .failure(.serverStalls))
        #expect(reads(server).count < 200)
        #expect(Fixtures.names(in: local).isEmpty)
    }

    @Test("Downloads a file whose server gives one byte to most reads, as long as a normal answer comes before the count runs out")
    func downloadsWithShortReadsBetweenNormalOnes() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(200_000)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        let most = FileDownload.mostShortAnswers
        server.readSize = { number, asked in number % most == most - 1 ? asked : 1 }
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .download("data.bin", from: "/srv", to: local), session: session)

        #expect(throws: Never.self) { try result.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Refuses a file that the open handle says is not a regular file, and closes it")
    func refusesWhatTheHandleSaysIsNotAFile() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/data.bin": .file(.init(data: [1, 2, 3]))])
        server.fileStatSaysPipe = true
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .download("data.bin", from: "/srv", to: local), session: session)

        #expect(result == .failure(.notRegularFile))
        #expect(reads(server).isEmpty)
        #expect(server.requests.contains { if case .close = $0 { return true }; return false })
        #expect(Fixtures.names(in: local).isEmpty)
    }

    @Test("Follows a symbolic link only when it was chosen directly")
    func followsALinkOnlyWhenChosen() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/target": .file(.init(data: [1, 2, 3])), "/srv/link": .link(Array("/srv/target".utf8))])
        let session = try SFTPSession(transport: server.transport())

        let inside = copyOne(try .download("link", from: "/srv", to: local), session: session)
        let chosen = copyOne(try .download("link", from: "/srv", to: local, followsLink: true), session: session)

        #expect(inside == .failure(.notRegularFile))
        #expect(throws: Never.self) { try chosen.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("link")) == Data([1, 2, 3]))
    }

    @Test("Never asks for data 4 MiB or more ahead of the first byte not confirmed of a file")
    func keepsADownloadWithinFourMebibytes() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(16 * Self.mebibyte)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.holdsFirstRead = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)

        let ended = copyInBackground(try .download("data.bin", from: "/srv", to: local), session: session)
        waitUntilQuiet(server)
        let span = UInt64(4 * Self.mebibyte)
        #expect(reads(server).allSatisfy { $0.offset + UInt64($0.length) <= span })
        #expect(reads(server).count > 1)
        transport.release(server.takeHeld())

        #expect(throws: Never.self) { try ended.wait(until: Date().addingTimeInterval(30))?.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Takes an empty answer to a read as the end of the file, so it never asks for the same piece forever")
    func takesAnEmptyReadAsTheEnd() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let source = Fixtures.randomBytes(200_000)
        try Data(source).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": .file(.init(data: source))])
        server.emptyReads = true
        let session = try SFTPSession(transport: server.transport())
        let temporary = try temporaryPath(of: local.appendingPathComponent("data.bin"), named: "data.bin")
        server.put(.file(.init(data: Array(source.prefix(100_000)), permissions: 0o600)), at: temporary)

        let down = copyOne(try .download("data.bin", from: "/srv", to: local, as: "copy"), session: session)
        let up = copyOne(try .upload("data.bin", from: local, to: "/srv", as: "data.bin", replacing: .remote, resume: true), session: session)

        #expect(down == .failure(.sourceShrank))
        #expect(throws: Never.self) { try up.get() }
        #expect(data(at: "/srv/data.bin", on: server) == source)
        #expect(writes(server).map(\.offset).min() == 0)
    }

    @Test("Writes nothing a server sends past where it said the file ends")
    func ignoresDataPastTheEnd() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.reportsSize = false
        server.endOfFileAt = 65_536
        let session = try SFTPSession(transport: server.transport())

        let outcome = try copyOne(try .download("data.bin", from: "/srv", to: local), session: session).get()

        #expect(outcome.bytes == 65_536)
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data.prefix(65_536)))
    }

    @Test("Does not mind a refused CLOSE once every byte of a download is here")
    func downloadsDespiteARefusedClose() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(100_000)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.refusesClosing = true
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .download("data.bin", from: "/srv", to: local), session: session)

        #expect(throws: Never.self) { try result.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Refuses a download whose size is past its limit before asking for any data, and leaves nothing", arguments: [false, true])
    func refusesASizePastTheLimit(madeUp: Bool) throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/data.bin": .file(.init(data: Fixtures.randomBytes(1_000)))])
        if madeUp {
            server.claimedSize = .max
        }
        let session = try SFTPSession(transport: server.transport())
        var request = try CopyRequest.download("data.bin", from: "/srv", to: local)
        request.byteLimit = 999

        let result = copyOne(request, session: session)

        #expect(result == .failure(.tooLarge))
        #expect(reads(server).isEmpty)
        #expect(server.openHandles == 0)
        #expect(Fixtures.names(in: local).isEmpty)
    }

    @Test("Downloads a file of exactly its limit")
    func downloadsAFileOfItsLimit() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(100_000)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        let session = try SFTPSession(transport: server.transport())
        var request = try CopyRequest.download("data.bin", from: "/srv", to: local)
        request.byteLimit = 100_000

        let result = copyOne(request, session: session)

        #expect(throws: Never.self) { try result.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Takes a limit as large as can be as no limit for a file without a size")
    func takesTheLargestLimitAsNone() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(100_000)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.reportsSize = false
        let session = try SFTPSession(transport: server.transport())
        var request = try CopyRequest.download("data.bin", from: "/srv", to: local)
        request.byteLimit = .max

        let result = copyOne(request, session: session)

        #expect(throws: Never.self) { try result.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Stops a download without a size once it passes its limit, asking for at most one byte more, and removes its partial file")
    func stopsAnEndlessDownloadAtItsLimit() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/endless": .file(.init(data: []))])
        server.reportsSize = false
        server.endless = true
        let session = try SFTPSession(transport: server.transport())
        var request = try CopyRequest.download("endless", from: "/srv", to: local)
        request.byteLimit = 100_000
        let checks = OSAllocatedUnfairLock(initialState: 0)

        let result = copyOne(request, session: session, freeSpace: { _ in
            Self.smallDisk(free: checks.withLock { $0 += 1; return $0 } <= 2 ? 100 << 20 : 1 << 20)
        })

        #expect(result == .failure(.tooLarge))
        #expect(!reads(server).isEmpty)
        #expect(reads(server).allSatisfy { $0.offset + UInt64($0.length) <= 100_001 })
        #expect(Fixtures.names(in: local).isEmpty)
    }

    @Test("Takes a file without a size up to its limit exactly, and fails it one byte past")
    func takesAFileWithoutASizeUpToItsLimit() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(100_000)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        server.reportsSize = false
        let session = try SFTPSession(transport: server.transport())
        var exact = try CopyRequest.download("data.bin", from: "/srv", to: local)
        exact.byteLimit = 100_000
        var short = try CopyRequest.download("data.bin", from: "/srv", to: local, as: "short.bin")
        short.byteLimit = 99_999

        let whole = copyOne(exact, session: session)
        let cut = copyOne(short, session: session)

        #expect(throws: Never.self) { try whole.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
        #expect(cut == .failure(.tooLarge))
        #expect(Fixtures.names(in: local) == ["data.bin"])
    }

    // MARK: Uploading

    @Test("Never sends data 4 MiB or more ahead of the first byte not confirmed of a file")
    func keepsAnUploadWithinFourMebibytes() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(16 * Self.mebibyte)
        try Data(data).write(to: local.appendingPathComponent("data.bin"))
        let server = server()
        server.holdsFirstWrite = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)

        let ended = copyInBackground(try .upload("data.bin", from: local, to: "/srv"), session: session)
        waitUntilQuiet(server)
        let span = UInt64(4 * Self.mebibyte)
        #expect(writes(server).allSatisfy { $0.offset + UInt64($0.count) <= span })
        #expect(writes(server).count > 1)
        transport.release(server.takeHeld())

        #expect(throws: Never.self) { try ended.wait(until: Date().addingTimeInterval(30))?.get() }
        #expect(self.data(at: "/srv/data.bin", on: server) == data)
    }

    @Test("Removes the old file and renames when the server cannot replace in one step, and says so")
    func replacesWithoutPosixRename() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": .file(.init(data: Array("old".utf8)))])
        server.extensions = []
        let session = try SFTPSession(transport: server.transport())

        let outcome = try copyOne(try .upload("data.bin", from: local, to: "/srv", replacing: .remote), session: session).get()

        #expect(outcome.withoutAtomicReplace)
        #expect(!outcome.wroteInPlace)
        #expect(data(at: "/srv/data.bin", on: server) == Array("new".utf8))
        #expect(!server.requests.contains { if case .extended = $0 { return true }; return false })
        let removed = server.requests.firstIndex { $0 == .remove(id: Self.id(of: $0), path: Array("/srv/data.bin".utf8)) }
        let renamed = server.requests.firstIndex { if case .rename(_, _, let to) = $0 { return to == Array("/srv/data.bin".utf8) }; return false }
        #expect(removed != nil && renamed != nil && removed! < renamed!)
        #expect(server.paths == ["/srv", "/srv/data.bin"])
    }

    @Test("Gives the temporary file the owner of the file it replaces")
    func takesTheOwnerOfTheReplacedFile() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let owner = FileAttributes.Owner(userID: 1_000, groupID: 1_001)
        let server = server(with: ["/srv/data.bin": .file(.init(data: Array("old".utf8), owner: owner))])
        let session = try SFTPSession(transport: server.transport())

        let outcome = try copyOne(try .upload("data.bin", from: local, to: "/srv", replacing: .remote), session: session).get()

        #expect(!outcome.wroteInPlace)
        #expect(file(at: "/srv/data.bin", on: server)?.owner == owner)
        #expect(file(at: "/srv/data.bin", on: server)?.data == Array("new".utf8))
        #expect(server.requests.contains { if case .fileSetStat(_, _, let attributes) = $0 { return attributes.owner == owner }; return false })
        #expect(server.paths == ["/srv", "/srv/data.bin"])
    }

    @Test("Writes over the old file when the temporary file cannot take its owner, and says so")
    func writesInPlaceWhenTheOwnerCannotBeKept() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let owner = FileAttributes.Owner(userID: 1_000, groupID: 1_001)
        let server = server(with: ["/srv/data.bin": .file(.init(data: Array("old content".utf8), permissions: 0o664, owner: owner))])
        server.keepsOwners = true
        let session = try SFTPSession(transport: server.transport())

        let outcome = try copyOne(try .upload("data.bin", from: local, to: "/srv", replacing: .remote), session: session).get()

        #expect(outcome.wroteInPlace)
        let written = file(at: "/srv/data.bin", on: server)
        #expect(written?.data == Array("new".utf8))
        #expect(written?.permissions == 0o664)
        #expect(written?.owner == owner)
        #expect(server.requests.contains { $0 == .open(id: Self.id(of: $0), path: Array("/srv/data.bin".utf8), flags: [.write, .truncate], attributes: FileAttributes()) })
        #expect(server.paths == ["/srv", "/srv/data.bin"])
    }

    @Test("Writes over the old file when the folder does not let it make the temporary file")
    func writesInPlaceWithoutPermissionForTheTemporaryFile() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": .file(.init(data: Array("old".utf8)))])
        server.refusesTemporaryFiles = true
        let session = try SFTPSession(transport: server.transport())

        let replaced = try copyOne(try .upload("data.bin", from: local, to: "/srv", replacing: .remote), session: session).get()
        let new = copyOne(try .upload("data.bin", from: local, to: "/srv", as: "new.bin"), session: session)

        #expect(replaced.wroteInPlace)
        #expect(data(at: "/srv/data.bin", on: server) == Array("new".utf8))
        #expect(new == .failure(.remote(.status(code: .permissionDenied, message: []))))
        #expect(server.paths == ["/srv", "/srv/data.bin"])
    }

    @Test("Never writes over a file that has become a symbolic link")
    func neverWritesThroughALink() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": .file(.init(data: Array("old".utf8))), "/srv/secret": .file(.init(data: Array("secret".utf8)))])
        server.refusesTemporaryFiles = true
        let destination = Array("/srv/data.bin".utf8)
        let link = MemorySFTPServer.Node.link(Array("/srv/secret".utf8))
        server.beforeLinkStat = { path, count in
            path == destination && count >= 2 ? link : nil
        }
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .upload("data.bin", from: local, to: "/srv", replacing: .remote), session: session)

        #expect(result == .failure(.destinationIsLink))
        #expect(server.node(at: "/srv/data.bin") == link)
        #expect(data(at: "/srv/secret", on: server) == Array("secret".utf8))
        #expect(!server.requests.contains { if case .open(_, _, let flags, _) = $0 { return flags.contains(.truncate) }; return false })
    }

    @Test("Never writes through a symbolic link that has the name of its temporary file, and leaves it alone")
    func neverWritesThroughALinkAtTheTemporaryName() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/secret": .file(.init(data: Array("secret".utf8)))])
        let temporary = try temporaryPath(of: local.appendingPathComponent("data.bin"), named: "data.bin")
        let link = MemorySFTPServer.Node.link(Array("/srv/secret".utf8))
        server.put(link, at: temporary)
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .upload("data.bin", from: local, to: "/srv"), session: session)

        #expect(result == .failure(.remote(.status(code: .failure, message: []))))
        #expect(server.node(at: temporary) == link)
        #expect(data(at: "/srv/secret", on: server) == Array("secret".utf8))
        #expect(writes(server).isEmpty)
    }

    @Test("Sends nothing when the server will not make the temporary file readable only by its owner, and removes it")
    func sendsNothingWithoutAPrivateFile() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server()
        server.refusesPrivateFiles = true
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .upload("data.bin", from: local, to: "/srv"), session: session)

        #expect(result == .failure(.remote(.status(code: .permissionDenied, message: []))))
        #expect(writes(server).isEmpty)
        #expect(server.paths == ["/srv"])
    }

    @Test("Fails an upload the server did not keep whole, and removes its temporary file")
    func failsWhatTheServerDidNotKeep() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Fixtures.randomBytes(100_000)).write(to: local.appendingPathComponent("data.bin"))
        let server = server()
        server.losesWrites = true
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .upload("data.bin", from: local, to: "/srv"), session: session)

        #expect(result == .failure(.sizeMismatch))
        #expect(server.paths == ["/srv"])
    }

    @Test("Fails an upload whose permissions and date the server will not set, rather than leave it private, and removes it")
    func failsWithoutTheFinalPermissions() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Fixtures.randomBytes(100_000)).write(to: local.appendingPathComponent("data.bin"))
        let server = server()
        server.refusesSettingDates = true
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .upload("data.bin", from: local, to: "/srv"), session: session)

        #expect(result == .failure(.remote(.status(code: .permissionDenied, message: []))))
        #expect(server.paths == ["/srv"])
    }

    @Test("Fails an upload whose CLOSE the server refuses, and removes its temporary file")
    func failsARefusedClose() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Fixtures.randomBytes(100_000)).write(to: local.appendingPathComponent("data.bin"))
        let server = server()
        server.refusesClosing = true
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .upload("data.bin", from: local, to: "/srv"), session: session)

        #expect(result == .failure(.remote(.status(code: .failure, message: []))))
        #expect(server.paths == ["/srv"])
    }

    @Test("Never replaces a file that has become a symbolic link while it was uploaded")
    func neverReplacesALinkThatAppeared() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": .file(.init(data: Array("old".utf8))), "/srv/secret": .file(.init(data: Array("secret".utf8)))])
        let destination = Array("/srv/data.bin".utf8)
        let link = MemorySFTPServer.Node.link(Array("/srv/secret".utf8))
        server.beforeLinkStat = { path, count in
            path == destination && count >= 2 ? link : nil
        }
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .upload("data.bin", from: local, to: "/srv", replacing: .remote), session: session)

        #expect(result == .failure(.destinationIsLink))
        #expect(server.node(at: "/srv/data.bin") == link)
        #expect(data(at: "/srv/secret", on: server) == Array("secret".utf8))
        #expect(server.paths == ["/srv", "/srv/data.bin", "/srv/secret"])
    }

    @Test("Leaves a paused upload unmarked when the server will not force it to its disk, and reads it all back to go on", arguments: [false, true])
    func readsBackWhatWasNotForced(announced: Bool) throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let source = Fixtures.randomBytes(16 * Self.mebibyte)
        try Data(source).write(to: local.appendingPathComponent("data.bin"))
        let server = server()
        if announced {
            server.refusesSync = true
        } else {
            server.extensions = [("posix-rename@openssh.com", "1")]
        }
        let session = try SFTPSession(transport: server.transport())
        let control = CopyControl()

        let paused = copyOne(try .upload("data.bin", from: local, to: "/srv"), session: session, control: control) { event in
            if case .progress = event { control.pause() }
        }
        let temporary = try temporaryPath(of: local.appendingPathComponent("data.bin"), named: "data.bin")
        let sent = try #require(data(at: temporary, on: server)).count
        let resumed = copyOne(try .upload("data.bin", from: local, to: "/srv", resume: true), session: session)

        #expect(paused == .failure(.stopped))
        #expect(throws: Never.self) { try resumed.get() }
        #expect(reads(server).map(\.offset).min() == 0)
        #expect(reads(server).reduce(0) { $0 + Int($1.length) } >= sent)
        #expect(data(at: "/srv/data.bin", on: server) == source)
        #expect(server.requests.contains { if case .extended = $0 { return true }; return false } == announced)
    }

    @Test("Never goes on from a temporary file whose owner is not that of the file it replaces")
    func neverResumesATemporaryFileOfAnotherOwner() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let source = Fixtures.randomBytes(Self.mebibyte)
        let url = local.appendingPathComponent("data.bin")
        try Data(source).write(to: url)
        let owner = FileAttributes.Owner(userID: 1_000, groupID: 1_001)
        let server = server(with: ["/srv/data.bin": .file(.init(data: Array("old".utf8), owner: owner))])
        var info = stat()
        lstat(url.path, &info)
        let times = FileUpload.pauseTimes(for: FileUpload.marker(of: info))
        let temporary = try temporaryPath(of: url, named: "data.bin")
        server.put(.file(.init(data: Array(source.prefix(1 << 19)), permissions: 0o600, modified: times.modified, accessed: times.accessed)), at: temporary)
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try .upload("data.bin", from: local, to: "/srv", replacing: .remote, resume: true), session: session)

        #expect(throws: Never.self) { try result.get() }
        #expect(file(at: "/srv/data.bin", on: server)?.owner == owner)
        #expect(data(at: "/srv/data.bin", on: server) == source)
        #expect(server.requests.contains { $0 == .remove(id: Self.id(of: $0), path: Array(temporary.utf8)) })
    }

    @Test("Uploads through a symbolic link of this Mac only when it was chosen directly")
    func uploadsThroughALinkOnlyWhenChosen() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("target".utf8).write(to: local.appendingPathComponent("target"))
        try FileManager.default.createSymbolicLink(atPath: local.appendingPathComponent("link").path, withDestinationPath: "target")
        #expect(mkfifo(local.appendingPathComponent("pipe").path, 0o600) == 0)
        let server = server()
        let session = try SFTPSession(transport: server.transport())

        let inside = copyOne(try .upload("link", from: local, to: "/srv"), session: session)
        let pipe = copyOne(try .upload("pipe", from: local, to: "/srv", followsLink: true), session: session)
        let chosen = copyOne(try .upload("link", from: local, to: "/srv", followsLink: true), session: session)

        #expect(inside == .failure(.notRegularFile))
        #expect(pipe == .failure(.notRegularFile))
        #expect(throws: Never.self) { try chosen.get() }
        #expect(data(at: "/srv/link", on: server) == Array("target".utf8))
    }

    // MARK: Uploading over what was expected

    private static let expectedDate: UInt32 = 1_650_000_000
    private static let owner = FileAttributes.Owner(userID: 1_000, groupID: 1_001)

    // A file of three bytes with the expected date, its permissions and its owner.
    private static func expectedFile() -> MemorySFTPServer.Node {
        .file(.init(data: Array("old".utf8), permissions: 0o640, owner: owner, modified: expectedDate))
    }

    // What an upload expects of that file: its size and date, with permissions, an owner and a date of access that do not count.
    private static func expectation(size: UInt64? = 3, modified: UInt32? = expectedDate) -> FileAttributes {
        FileAttributes(
            size: size,
            owner: FileAttributes.Owner(userID: 0, groupID: 0),
            permissions: 0o100777,
            times: modified.map { FileAttributes.Times(accessed: 1, modified: $0) }
        )
    }

    private func replacingExpected(_ local: URL, expecting expected: FileAttributes = expectation()) throws -> CopyRequest {
        var request = try CopyRequest.upload("data.bin", from: local, to: "/srv", replacing: .remote)
        request.expectedDestination = expected
        return request
    }

    private func madeTemporary(_ server: MemorySFTPServer) -> Bool {
        server.requests.contains { if case .open(_, _, let flags, _) = $0 { return flags.contains(.create) }; return false }
    }

    @Test("Replaces a destination that is as expected, keeping its permissions and its owner")
    func replacesWhatIsExpected() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": Self.expectedFile()])
        let session = try SFTPSession(transport: server.transport())

        let outcome = try copyOne(try replacingExpected(local), session: session).get()

        let written = file(at: "/srv/data.bin", on: server)
        #expect(written?.data == Array("new".utf8))
        #expect(written?.permissions == 0o640)
        #expect(written?.owner == Self.owner)
        #expect(!outcome.wroteInPlace)
        #expect(!outcome.quarantined)
        #expect(server.paths == ["/srv", "/srv/data.bin"])
    }

    @Test(
        "Leaves a destination that is not as expected alone, without making its temporary file",
        arguments: ["size", "date", "gone", "link", "folder"]
    )
    func leavesWhatIsNotExpected(change: String) throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server()
        let found: MemorySFTPServer.Node? = switch change {
        case "size": .file(.init(data: Array("old!".utf8), permissions: 0o640, owner: Self.owner, modified: Self.expectedDate))
        case "date": .file(.init(data: Array("old".utf8), permissions: 0o640, owner: Self.owner, modified: Self.expectedDate + 1))
        case "link": .link(Array("/srv/secret".utf8))
        case "folder": .folder
        default: nil
        }
        if let found {
            server.put(found, at: "/srv/data.bin")
        }
        let session = try SFTPSession(transport: server.transport())
        let before = server.paths

        let result = copyOne(try replacingExpected(local), session: session)

        let expected: CopyError = switch change {
        case "link": .destinationIsLink
        case "folder": .destinationIsFolder
        default: .destinationChanged
        }
        #expect(result == .failure(expected))
        #expect(!madeTemporary(server))
        #expect(server.paths == before)
        #expect(server.node(at: "/srv/data.bin") == found)
    }

    @Test(
        "Leaves a destination that changes or goes away while it is uploaded, and removes its temporary file",
        arguments: ["size", "date", "gone", "link"]
    )
    func leavesWhatChangesMeanwhile(change: String) throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Fixtures.randomBytes(100_000)).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": Self.expectedFile()])
        let session = try SFTPSession(transport: server.transport())
        let other: MemorySFTPServer.Node? = switch change {
        case "size": .file(.init(data: Array("other".utf8), permissions: 0o640, owner: Self.owner, modified: Self.expectedDate))
        case "date": .file(.init(data: Array("old".utf8), permissions: 0o640, owner: Self.owner, modified: Self.expectedDate + 60))
        case "link": .link(Array("/srv/secret".utf8))
        default: nil
        }
        var changed = false

        let result = copyOne(try replacingExpected(local), session: session) { event in
            if case .progress = event, !changed {
                changed = true
                if let other {
                    server.put(other, at: "/srv/data.bin")
                } else {
                    server.remove(at: "/srv/data.bin")
                }
            }
        }

        #expect(changed)
        #expect(result == .failure(change == "link" ? .destinationIsLink : .destinationChanged))
        #expect(server.node(at: "/srv/data.bin") == other)
        #expect(!server.paths.contains { $0.hasSuffix(".part") })
        #expect(!server.requests.contains { if case .rename = $0 { return true }; if case .extended = $0 { return true }; return false })
    }

    struct Missing: Sendable, CustomTestStringConvertible {
        let expectsSize: Bool
        let expectsDate: Bool
        let givesSize: Bool
        let givesDate: Bool

        var uploads: Bool {
            expectsSize == givesSize && expectsDate == givesDate
        }

        var testDescription: String {
            "expects size \(expectsSize), date \(expectsDate); the server gives size \(givesSize), date \(givesDate)"
        }
    }

    @Test(
        "Takes a size or a date the server does not give as different from one it gives",
        arguments: [
            Missing(expectsSize: true, expectsDate: true, givesSize: true, givesDate: true),
            Missing(expectsSize: true, expectsDate: true, givesSize: true, givesDate: false),
            Missing(expectsSize: true, expectsDate: false, givesSize: true, givesDate: false),
            Missing(expectsSize: true, expectsDate: false, givesSize: true, givesDate: true),
            Missing(expectsSize: false, expectsDate: true, givesSize: false, givesDate: true),
            Missing(expectsSize: false, expectsDate: true, givesSize: true, givesDate: true),
            Missing(expectsSize: true, expectsDate: true, givesSize: false, givesDate: true),
        ]
    )
    func tellsMissingAttributes(missing: Missing) throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": Self.expectedFile()])
        server.reportsSize = missing.givesSize
        server.reportsTimes = missing.givesDate
        let session = try SFTPSession(transport: server.transport())
        let expected = Self.expectation(size: missing.expectsSize ? 3 : nil, modified: missing.expectsDate ? Self.expectedDate : nil)

        let result = copyOne(try replacingExpected(local, expecting: expected), session: session)

        if missing.uploads {
            #expect(throws: Never.self) { try result.get() }
            #expect(data(at: "/srv/data.bin", on: server) == Array("new".utf8))
        } else {
            #expect(result == .failure(.destinationChanged))
            #expect(data(at: "/srv/data.bin", on: server) == Array("old".utf8))
        }
    }

    @Test("Checks the destination again before writing over it when the temporary file cannot take its owner", arguments: [false, true])
    func checksBeforeWritingInPlace(changes: Bool) throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server(with: ["/srv/data.bin": Self.expectedFile()])
        server.keepsOwners = true
        let destination = Array("/srv/data.bin".utf8)
        let other = MemorySFTPServer.Node.file(.init(data: Array("old".utf8), permissions: 0o640, owner: Self.owner, modified: Self.expectedDate + 60))
        server.beforeLinkStat = { path, count in
            changes && path == destination && count >= 2 ? other : nil
        }
        let session = try SFTPSession(transport: server.transport())

        let result = copyOne(try replacingExpected(local), session: session)

        if changes {
            #expect(result == .failure(.destinationChanged))
            #expect(server.node(at: "/srv/data.bin") == other)
            #expect(!server.requests.contains { if case .open(_, _, let flags, _) = $0 { return flags.contains(.truncate) }; return false })
        } else {
            #expect(try result.get().wroteInPlace)
            #expect(data(at: "/srv/data.bin", on: server) == Array("new".utf8))
        }
    }

    @Test("Makes a new file even with an expectation when it was not asked to replace one")
    func makesANewFileWithoutReplacing() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("new".utf8).write(to: local.appendingPathComponent("data.bin"))
        let server = server()
        let session = try SFTPSession(transport: server.transport())
        var request = try CopyRequest.upload("data.bin", from: local, to: "/srv")
        request.expectedDestination = Self.expectation()

        let result = copyOne(request, session: session)

        #expect(throws: Never.self) { try result.get() }
        #expect(data(at: "/srv/data.bin", on: server) == Array("new".utf8))
    }

    @Test("Gives a new file the permissions asked for, only their nine bits, and leaves those of a file it replaces")
    func givesANewFileItsPermissions() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let source = local.appendingPathComponent("data.bin")
        try Data("new".utf8).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        let server = server(with: ["/srv/kept.bin": .file(.init(data: Array("old".utf8), permissions: 0o640))])
        let session = try SFTPSession(transport: server.transport())
        var plain = try CopyRequest.upload("data.bin", from: local, to: "/srv", as: "plain.bin")
        plain.newFilePermissions = 0o644
        var special = try CopyRequest.upload("data.bin", from: local, to: "/srv", as: "special.bin")
        special.newFilePermissions = 0o4755
        var kept = try CopyRequest.upload("data.bin", from: local, to: "/srv", as: "kept.bin", replacing: .remote)
        kept.newFilePermissions = 0o644

        let results = [plain, special, kept].map { copyOne($0, session: session) }

        #expect(results.allSatisfy { (try? $0.get()) != nil })
        #expect(file(at: "/srv/plain.bin", on: server)?.permissions == 0o644)
        #expect(file(at: "/srv/special.bin", on: server)?.permissions == 0o755)
        #expect(file(at: "/srv/kept.bin", on: server)?.permissions == 0o640)
    }

    @Test("Still goes on from no temporary file of another owner when told the permissions of the new file")
    func learnsTheOwnerWithThePermissionsGiven() throws {
        let local = try Fixtures.folder("hostile-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let source = local.appendingPathComponent("data.bin")
        try Data(data).write(to: source)
        let server = server()
        let temporary = try temporaryPath(of: source, named: "data.bin")
        server.put(.file(.init(data: Array(data.prefix(300_000)), permissions: 0o600, owner: .init(userID: 999, groupID: 999))), at: temporary)
        let session = try SFTPSession(transport: server.transport())
        var request = try CopyRequest.upload("data.bin", from: local, to: "/srv", resume: true)
        request.newFilePermissions = 0o644

        let result = copyOne(request, session: session)

        #expect(throws: Never.self) { try result.get() }
        #expect(reads(server).isEmpty)
        #expect(file(at: "/srv/data.bin", on: server)?.data == data)
        #expect(file(at: "/srv/data.bin", on: server)?.permissions == 0o644)
        #expect(server.node(at: temporary) == nil)
    }

    // MARK: Helpers

    // The path on the server of the temporary file an upload of this file of this Mac uses.
    private func temporaryPath(of url: URL, named name: String) throws -> String {
        var info = stat()
        #expect(lstat(url.path, &info) == 0)
        let temporary = PartialName.remote(for: Fixtures.name(name), marker: FileUpload.marker(of: info))
        return "/srv/" + String(decoding: temporary.bytes, as: UTF8.self)
    }

    private static func id(of request: Request) -> UInt32 {
        var reader = ByteReader(request.encoded())
        _ = try? reader.readUInt8()
        return (try? reader.readUInt32()) ?? 0
    }

    private func copyInBackground(_ request: CopyRequest, session: SFTPSession) -> Latch<Result<CopyOutcome, CopyError>> {
        let ended = Latch<Result<CopyOutcome, CopyError>>()
        Thread.detachNewThread {
            ended.set(copyOne(request, session: session))
        }
        return ended
    }

    // Waits until the server has had no new request for a while: the copy is waiting for the reply held back.
    private func waitUntilQuiet(_ server: MemorySFTPServer) {
        var count = -1
        var quietSince = Date()
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let now = server.requests.count
            if now != count {
                count = now
                quietSince = Date()
            } else if Date().timeIntervalSince(quietSince) > 0.5 {
                return
            }
            usleep(20_000)
        }
        Issue.record("The server never went quiet")
    }
}
