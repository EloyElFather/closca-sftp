// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

struct SiteDraftTests {
    private static let home = "/Users/x"

    private static func draft(
        name: String = "Web",
        host: String = "10.0.0.5",
        port: String = "",
        user: String = "",
        remoteFolder: String = "",
        localFolder: String = "",
        identityFile: String = "",
        jump: String = ""
    ) -> SiteDraft {
        var draft = SiteDraft()
        draft.name = name
        draft.host = host
        draft.port = port
        draft.user = user
        draft.remoteFolder = remoteFolder
        draft.localFolder = localFolder
        draft.identityFile = identityFile
        draft.jump = jump
        return draft
    }

    @Test("Makes a site with no user nor port out of a name and a host")
    func makesSite() throws {
        let draft = Self.draft()

        #expect(draft.problems(home: Self.home).isEmpty)
        let site = try #require(draft.site(id: nil, keeping: nil, home: Self.home))
        #expect(site.name == "Web")
        #expect(site.target == (try ConnectionTarget(user: nil, host: "10.0.0.5", port: nil)))
        #expect(site.remoteFolder == nil)
        #expect(site.localFolder == nil)
        #expect(site.color == nil)
        #expect(site.lastAccount == nil)
    }

    @Test("Makes a site with every field it shows", arguments: [false, true])
    func makesFullSite(withID: Bool) throws {
        var draft = Self.draft(port: "2222", user: "eloy", remoteFolder: "~/www", localFolder: "/Users/x/Sites")
        draft.color = .green
        let id = UUID()

        let site = try #require(draft.site(id: withID ? id : nil, keeping: nil, home: Self.home))

        #expect(site.target == (try ConnectionTarget(parsing: "eloy@10.0.0.5:2222")))
        #expect(site.remoteFolder == "~/www")
        #expect(site.localFolder == "/Users/x/Sites")
        #expect(site.color == .green)
        #expect((site.id == id) == withID)
    }

    @Test("Reads a port with blanks around it", arguments: [("2222", UInt16(2222)), (" 22 ", 22), ("00022", 22)])
    func readsPort(text: String, port: UInt16) throws {
        let site = try #require(Self.draft(port: text).site(id: nil, keeping: nil, home: Self.home))
        #expect(site.target.port == port)
    }

    @Test("Says a port that is not a number is not one", arguments: ["abc", "22x", "-1", "+22", "２２", "2 2"])
    func refusesPortThatIsNotANumber(text: String) {
        let draft = Self.draft(port: text)
        #expect(draft.problems(home: Self.home) == [.port: .portNotANumber])
        #expect(draft.site(id: nil, keeping: nil, home: Self.home) == nil)
    }

    @Test("Refuses a port out of range", arguments: ["0", "70000", "65536", "000000", "99999999999999999999"])
    func refusesPortOutOfRange(text: String) {
        #expect(Self.draft(port: text).problems(home: Self.home) == [.port: .target(.invalidPort)])
    }

    @Test("Refuses a host that is not one", arguments: [
        ("", ConnectionTargetError.emptyHost),
        ("   ", .emptyHost),
        ("-x", .invalidHost),
        ("a b", .invalidHost),
        ("[::1]", .invalidHost),
        ("[web]", .invalidHost),
    ])
    func refusesHost(text: String, reason: ConnectionTargetError) {
        #expect(Self.draft(host: text).problems(home: Self.home) == [.host: .target(reason)])
    }

    @Test("Takes blanks off the host, and takes an IPv6 address without brackets")
    func trimsHost() throws {
        #expect(try #require(Self.draft(host: " web.example \n").site(id: nil, keeping: nil, home: Self.home)).target.host == "web.example")
        #expect(try #require(Self.draft(host: "fe80::1%en0").site(id: nil, keeping: nil, home: Self.home)).target.host == "fe80::1%en0")
    }

