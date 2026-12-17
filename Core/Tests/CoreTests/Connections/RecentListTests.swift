// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

struct RecentListTests {
    private static func typed(_ text: String, at seconds: Int64 = 1_796_800_000, account: String? = nil) -> RecentEntry {
        RecentEntry(choice: .typed(text), account: account.flatMap { ServerAccount(text: $0) }, seconds: seconds)
    }

    private static func file(_ recents: String...) -> [UInt8] {
        Array(#"{"version": 1, "recents": ["#.utf8) + Array(recents.joined(separator: ", ").utf8) + Array("]}".utf8)
    }

    private static func decodeProblem(_ text: String) -> SiteFile.Problem? {
        do {
            _ = try RecentList.decode(Array(text.utf8))
            return nil
        } catch {
            return error as? SiteFile.Problem
        }
    }

    @Test("Notes choices with the newest first")
    func notesNewestFirst() {
        var list = RecentList()
        list.note(Self.typed("a"))
        list.note(Self.typed("b"))
        list.note(Self.typed("c"))
        #expect(list.entries.map(\.choice) == [.typed("c"), .typed("b"), .typed("a")])
    }

    @Test("Moves a choice noted again to the top, with its new date and account, and never twice")
    func movesAgainToTop() {
        var list = RecentList()
        list.note(Self.typed("a", at: 1))
        list.note(Self.typed("b", at: 2))
        list.note(Self.typed("a", at: 3, account: "eloy@a:22"))

        #expect(list.entries == [Self.typed("a", at: 3, account: "eloy@a:22"), Self.typed("b", at: 2)])
    }

    @Test("Keeps no more than the limit, letting the oldest go")
    func keepsTheLimit() {
        var list = RecentList()
        for number in 0...RecentList.limit {
            list.note(Self.typed("h\(number)"))
        }
        #expect(list.entries.count == RecentList.limit)
        #expect(!list.entries.contains { $0.choice == .typed("h0") })
        #expect(list.entries.first?.choice == .typed("h\(RecentList.limit)"))
    }

    @Test("Removes one choice, and all of them")
    func removes() {
        var list = RecentList()
        let site = UUID()
        list.note(Self.typed("a"))
        list.note(RecentEntry(choice: .site(site), account: nil, seconds: 5))

        list.remove(.site(site))
        #expect(list.entries.map(\.choice) == [.typed("a")])
        list.remove(.typed("zzz"))
        #expect(list.entries.count == 1)
        list.removeAll()
        #expect(list.entries.isEmpty)
    }

    @Test("Reads back what it wrote")
    func roundTrips() throws {
        var list = RecentList()
        list.note(Self.typed("eloy@host:2222", at: 10, account: "eloy@host:2222"))
        list.note(RecentEntry(choice: .site(UUID()), account: ServerAccount(text: "deploy@[::1]:22"), seconds: 1_796_800_000))
        list.note(Self.typed("raspi", at: -5))

        let decoded = try RecentList.decode(list.encoded())

        #expect(decoded.list == list)
        #expect(decoded.skipped == 0)
    }

    @Test("Skips a recent entry that is not a safe target or that does not say what it is", arguments: [
        #"{"typed": "-x", "seconds": 1}"#,
        #"{"typed": "a b", "seconds": 1}"#,
        #"{"typed": 5, "seconds": 1}"#,
        #"{"site": "E621E1F8-C36C-495A-93FC-0C247A3E6E5F", "typed": "host", "seconds": 1}"#,
        #"{"seconds": 1}"#,
        #"{"site": "not-a-uuid", "seconds": 1}"#,
        #"{"typed": "host"}"#,
        #"{"typed": "host", "seconds": "1"}"#,
        #"{"typed": "host", "seconds": 1.5}"#,
        #"{"typed": "host", "seconds": true}"#,
        "7",
    ])
    func skipsBadEntries(entry: String) throws {
        let decoded = try RecentList.decode(Self.file(entry, #"{"typed": "good", "seconds": 1}"#))
        #expect(decoded.list.entries.map(\.choice) == [.typed("good")])
        #expect(decoded.skipped == 1)
    }

    @Test("Reads a typed target in the form the app writes it, and an account that is not one as none")
    func normalisesTyped() throws {
        let decoded = try RecentList.decode(Self.file(#"{"typed": "  root@host:22 ", "account": "x", "seconds": 1}"#))
        #expect(decoded.list.entries == [RecentEntry(choice: .typed("root@host:22"), account: nil, seconds: 1)])
    }

    @Test("Reads no more entries than the limit and counts the rest as skipped")
    func readsUpToTheLimit() throws {
        let entries = (0..<25).map { #"{"typed": "h\#($0)", "seconds": \#($0)}"# }
        let decoded = try RecentList.decode(Self.file(entries.joined(separator: ", ")))
        #expect(decoded.list.entries.count == 20)
        #expect(decoded.list.entries.first?.choice == .typed("h0"))
        #expect(decoded.skipped == 5)
    }

    @Test("Keeps the first of two entries for the same choice")
    func keepsFirstOfTwo() throws {
        let decoded = try RecentList.decode(Self.file(#"{"typed": "h", "seconds": 2}"#, #"{"typed": "h", "seconds": 1}"#))
        #expect(decoded.list.entries == [RecentEntry(choice: .typed("h"), account: nil, seconds: 2)])
        #expect(decoded.skipped == 1)
    }

    @Test("Says what is wrong with a file that is not a recents file", arguments: [
        ("", SiteFile.Problem.notJSON),
        (#"{"version":1}"#, .wrongShape),
        (#"{"version":1,"recents":{}}"#, .wrongShape),
        (#"{"version":1,"sites":[]}"#, .wrongShape),
        (#"{"version":2,"recents":[]}"#, .newerVersion(2)),
    ])
    func refusesFiles(text: String, problem: SiteFile.Problem) {
        #expect(Self.decodeProblem(text) == problem)
    }

    @Test("Refuses a recents file over the limit without reading it")
    func refusesLargeFiles() {
        let garbage = [UInt8](repeating: UInt8(ascii: "x"), count: SiteFile.maxBytes + 1)
        #expect(throws: SiteFile.Problem.tooLarge) {
            try RecentList.decode(garbage)
        }
    }
}
