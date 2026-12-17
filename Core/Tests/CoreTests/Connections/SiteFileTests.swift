// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

struct SiteFileTests {
    private static let good = #"{"id": "E621E1F8-C36C-495A-93FC-0C247A3E6E5F", "name": "Good", "host": "good.example"}"#

    private static func file(_ sites: String...) -> [UInt8] {
        Array(#"{"version": 1, "sites": ["#.utf8) + Array(sites.joined(separator: ", ").utf8) + Array("]}".utf8)
    }

    private static func decodeProblem(_ text: String) -> SiteFile.Problem? {
        decodeProblem(Array(text.utf8))
    }

    private static func decodeProblem(_ bytes: [UInt8]) -> SiteFile.Problem? {
        do {
            _ = try SiteFile.decode(bytes)
            return nil
        } catch {
            return error as? SiteFile.Problem
        }
    }

    private static func site(id: UUID = UUID(), _ fields: [(String, String)] = []) -> String {
        var pairs = [("id", "\"\(id.uuidString)\""), ("name", "\"Site\""), ("host", "\"h.example\"")]
        for (key, value) in fields {
            if let index = pairs.firstIndex(where: { $0.0 == key }) {
                pairs[index].1 = value
            } else {
                pairs.append((key, value))
            }
        }
        return "{" + pairs.map { "\"\($0.0)\": \($0.1)" }.joined(separator: ", ") + "}"
    }

    @Test("Reads back what it wrote, with every field and with only the required ones")
    func roundTrips() throws {
        let account = try #require(ServerAccount(text: "deploy@[fe80::1%en0]:2222"))
        let full = try SavedSite(
            name: "Producción",
            target: try ConnectionTarget(parsing: "deploy@[fe80::1%en0]:2222"),
            identityFile: "/Users/someone/.ssh/id_ed25519",
            jump: try ConnectionTarget(parsing: "eloy@bastion.example:22"),
            remoteFolder: "~/www \"x\"\n",
            localFolder: "/Users/someone/Sitios web",
            color: .purple,
            lastAccount: account
        )
        let bare = try SavedSite(name: "x", target: try ConnectionTarget(parsing: "h"))

        let decoded = try SiteFile.decode(SiteFile.encode([full, bare]))

        #expect(decoded.sites == [full, bare])
        #expect(decoded.skipped == 0)
    }

    @Test("Writes the keys in order and indented, with only the fields a site has")
    func writesSortedAndIndented() throws {
        let id = try #require(UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"))
        let site = try SavedSite(id: id, name: "Web", target: try ConnectionTarget(parsing: "root@h:22"), color: .red)

        let text = String(decoding: SiteFile.encode([site]), as: UTF8.self)

        #expect(text == """
        {
          "sites" : [
            {
              "color" : "red",
              "host" : "h",
              "id" : "E621E1F8-C36C-495A-93FC-0C247A3E6E5F",
              "name" : "Web",
              "port" : 22,
              "user" : "root"
            }
          ],
          "version" : 1
        }
        """)
    }

    @Test("Refuses a file over the limit without reading it")
    func refusesLargeFiles() {
        let garbage = [UInt8](repeating: UInt8(ascii: "x"), count: SiteFile.maxBytes + 1)
        #expect(Self.decodeProblem(garbage) == .tooLarge)
        #expect(Self.decodeProblem([UInt8](repeating: UInt8(ascii: "x"), count: SiteFile.maxBytes)) == .notJSON)
    }

    @Test("Says what is wrong with a file that is not JSON or not shaped as a site file", arguments: [
        ("", SiteFile.Problem.notJSON),
        ("{", .notJSON),
        ("5", .notJSON),
        ("[1,2]", .wrongShape),
        (#"{"version":1}"#, .wrongShape),
        (#"{"version":"1","sites":[]}"#, .wrongShape),
        (#"{"version":1,"sites":{}}"#, .wrongShape),
        (#"{"version":true,"sites":[]}"#, .wrongShape),
        (#"{"version":0,"sites":[]}"#, .wrongShape),
        (#"{"version":1.5,"sites":[]}"#, .wrongShape),
        (#"{"sites":[]}"#, .wrongShape),
        (#"{"version":2,"sites":[]}"#, .newerVersion(2)),
        (#"{"version":7}"#, .newerVersion(7)),
    ])
    func refusesFiles(text: String, problem: SiteFile.Problem) {
        #expect(Self.decodeProblem(text) == problem)
    }

    @Test("Refuses arrays nested as deep as a whole file without failing")
    func refusesDeepNesting() {
        #expect(Self.decodeProblem([UInt8](repeating: UInt8(ascii: "["), count: SiteFile.maxBytes)) == .notJSON)
    }

    @Test("Reads a file with no sites")
    func readsEmpty() throws {
        let decoded = try SiteFile.decode(Array(#"{"version": 1, "sites": []}"#.utf8))
        #expect(decoded.sites.isEmpty)
        #expect(decoded.skipped == 0)
    }

    @Test("Skips a site that does not pass its rules and reads the others", arguments: [
        ("host", #""-oProxyCommand=x""#),
        ("host", #""a;b""#),
        ("host", "5"),
        ("port", "0"),
        ("port", "65536"),
        ("port", #""22""#),
        ("port", "22.5"),
        ("port", "true"),
        ("port", "null"),
        ("user", #""a b""#),
        ("user", "7"),
        ("color", #""pink""#),
        ("jump", #""a,b""#),
        ("jump", "3"),
        ("identityFile", #""id_ed25519""#),
        ("localFolder", #""/a\nb""#),
        ("remoteFolder", #""/a\u0000b""#),
        ("name", #""a\u001bb""#),
        ("name", #""  ""#),
        ("name", "1"),
    ])
    func skipsBadSites(key: String, value: String) throws {
        let other = Self.good.replacingOccurrences(of: "E621", with: "F621")

        let decoded = try SiteFile.decode(Self.file(Self.good, Self.site([(key, value)]), other))

        #expect(decoded.sites.map(\.name) == ["Good", "Good"])
        #expect(decoded.skipped == 1)
    }

    @Test("Skips a site without a name, without a host, without an id or with an id that is not a UUID", arguments: [
        #"{"id": "E621E1F8-C36C-495A-93FC-0C247A3E6E5A", "host": "h"}"#,
        #"{"id": "E621E1F8-C36C-495A-93FC-0C247A3E6E5A", "name": "x"}"#,
        #"{"name": "x", "host": "h"}"#,
        #"{"id": "not-a-uuid", "name": "x", "host": "h"}"#,
        #"{"id": 5, "name": "x", "host": "h"}"#,
        "12",
        "[]",
        #""text""#,
    ])
    func skipsIncompleteSites(site: String) throws {
        let decoded = try SiteFile.decode(Self.file(site, Self.good))
        #expect(decoded.sites.map(\.name) == ["Good"])
        #expect(decoded.skipped == 1)
    }

    @Test("Reads a site whose last account is not an account, without it")
    func dropsBadLastAccount() throws {
        for value in [#""x""#, "5", #""host:22""#] {
            let decoded = try SiteFile.decode(Self.file(Self.site([("lastAccount", value)])))
            #expect(decoded.sites.count == 1)
            #expect(decoded.sites.first?.lastAccount == nil)
            #expect(decoded.skipped == 0)
        }
    }

    @Test("Reads the port, the user, the folders, the color and the jump of a site")
    func readsFields() throws {
        let decoded = try SiteFile.decode(Self.file(Self.site([
            ("user", #""deploy""#), ("port", "2222"), ("jump", #""eloy@bastion:22""#), ("remoteFolder", #""~/www""#),
            ("localFolder", #""/Users/x""#), ("identityFile", #""/k""#), ("color", #""blue""#),
            ("lastAccount", #""deploy@h.example:2222""#),
        ])))
        let site = try #require(decoded.sites.first)
        #expect(site.target == (try ConnectionTarget(parsing: "deploy@h.example:2222")))
        #expect(site.jump == (try ConnectionTarget(parsing: "eloy@bastion:22")))
        #expect(site.remoteFolder == "~/www")
        #expect(site.localFolder == "/Users/x")
        #expect(site.identityFile == "/k")
        #expect(site.color == .blue)
        #expect(site.lastAccount == ServerAccount(text: "deploy@h.example:2222"))
    }

    @Test("Keeps the first of two sites with the same id")
    func keepsFirstOfTwoIDs() throws {
        let id = UUID()
        let first = Self.site(id: id)
        let second = Self.site(id: id, [("name", #""Second""#)])

        let decoded = try SiteFile.decode(Self.file(first, second))

        #expect(decoded.sites.map(\.name) == ["Site"])
        #expect(decoded.skipped == 1)
    }

    @Test("Reads no more sites than the limit and counts the rest as skipped")
    func readsUpToTheLimit() throws {
        let sites = (0...SiteFile.maxSites).map { _ in Self.site() }
        let decoded = try SiteFile.decode(Self.file(sites.joined(separator: ", ")))
        #expect(decoded.sites.count == SiteFile.maxSites)
        #expect(decoded.skipped == 1)
    }

    @Test("Ignores a key it does not know")
    func ignoresUnknownKeys() throws {
        let decoded = try SiteFile.decode(Self.file(Self.site([("favourite", "true"), ("notes", #"{"a": [1]}"#)])))
        #expect(decoded.sites.count == 1)
        #expect(decoded.skipped == 0)
    }
}
