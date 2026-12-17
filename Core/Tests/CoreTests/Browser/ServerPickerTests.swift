// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Server picker", .timeLimit(.minutes(1)))
@MainActor
struct ServerPickerTests {
    private struct Fixture {
        let produccion: SavedSite
        let pruebas: SavedSite
        let prodCorp: SavedSite
        let recents: [RecentEntry]
        let aliases = ["raspi", "nas"]

        var sites: [SavedSite] {
            [pruebas, produccion, prodCorp]
        }
    }

    private static func fixture() throws -> Fixture {
        let produccion = try SavedSite(name: "Producción", target: try ConnectionTarget(parsing: "deploy@10.20.0.14"), color: .red)
        let typed = ["root@192.168.1.10"] + (1...6).map { "admin@web\($0)" }
        return Fixture(
            produccion: produccion,
            pruebas: try SavedSite(name: "Pruebas", target: try ConnectionTarget(parsing: "deploy@10.20.0.30:2222")),
            prodCorp: try SavedSite(name: "prod.corp", target: try ConnectionTarget(parsing: "root@otro.example"), jump: try ConnectionTarget(parsing: "bastion")),
            recents: [RecentEntry(choice: .site(produccion.id), account: nil, seconds: 9)]
                + typed.enumerated().map { RecentEntry(choice: .typed($1), account: nil, seconds: Int64(8 - $0)) }
        )
    }

    private static func rows(_ query: String, _ fixture: Fixture) -> ServerPicker.Rows {
        ServerPicker.rows(query: query, sites: fixture.sites, recents: fixture.recents, aliases: fixture.aliases)
    }

    private static func titles(_ rows: ServerPicker.Rows) -> [[String]] {
        rows.sections.map { $0.entries.map(\.title) }
    }

    private static func sections(_ rows: ServerPicker.Rows) -> [ServerEntry.Section] {
        rows.sections.map(\.section)
    }

    private static func selected(_ rows: ServerPicker.Rows) -> ServerEntry? {
        rows.sections.flatMap(\.entries).first { $0.id == rows.selection }
    }