    @Test("Says the port goes in its own field when the host has a colon and is not an IPv6 address", arguments: [
        "web.example:22",
        "web:",
        "10.0.0.5:2222",
        "a:b:c",
        ":::",
        "fe80::1%",
        "fe80::1%en0:22x",
        " web:22 ",
        "[::1]:22",
        "[web]:22",
        "web:22]",
    ])
    func refusesPortInHost(text: String) {
        #expect(Self.draft(host: text).problems(home: Self.home) == [.host: .portInHost])
        #expect(Self.draft(host: text).site(id: nil, keeping: nil, home: Self.home) == nil)
    }

    @Test("Takes an IPv6 address in the host, with or without a zone", arguments: ["::1", "2001:db8::1", "::ffff:10.0.0.5", "fe80::1%en0", "fe80::1%a%b", " ::1 "])
    func takesAddressInHost(text: String) {
        #expect(Self.draft(host: text).problems(home: Self.home).isEmpty)
        #expect(Self.draft(host: text).site(id: nil, keeping: nil, home: Self.home) != nil)
    }

    @Test("Refuses a user that is not one, and takes an empty one as none")
    func checksUser() throws {
        #expect(Self.draft(user: "a b").problems(home: Self.home) == [.user: .target(.invalidUser)])
        #expect(Self.draft(user: "-x").problems(home: Self.home) == [.user: .target(.invalidUser)])
        #expect(try #require(Self.draft(user: "  ").site(id: nil, keeping: nil, home: Self.home)).target.user == nil)
        #expect(try #require(Self.draft(user: " eloy ").site(id: nil, keeping: nil, home: Self.home)).target.user == "eloy")
    }

    @Test("Refuses a name that does not pass the rules of a site", arguments: [
        ("", SavedSite.Problem.nameEmpty),
        ("  ", .nameEmpty),
        ("a\tb", .nameHasControl),
        ("a\u{202E}b", .nameHasHidden),
        (String(repeating: "日", count: 81), .nameTooLong),
    ])
    func refusesName(text: String, problem: SavedSite.Problem) {
        #expect(Self.draft(name: text).problems(home: Self.home) == [.name: .site(problem)])
    }

    @Test("Makes the folder of this Mac absolute from the home directory", arguments: [
        ("~/Sitios", "/Users/x/Sitios"),
        ("~", "/Users/x"),
        ("/Volumes/Datos", "/Volumes/Datos"),
    ])
    func expandsLocalFolder(text: String, path: String) throws {
        let site = try #require(Self.draft(localFolder: text).site(id: nil, keeping: nil, home: Self.home))
        #expect(site.localFolder == path)
    }

    @Test("Refuses a folder of this Mac that is not absolute or has a control character", arguments: [
        ("Sitios", SavedSite.Problem.pathNotAbsolute),
        ("~otro/x", .pathNotAbsolute),
        (" /Users/x", .pathNotAbsolute),
        ("/Users/x/a\nb", .pathInvalid),
    ])
    func refusesLocalFolder(text: String, problem: SavedSite.Problem) {
        #expect(Self.draft(localFolder: text).problems(home: Self.home) == [.localFolder: .site(problem)])
    }

