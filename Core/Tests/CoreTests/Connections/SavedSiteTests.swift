// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

struct SavedSiteTests {
    private static let target = try! ConnectionTarget(parsing: "deploy@10.20.0.14")

    private static func problem(
        name: String = "Web",
        identityFile: String? = nil,
        remoteFolder: String? = nil,
        localFolder: String? = nil
    ) -> SavedSite.Problem? {
        do {
            _ = try SavedSite(
                name: name, target: target, identityFile: identityFile, remoteFolder: remoteFolder, localFolder: localFolder
            )
            return nil
        } catch {
            return error as? SavedSite.Problem
        }
    }

    @Test("Takes the spaces off both ends of the name")
    func trimsName() throws {
        #expect(try SavedSite(name: "  Producción ", target: Self.target).name == "Producción")
    }

    @Test("Refuses names that are empty, too long, with controls or with characters that do not show", arguments: [
        ("", SavedSite.Problem.nameEmpty),
        ("   ", .nameEmpty),
        (" \n\t", .nameEmpty),
        (String(repeating: "日", count: 81), .nameTooLong),
        ("a\tb", .nameHasControl),
        ("a\u{1B}", .nameHasControl),
        ("a\u{85}b", .nameHasControl),
        ("a\u{202E}b", .nameHasHidden),
        ("a\u{A0}b", .nameHasHidden),
        ("a\u{200B}b", .nameHasHidden),
        ("a\u{2028}b", .nameHasHidden),
    ])
    func refusesNames(name: String, problem: SavedSite.Problem) {
        #expect(Self.problem(name: name) == problem)
    }

    @Test("Takes names of up to 80 characters, with any letters, symbols or composed emoji", arguments: [
        String(repeating: "日", count: 80),
        "root@prod.corp",
        "a/b",
        "👩\u{200D}💻 web",
        "x",
    ])
    func takesNames(name: String) {
        #expect(Self.problem(name: name) == nil)
    }

    @Test("Refuses a name with nothing that shows, a joiner that joins nothing, a selector or a tag after nothing that shows, an object or a private character", arguments: [
        "\u{200D}",
        "\u{200C}\u{200D}",
        "\u{FE0F}",
        "\u{E0067}\u{E007F}",
        "a\u{200D}",
        "\u{200D}a",
        "a\u{200C}",
        "a\u{200D}\u{200D}b",
        "a\u{200D} b",
        "a \u{200C}b",
        "\u{FE0F}a",
        "a \u{FE0F}",
        "a\u{200D}\u{FE0F}b",
        "\u{E0062}a",
        "a\u{FFFC}",
        "\u{FFFC}",
        "a\u{E000}",
        "\u{F8FF}",
        "a\u{F0000}",
        "a\u{10FFFD}",
    ])
    func refusesNamesThatDoNotShow(name: String) {
        #expect(Self.problem(name: name) == .nameHasHidden)
    }

    @Test("Takes the joiners, selectors and tags that real text and emoji need", arguments: [
        "❤\u{FE0F}\u{200D}🔥 prod",
        "👨\u{200D}👩\u{200D}👧",
        "🏳\u{FE0F}\u{200D}🌈",
        "👩🏽\u{200D}💻 dev",
        "🏴\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F} Escocia",
        "1\u{FE0F}\u{20E3} uno",
        "Web ☺\u{FE0E}",
        "می\u{200C}خواهم",
    ])
    func takesNamesThatNeedJoiners(name: String) {
        #expect(Self.problem(name: name) == nil)
    }

    @Test("Refuses a key or a folder of this Mac that is not an absolute path", arguments: [
        "id_ed25519",
        "~/.ssh/id",
        "",
        "./id",
    ])
    func refusesRelativePaths(path: String) {
        #expect(Self.problem(identityFile: path) == .pathNotAbsolute)
        #expect(Self.problem(localFolder: path) == .pathNotAbsolute)
    }

    @Test("Refuses a key or a folder of this Mac with a control character or longer than the limit", arguments: [
        "/a\0b",
        "/a\nb",
        "/a\u{7F}",
        "/" + String(repeating: "a", count: 1024),
    ])
    func refusesInvalidPaths(path: String) {
        #expect(Self.problem(identityFile: path) == .pathInvalid)
        #expect(Self.problem(localFolder: path) == .pathInvalid)
    }

    @Test("Refuses a key whose path has ${, which ssh would expand, and takes a folder of this Mac with it", arguments: [
        "/Users/a/${HOME}/id",
        "/${X}",
        "/Users/a/${",
    ])
    func refusesKeyWithVariable(path: String) {
        #expect(Self.problem(identityFile: path) == .pathInvalid)
        #expect(Self.problem(localFolder: path) == nil)
    }

    @Test("Takes a key whose path has a dollar sign or a brace that is not ${", arguments: ["/Users/a/$HOME/id", "/Users/a/{x}/id", "/a/$/{b"])
    func takesKeyWithDollar(path: String) {
        #expect(Self.problem(identityFile: path) == nil)
    }

    @Test("Takes a key and a folder of this Mac with an absolute path of the longest length")
    func takesLongPaths() {
        let longest = "/" + String(repeating: "a", count: 1023)
        #expect(Self.problem(identityFile: longest, localFolder: longest) == nil)
        #expect(Self.problem(identityFile: "/Users/someone/.ssh/id_ed25519", localFolder: "/Users/someone/Sitios web") == nil)
    }

    @Test("Refuses a folder on the server with a NUL or longer than the limit", arguments: [
        "/var/www\0x",
        String(repeating: "a", count: 4097),
    ])
    func refusesRemoteFolders(folder: String) {
        #expect(Self.problem(remoteFolder: folder) == .folderInvalid)
    }

    @Test("Leaves the folder on the server for the server to resolve", arguments: [
        "~/www",
        "www",
        "/var/www",
        String(repeating: "a", count: 4096),
    ])
    func takesRemoteFolders(folder: String) {
        #expect(Self.problem(remoteFolder: folder) == nil)
    }

    @Test("Changes the last account and keeps everything else")
    func changesLastAccount() throws {
        let site = try SavedSite(
            name: "Web",
            target: Self.target,
            identityFile: "/k",
            jump: try ConnectionTarget(parsing: "bastion"),
            remoteFolder: "/srv",
            localFolder: "/l",
            color: .green
        )
        let account = try #require(ServerAccount(text: "deploy@10.20.0.14:22"))

        let changed = site.with(lastAccount: account)

        #expect(changed.lastAccount == account)
        #expect(changed.with(lastAccount: nil) == site)
        #expect(changed.id == site.id)
        #expect(changed.name == site.name)
        #expect(changed.jump == site.jump)
        #expect(changed.color == .green)
    }
}