    @Test("Gives each row the account it went to the last time: of a recent, the one it resolved to; of a site, its last one")
    func carriesAccounts() throws {
        let account = try #require(ServerAccount(text: "admin@typed:22"))
        let last = try #require(ServerAccount(text: "deploy@10.20.0.14:22"))
        let site = try SavedSite(name: "Producción", target: try ConnectionTarget(parsing: "deploy@10.20.0.14")).with(lastAccount: last)
        let recents = [
            RecentEntry(choice: .typed("admin@typed"), account: account, seconds: 2),
            RecentEntry(choice: .site(site.id), account: nil, seconds: 1),
        ]

        let rows = ServerPicker.rows(query: "", sites: [site], recents: recents, aliases: ["raspi"])

        let accounts = rows.sections.flatMap { section in section.entries.map { "\(section.section) \($0.account?.text ?? "none")" } }
        #expect(accounts == [
            "recents admin@typed:22", "recents deploy@10.20.0.14:22", "saved deploy@10.20.0.14:22", "config none",
        ])
        let typed = ServerPicker.rows(query: "admin@typed:22", sites: [site], recents: recents, aliases: [])
        #expect(typed.sections.first?.entries.first?.account == nil)
    }

    @Test("Shows five recents, the saved sites by name and the names of the configuration with nothing typed", arguments: ["", "   ", "\n"])
    func showsEverything(query: String) throws {
        let fixture = try Self.fixture()

        let rows = Self.rows(query, fixture)

        #expect(Self.sections(rows) == [.recents, .saved, .config])
        #expect(Self.titles(rows) == [
            ["Producción", "root@192.168.1.10", "admin@web1", "admin@web2", "admin@web3"],
            ["prod.corp", "Producción", "Pruebas"],
            ["raspi", "nas"],
        ])
        #expect(rows.selection == rows.sections.first?.entries.first?.id)
        #expect(rows.problem == nil)
    }

    @Test("Finds by name, host, user and name of the configuration, with every recent that matches, and picks the first")
    func findsByPart() throws {
        let fixture = try Self.fixture()

        let pro = Self.rows("pro", fixture)
        #expect(Self.sections(pro) == [.typed, .recents, .saved])
        #expect(Self.titles(pro) == [["pro"], ["Producción"], ["prod.corp", "Producción"]])
        #expect(Self.selected(pro)?.section == .recents)
        #expect(Self.selected(pro)?.title == "Producción")

        let admin = Self.rows("admin", fixture)
        #expect(Self.titles(admin) == [["admin"], (1...6).map { "admin@web\($0)" }])

        let deploy = Self.rows("DEPLOY", fixture)
        #expect(Self.titles(deploy) == [["DEPLOY"], ["Producción"], ["Producción", "Pruebas"]])

        let host = Self.rows("otro", fixture)
        #expect(Self.titles(host) == [["otro"], ["prod.corp"]])

        let port = Self.rows("2222", fixture)
        #expect(Self.titles(port) == [["2222"], ["Pruebas"]])

        let alias = Self.rows("ras", fixture)
        #expect(Self.titles(alias) == [["ras"], ["raspi"]])
        #expect(Self.selected(alias)?.kind == .alias("raspi"))
    }

    @Test("Finds a name without its accent and in other capitals, and picks it")
    func findsWithoutAccents() throws {
        let fixture = try Self.fixture()

        let rows = Self.rows("produccion", fixture)

        #expect(Self.titles(rows) == [["produccion"], ["Producción"], ["Producción"]])
        #expect(Self.selected(rows)?.kind == .site(fixture.produccion))
    }

    @Test("Picks the row whose name is the word typed, over the row of what is typed")
    func picksExactName() throws {
        let fixture = try Self.fixture()

        let rows = Self.rows("raspi", fixture)

        #expect(Self.sections(rows) == [.typed, .config])
        #expect(Self.selected(rows)?.kind == .alias("raspi"))
        #expect(Self.selected(rows)?.section == .config)

        let saved = Self.rows("pruebas", fixture)
        #expect(Self.selected(saved)?.kind == .site(fixture.pruebas))
    }

    @Test("Picks the row named as the word whatever its capitals and accents, over a row found before it")
    func picksExactNameInAnyCase() throws {
        let web = try SavedSite(name: "web", target: try ConnectionTarget(parsing: "h1"))
        let webmail = try SavedSite(name: "Webmail", target: try ConnectionTarget(parsing: "h2"))
        let cafe = try SavedSite(name: "Café", target: try ConnectionTarget(parsing: "h3"))
        let cafeteria = try SavedSite(name: "cafetería", target: try ConnectionTarget(parsing: "h4"))
        let recents = [webmail, cafeteria].map { RecentEntry(choice: .site($0.id), account: nil, seconds: 1) }

        let upper = ServerPicker.rows(query: "WEB", sites: [web, webmail, cafe, cafeteria], recents: recents, aliases: [])
        let plain = ServerPicker.rows(query: "cafe", sites: [web, webmail, cafe, cafeteria], recents: recents, aliases: [])

        #expect(Self.selected(upper)?.kind == .site(web))
        #expect(Self.selected(plain)?.kind == .site(cafe))
    }

    @Test("Picks what is typed when nothing matches it")
    func picksTypedWhenNothingMatches() throws {
        let rows = Self.rows("zzz", try Self.fixture())

        #expect(Self.sections(rows) == [.typed])
        #expect(Self.selected(rows)?.kind == .typed(try TypedDestination(parsing: "zzz")))
        #expect(Self.selected(rows)?.destination == "zzz")
    }

    @Test("Picks what is typed when it has the shape of a place, whatever else matches it", arguments: [
        "10.20.0.1", "prod.corp", "deploy@10.20.0.14", "root@192.168.1.10",
    ])
    func picksTypedWithShape(query: String) throws {
        let fixture = try Self.fixture()

        let rows = Self.rows(query, fixture)

        #expect(rows.sections.first?.section == .typed)
        #expect(rows.sections.count > 1)
        #expect(Self.selected(rows)?.section == .typed)
        #expect(Self.selected(rows)?.kind == .typed(try TypedDestination(parsing: query)))
    }

    @Test("Shows the row of what is typed first, with the folder of an address")
    func showsTypedRowFirst() throws {
        let rows = Self.rows("  sftp://eloy@host:2222/srv \n", try Self.fixture())

        let typed = try #require(rows.sections.first)
        #expect(typed.section == .typed)
        #expect(typed.entries.map(\.destination) == ["eloy@host:2222"])
        #expect(typed.entries.first?.remoteFolder == "/srv")
    }

    @Test("Has no row of what is typed and says why for a place that is not one")
    func saysProblem() throws {
        let fixture = try Self.fixture()

        let rows = Self.rows("eloy@", fixture)

        #expect(!Self.sections(rows).contains(.typed))
        #expect(rows.problem == .target(.emptyHost))
        #expect(rows.selection == nil)

        let found = Self.rows("root@", fixture)
        #expect(found.problem == .target(.emptyHost))
        #expect(Self.selected(found)?.title == "root@192.168.1.10")
    }

    @Test("Says nothing of a word that is not a place but finds something, and says why when it finds nothing")
    func saysProblemOfWordOnlyWhenNothingMatches() throws {
        let site = try SavedSite(name: "mi servidor", target: try ConnectionTarget(parsing: "h"))

        let found = ServerPicker.rows(query: "mi serv", sites: [site], recents: [], aliases: [])
        #expect(found.problem == nil)
        #expect(Self.titles(found) == [["mi servidor"]])
        #expect(Self.selected(found)?.kind == .site(site))

        let none = ServerPicker.rows(query: "-oProxyCommand=x", sites: [site], recents: [], aliases: [])
        #expect(none.sections.isEmpty)
        #expect(none.problem == .target(.invalidHost))
        #expect(none.selection == nil)
    }

    @Test("Shows no row at all for an address with a password, and says so", arguments: ["sftp://u:p@h", "sftp://raspi:x@raspi"])
    func showsNothingWithPassword(query: String) throws {
        let rows = Self.rows(query, try Self.fixture())

        #expect(rows.sections.isEmpty)
        #expect(rows.problem == .passwordInAddress)
        #expect(rows.selection == nil)
    }

    @Test("Shows no row for an address with a password, not even a site whose name holds that very text")
    func showsNothingWithPasswordThatFindsRows() throws {
        let site = try SavedSite(name: "copia de sftp://u:p@h", target: try ConnectionTarget(parsing: "u@h"))

        let rows = ServerPicker.rows(query: "sftp://u:p@h", sites: [site], recents: [], aliases: [])

        #expect(rows.sections.isEmpty)
        #expect(rows.problem == .passwordInAddress)
        #expect(rows.selection == nil)
    }

    @Test("Shows a recent of a site as the site of now, and leaves out one whose site is gone")
    func showsRecentsOfSites() throws {
        let fixture = try Self.fixture()
        let gone = RecentEntry(choice: .site(UUID()), account: nil, seconds: 10)

        let rows = ServerPicker.rows(query: "", sites: fixture.sites, recents: [gone] + fixture.recents, aliases: [])

        let recents = try #require(rows.sections.first)
        #expect(recents.section == .recents)
        #expect(recents.entries.count == ServerPicker.recentsShown)
        let first = try #require(recents.entries.first)
        #expect(first.kind == .site(fixture.produccion))
        #expect(first.title == "Producción")
        #expect(first.color == .red)
        #expect(first.choice == .site(fixture.produccion.id))
    }

    @Test("Shows no section with nothing to show, and picks nothing")
    func showsNothing() {
        let rows = ServerPicker.rows(query: "", sites: [], recents: [], aliases: [])

        #expect(rows.sections.isEmpty)
        #expect(rows.selection == nil)
        #expect(rows.problem == nil)
    }

    @Test("Makes rows of the same site in two sections apart, and tells what each row is")
    func describesRows() throws {
        let fixture = try Self.fixture()

        let rows = Self.rows("", fixture)

        let ids = rows.sections.flatMap(\.entries).map(\.id)
        #expect(Set(ids).count == ids.count)
        let saved = try #require(rows.sections.first { $0.section == .saved }?.entries)
        #expect(saved.first?.hasJump == true)
        #expect(saved.first?.destination == "root@otro.example")
        #expect(saved.last?.destination == "deploy@10.20.0.30:2222")
        let config = try #require(rows.sections.last?.entries.first)
        #expect(config.choice == .typed("raspi"))
        #expect(config.color == nil)
        #expect(!config.hasJump)
    }

    @Test("Leaves out a name of the configuration that is not a host")
    func leavesOutBadAlias() {
        let rows = ServerPicker.rows(query: "", sites: [], recents: [], aliases: ["-x", "ok", "a b"])

        #expect(Self.titles(rows) == [["ok"]])
    }

    @Test("Works out the rows of a thousand sites and a thousand names quickly")
    func isQuick() throws {
        let sites = try (0..<1_000).map { try SavedSite(name: "site \($0)", target: try ConnectionTarget(parsing: "u@h\($0).example")) }
        let aliases = (0..<1_000).map { "alias\($0)" }
        let start = Date()

        let rows = ServerPicker.rows(query: "a", sites: sites, recents: [], aliases: aliases)

        #expect(Date().timeIntervalSince(start) < 0.5)
        #expect(rows.sections.map(\.entries.count) == [1, 1_000, 1_000])
    }

    // MARK: The picker of a window

    private static func eventually(seconds: TimeInterval = 30, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private static func ids(_ picker: ServerPicker) -> [ServerEntry.ID] {
        picker.rows.sections.flatMap(\.entries).map(\.id)
    }

    @Test("Moves the selection through every row in order, and stays at either end")
    func movesSelection() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        await temporary.catalog.start()
        for name in ["b", "a", "c"] {
            #expect(await temporary.catalog.save(try SavedSite(name: name, target: try ConnectionTarget(parsing: "h"))))
        }
        let picker = ServerPicker(catalog: temporary.catalog)
        let ids = Self.ids(picker)
        #expect(ids.count == 3)
        #expect(picker.selection == ids[0])
        #expect(picker.selected?.title == "a")

        picker.moveSelection(by: -1)
        #expect(picker.selection == ids[0])
        picker.moveSelection(by: 1)
        #expect(picker.selection == ids[1])
        picker.moveSelection(by: 1)
        picker.moveSelection(by: 1)
        #expect(picker.selection == ids[2])
        #expect(picker.selected?.title == "c")
        picker.moveSelection(by: -2)
        #expect(picker.selection == ids[0])
        picker.selection = nil
        picker.moveSelection(by: 1)
        #expect(picker.selection == ids[0])
        picker.selection = nil
        picker.moveSelection(by: -1)
        #expect(picker.selection == ids[2])
    }

    @Test("Works the rows out again when the query changes, and picks again")
    func picksAgainOnQuery() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        await temporary.catalog.start()
        #expect(await temporary.catalog.save(try SavedSite(name: "web", target: try ConnectionTarget(parsing: "h"))))
        let picker = ServerPicker(catalog: temporary.catalog)
        picker.moveSelection(by: 1)

        picker.query = "zzz"

        #expect(picker.rows.sections.map(\.section) == [.typed])
        #expect(picker.selected?.destination == "zzz")

        #expect(await temporary.catalog.save(try SavedSite(name: "web1", target: try ConnectionTarget(parsing: "h"))))
        picker.query = ""
        #expect(await Self.eventually { Self.ids(picker).count == 2 })
        picker.moveSelection(by: 1)
        #expect(picker.selected?.title == "web1")
        picker.query = "we"
        #expect(picker.selected?.title == "web")

        picker.query = "sftp://u:p@h"
        #expect(picker.selection == nil)
        #expect(picker.selected == nil)
        #expect(picker.rows.problem == .passwordInAddress)
    }

    @Test("Keeps the selection while its row stays when the catalog changes, and picks again when it goes")
    func keepsSelectionOnCatalogChange() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let b = try SavedSite(name: "b", target: try ConnectionTarget(parsing: "h"))
        #expect(await catalog.save(try SavedSite(name: "a", target: try ConnectionTarget(parsing: "h"))))
        #expect(await catalog.save(b))
        let picker = ServerPicker(catalog: catalog)
        picker.moveSelection(by: 1)
        #expect(picker.selected?.title == "b")

        #expect(await catalog.save(try SavedSite(name: "0 first", target: try ConnectionTarget(parsing: "h"))))

        #expect(await Self.eventually { Self.ids(picker).count == 3 })
        #expect(picker.selected?.title == "b")

        #expect(await catalog.remove(b.id))
        #expect(await Self.eventually { Self.ids(picker).count == 2 })
        #expect(picker.selected?.title == "0 first")
    }
}