    @Test("Keeps the folder on the server as typed, for the server to resolve, and refuses one with a NUL")
    func checksRemoteFolder() throws {
        for text in ["~/www", "www", "/var/www"] {
            #expect(try #require(Self.draft(remoteFolder: text).site(id: nil, keeping: nil, home: Self.home)).remoteFolder == text)
        }
        #expect(Self.draft(remoteFolder: "/a\u{0}b").problems(home: Self.home) == [.remoteFolder: .site(.folderInvalid)])
        #expect(
            Self.draft(remoteFolder: String(repeating: "a", count: 4_097)).problems(home: Self.home)
                == [.remoteFolder: .site(.folderInvalid)]
        )
    }

    @Test("Takes a folder of blanks alone as none")
    func takesBlankFoldersAsNone() throws {
        let site = try #require(Self.draft(remoteFolder: "  ", localFolder: " \n").site(id: nil, keeping: nil, home: Self.home))
        #expect(site.remoteFolder == nil)
        #expect(site.localFolder == nil)
    }

    @Test("Makes the key of the site absolute from the home directory, and takes an empty one as none", arguments: [
        ("~/.ssh/id_prod", "/Users/x/.ssh/id_prod" as String?),
        ("/Volumes/Llave/id", "/Volumes/Llave/id"),
        ("/Users/x/keys/100%/id", "/Users/x/keys/100%/id"),
        ("  ", nil),
        ("", nil),
    ])
    func takesKey(text: String, path: String?) throws {
        let site = try #require(Self.draft(identityFile: text).site(id: nil, keeping: nil, home: Self.home))
        #expect(site.identityFile == path)
    }

    @Test("Refuses a key that is not a full path of this Mac or has a control character", arguments: [
        ("id_rsa", SavedSite.Problem.pathNotAbsolute),
        ("~otro/id", .pathNotAbsolute),
        ("/Users/x/id\nrm", .pathInvalid),
    ])
    func refusesKey(text: String, problem: SavedSite.Problem) {
        let draft = Self.draft(identityFile: text)
        #expect(draft.problems(home: Self.home) == [.identityFile: .site(problem)])
        #expect(draft.site(id: nil, keeping: nil, home: Self.home) == nil)
    }

    @Test("Says one problem for each field that has one")
    func tellsEveryProblem() {
        let draft = Self.draft(
            name: "", host: "-x", port: "abc", user: "a b", remoteFolder: "/a\u{0}", localFolder: "x", identityFile: "k", jump: "@b"
        )

        #expect(draft.problems(home: Self.home) == [
            .name: .site(.nameEmpty),
            .host: .target(.invalidHost),
            .port: .portNotANumber,
            .user: .target(.invalidUser),
            .identityFile: .site(.pathNotAbsolute),
            .remoteFolder: .site(.folderInvalid),
            .localFolder: .site(.pathNotAbsolute),
            .jump: .target(.emptyUser),
        ])
        #expect(draft.site(id: nil, keeping: nil, home: Self.home) == nil)
    }

    @Test("Gives back the same site it was made from, with the key, the jump and the last account it keeps")
    func keepsSite() throws {
        let site = try SavedSite(
            name: "Producción",
            target: try ConnectionTarget(parsing: "deploy@10.20.0.14:2222"),
            identityFile: "/Users/x/.ssh/id_prod",
            jump: try ConnectionTarget(parsing: "bastion"),
            remoteFolder: "/var/www",
            localFolder: "/Users/x/web",
            color: .red,
            lastAccount: ServerAccount(text: "deploy@10.20.0.14:2222")
        )
        let draft = SiteDraft(site: site)

        #expect(draft.name == "Producción")
        #expect(draft.host == "10.20.0.14")
        #expect(draft.port == "2222")
        #expect(draft.user == "deploy")
        #expect(draft.identityFile == "/Users/x/.ssh/id_prod")
        #expect(draft.jump == "bastion")
        #expect(draft.site(id: site.id, keeping: site, home: Self.home) == site)
    }

    @Test("Shows the server on the way as user@host:port, and makes a site that goes through it, with blanks around taken off", arguments: [
        ("bastion", "bastion"),
        (" ops@bastion.example:2222 ", "ops@bastion.example:2222"),
        ("ops@[fe80::1%en0]:22", "ops@[fe80::1%en0]:22"),
        ("10.0.0.1", "10.0.0.1"),
    ])
    func makesSiteWithJump(typed: String, text: String) throws {
        let site = try #require(Self.draft(jump: typed).site(id: nil, keeping: nil, home: Self.home))

        #expect(site.jump == (try ConnectionTarget(parsing: text)))
        #expect(SiteDraft(site: site).jump == text)
        #expect(Self.draft(jump: typed).problems(home: Self.home).isEmpty)
    }

    @Test("Takes an empty server on the way, or one of blanks alone, as none")
    func takesEmptyJumpAsNone() throws {
        #expect(try #require(Self.draft(jump: "").site(id: nil, keeping: nil, home: Self.home)).jump == nil)
        #expect(try #require(Self.draft(jump: "   ").site(id: nil, keeping: nil, home: Self.home)).jump == nil)
    }

    @Test("Refuses a server on the way that is not a place to connect to, and says why", arguments: [
        ("-oProxyCommand=x", ConnectionTargetError.invalidHost),
        ("a@-b", .invalidHost),
        ("bastion:0", .invalidPort),
        ("bastion:22:22", .invalidHost),
        ("@bastion", .emptyUser),
        ("[::1", .unbalancedBrackets),
        ("b;touch x", .invalidHost),
        ("sftp://bastion", .invalidPort),
    ])
    func refusesJump(typed: String, problem: ConnectionTargetError) {
        let draft = Self.draft(jump: typed)

        #expect(draft.problems(home: Self.home) == [.jump: .target(problem)])
        #expect(draft.site(id: nil, keeping: nil, home: Self.home) == nil)
    }

    @Test("Forgets the last account once the place to connect to changes, and keeps the key and the jump it shows")
    func dropsLastAccountOfAnotherTarget() throws {
        let site = try SavedSite(
            name: "Producción",
            target: try ConnectionTarget(parsing: "deploy@10.20.0.14"),
            identityFile: "/Users/x/.ssh/id_prod",
            jump: try ConnectionTarget(parsing: "bastion"),
            lastAccount: ServerAccount(text: "deploy@10.20.0.14:22")
        )
        var draft = SiteDraft(site: site)
        draft.host = "10.20.0.15"

        let changed = try #require(draft.site(id: site.id, keeping: site, home: Self.home))

        #expect(changed.lastAccount == nil)
        #expect(changed.identityFile == site.identityFile)
        #expect(changed.jump == site.jump)
    }

    @Test("Takes the server on the way the sheet shows, so that it can be changed or taken away")
    func changesJump() throws {
        let site = try SavedSite(
            name: "Producción",
            target: try ConnectionTarget(parsing: "deploy@10.20.0.14"),
            jump: try ConnectionTarget(parsing: "bastion")
        )
        var draft = SiteDraft(site: site)
        draft.jump = "ops@other:2200"
        let changed = try #require(draft.site(id: site.id, keeping: site, home: Self.home))
        draft.jump = ""
        let removed = try #require(draft.site(id: site.id, keeping: site, home: Self.home))

        #expect(changed.jump == (try ConnectionTarget(parsing: "ops@other:2200")))
        #expect(removed.jump == nil)
    }

    @Test("Takes the key the sheet shows, so that it can be changed or taken away")
    func changesKey() throws {
        let site = try SavedSite(
            name: "Producción",
            target: try ConnectionTarget(parsing: "deploy@10.20.0.14"),
            identityFile: "/Users/x/.ssh/id_prod"
        )
        var draft = SiteDraft(site: site)
        draft.identityFile = "/Users/x/.ssh/id_new"
        let changed = try #require(draft.site(id: site.id, keeping: site, home: Self.home))
        draft.identityFile = ""
        let removed = try #require(draft.site(id: site.id, keeping: site, home: Self.home))

        #expect(changed.identityFile == "/Users/x/.ssh/id_new")
        #expect(removed.identityFile == nil)
    }

    @Test("Fills the fields of a recent entry or of a name of the configuration, named as its target")
    func fillsFromEntry() throws {
        let recent = ServerEntry(typed: try TypedDestination(parsing: "eloy@host:2222"), section: .recents)
        let draft = SiteDraft(entry: recent)
        #expect(draft.host == "host")
        #expect(draft.user == "eloy")
        #expect(draft.port == "2222")
        #expect(draft.name == "eloy@host:2222")
        #expect(draft.remoteFolder == "")
        #expect(draft.jump == "")

        let alias = try #require(ServerEntry(alias: "raspi", section: .config))
        #expect(SiteDraft(entry: alias).host == "raspi")
        #expect(SiteDraft(entry: alias).name == "raspi")
        #expect(SiteDraft(entry: alias).port == "")

        let address = ServerEntry(typed: try TypedDestination(parsing: "sftp://host/srv"), section: .typed)
        #expect(SiteDraft(entry: address).remoteFolder == "/srv")

        let site = try SavedSite(name: "Web", target: try ConnectionTarget(parsing: "h"), color: .blue)
        #expect(SiteDraft(entry: ServerEntry(site: site, section: .saved)) == SiteDraft(site: site))
    }
}
