// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

struct TypedDestinationTests {
    @Test("Reads a target typed as today, with no folder", arguments: ["eloy@host:2222", "host", "[::1]:22", "root@[fe80::1%en0]"])
    func readsTarget(text: String) throws {
        let typed = try TypedDestination(parsing: text)
        #expect(typed.target == (try ConnectionTarget(parsing: text)))
        #expect(typed.folder == nil)
    }

    @Test("Takes blanks off both ends and keeps the capitals, as today")
    func trimsBlanks() throws {
        let typed = try TypedDestination(parsing: "  Root@Host.Example \n")
        #expect(typed.target.user == "Root")
        #expect(typed.target.host == "Host.Example")
        #expect(typed.target.port == nil)
        #expect(typed.folder == nil)
    }

    @Test("Reads an sftp address with its folder")
    func readsAddress() throws {
        let typed = try TypedDestination(parsing: "sftp://eloy@host:2222/var/www")
        #expect(typed.target == (try ConnectionTarget(parsing: "eloy@host:2222")))
        #expect(typed.folder == "/var/www")
        let address = try TypedDestination(parsing: "sftp://eloy@[::1]:22/x")
        #expect(address.target == (try ConnectionTarget(parsing: "eloy@[::1]:22")))
        #expect(address.folder == "/x")
    }

    @Test("Has no folder without a path, and the root with a slash alone")
    func readsAddressWithoutFolder() throws {
        #expect(try TypedDestination(parsing: "sftp://host").folder == nil)
        #expect(try TypedDestination(parsing: "sftp://host").target == (try ConnectionTarget(parsing: "host")))
        #expect(try TypedDestination(parsing: "sftp://host/").folder == "/")
        #expect(try TypedDestination(parsing: "  sftp://host/x \n").folder == "/x")
        #expect(try TypedDestination(parsing: "\tsftp://host/y\r\n").folder == "/y")
    }

    @Test("Takes the scheme in any capitals and decodes the escapes of the folder")
    func decodesFolder() throws {
        #expect(try TypedDestination(parsing: "SFTP://host/a%20b").folder == "/a b")
        #expect(try TypedDestination(parsing: "sftp://host/%e2%82%AC%2Fx").folder == "/€/x")
        #expect(try TypedDestination(parsing: "sftp://host/a b@c:d").folder == "/a b@c:d")
        #expect(try TypedDestination(parsing: "sftp://host/a b@c:d").target == (try ConnectionTarget(parsing: "host")))
        #expect(try TypedDestination(parsing: "sftp://eloy@corp@host/x").target.user == "eloy@corp")
    }

    @Test("Reads a folder that starts at the home directory as one from the home directory, only at the start", arguments: [
        ("sftp://host/~/x", "~/x"),
        ("sftp://host/~", "~"),
        ("sftp://host/~/", "~/"),
        ("sftp://host/%7E/x", "~/x"),
        ("sftp://host/%7e", "~"),
        ("sftp://host/~x", "/~x"),
        ("sftp://host/a/~/b", "/a/~/b"),
        ("sftp://host//~/x", "//~/x"),
    ])
    func readsHomeFolder(text: String, folder: String) throws {
        #expect(try TypedDestination(parsing: text).folder == folder)
    }

    @Test("Takes a folder of 4096 bytes once decoded, and refuses one of more")
    func limitsFolder() throws {
        let longest = String(repeating: "a", count: SavedSite.maxFolderBytes - 1)
        #expect(SavedSite.maxFolderBytes == 4_096)
        #expect(try TypedDestination(parsing: "sftp://host/" + longest).folder?.utf8.count == 4_096)
        #expect(try TypedDestination(parsing: "sftp://host/" + String(repeating: "%61", count: 4_095)).folder?.utf8.count == 4_096)
        #expect(try TypedDestination(parsing: "sftp://host/~/" + String(repeating: "a", count: 4_094)).folder?.utf8.count == 4_096)
        #expect(throws: TypedDestination.Problem.pathInvalid) {
            try TypedDestination(parsing: "sftp://host/" + longest + "a")
        }
        #expect(throws: TypedDestination.Problem.pathInvalid) {
            try TypedDestination(parsing: "sftp://host/" + String(repeating: "%61", count: 4_096))
        }
        #expect(throws: TypedDestination.Problem.pathInvalid) {
            try TypedDestination(parsing: "sftp://host/~/" + String(repeating: "a", count: 4_095))
        }
    }

    @Test("Refuses a folder with an escape that is not one, a control character or bytes that are not UTF-8", arguments: [
        "sftp://host/a%00b",
        "sftp://host/a%0Ab",
        "sftp://host/a%0db",
        "sftp://host/%FF",
        "sftp://host/a%2",
        "sftp://host/a%",
        "sftp://host/a%G1",
        "sftp://host/a\u{1B}b",
        "sftp://host/a\nb",
        "sftp://host/a%C2%85",
    ])
    func refusesFolder(text: String) {
        #expect(throws: TypedDestination.Problem.pathInvalid) {
            try TypedDestination(parsing: text)
        }
    }

    @Test("Refuses a password in the address, with any scheme or none, without saying it", arguments: [
        "sftp://eloy:secreto@host",
        "sftp://eloy:@host",
        "sftp://eloy:secreto@host:22/x",
        "sftp://eloy@corp:secreto@host",
        "ftp://eloy:secreto@host",
        "sftp://eloy:secreto@[::1]:22/x",
        "eloy:secreto@host",
        "eloy:@host",
        "eloy:secreto@host:22",
        "eloy@corp:secreto@host",
        "  eloy:secreto@host \n",
        "eloy:secr/eto@host",
        "eloy:secreto@[::1]:22",
        ":secreto@host",
        "sftp://u:pa/ss@h",
        "SFTP://u:pa/ss@h",
        "sftp://u:/@h",
        "sftp://h:22x/a@b",
        "sftp://[::1]:pa/a@b",
        "ftp://u:pa/ss@h",
    ])
    func refusesPassword(text: String) {
        #expect(throws: TypedDestination.Problem.passwordInAddress) {
            try TypedDestination(parsing: text)
        }
    }

    @Test("Takes what follows the first slash after the scheme as the folder, an @ and a colon included", arguments: [
        ("sftp://host:22/copias/yo@ejemplo.com", "host:22", "/copias/yo@ejemplo.com"),
        ("sftp://u:12/ss@h", "u:12", "/ss@h"),
        ("sftp://[::1]:22/a@b", "[::1]:22", "/a@b"),
        ("sftp://eloy@[::1]:22/x:y@z", "eloy@[::1]:22", "/x:y@z"),
        ("sftp://eloy@host/a:b@c", "eloy@host", "/a:b@c"),
    ])
    func takesFolderWithAt(text: String, target: String, folder: String) throws {
        let typed = try TypedDestination(parsing: text)
        #expect(typed.target == (try ConnectionTarget(parsing: target)))
        #expect(typed.folder == folder)
    }

    @Test("Takes the colons of an IPv6 address in brackets for no password", arguments: ["eloy@[::1]:22", "[::1]", "[::1]:22", "eloy@[fe80::1%en0]:2222"])
    func takesAddressWithColons(text: String) throws {
        #expect(try TypedDestination(parsing: text).target == (try ConnectionTarget(parsing: text)))
    }

    @Test("Says no more than that a password was in the address", arguments: [
        "sftp://eloy:secreto@host", "eloy:secreto@host", "eloy:secr/eto@host", "sftp://eloy:secr/eto@host",
    ])
    func keepsPasswordOutOfProblem(text: String) {
        do {
            _ = try TypedDestination(parsing: text)
            Issue.record("A password was taken")
        } catch {
            #expect(!String(describing: error).contains("secr"))
            #expect(!String(reflecting: error).contains("secr"))
        }
    }

    @Test("Takes an @ in the folder when the authority has no colon outside brackets", arguments: [
        ("sftp://host/a@b", "host"),
        ("sftp://[::1]/a@b", "[::1]"),
        ("sftp://eloy@[fe80::1%en0]/a@b", "eloy@[fe80::1%en0]"),
        ("sftp://eloy@host/a@b", "eloy@host"),
    ])
    func takesAtInFolder(text: String, target: String) throws {
        let typed = try TypedDestination(parsing: text)
        #expect(typed.target == (try ConnectionTarget(parsing: target)))
        #expect(typed.folder == "/a@b")
    }

    @Test("Refuses an address of another protocol", arguments: ["ftp://host", "https://host/x", "ssh://host", "SFTPX://host", "svn+ssh://host", "s3://bucket"])
    func refusesOtherScheme(text: String) {
        #expect(throws: TypedDestination.Problem.notSFTP) {
            try TypedDestination(parsing: text)
        }
    }

    @Test("Refuses with the reason of the target what is not a place to connect to", arguments: [
        ("sftp://", ConnectionTargetError.emptyHost),
        ("sftp://-x", .invalidHost),
        ("sftp://a b", .invalidHost),
        ("sftp://eloy@", .emptyHost),
        ("-oProxyCommand=x", .invalidHost),
        ("host:99999", .invalidPort),
        ("", .emptyHost),
        ("sftp:/host", .invalidPort),
        ("user@host://x", .invalidPort),
        ("1sftp://host", .invalidPort),
        ("://host", .emptyHost),
        ("sftp://u:pa/ss", .invalidPort),
        ("sftp://eloy@h:pa/x@y", .invalidPort),
        ("sftp://[::1/a@b", .unbalancedBrackets),
    ])
    func refusesTarget(text: String, reason: ConnectionTargetError) {
        #expect(throws: TypedDestination.Problem.target(reason)) {
            try TypedDestination(parsing: text)
        }
    }

    @Test("Tells a word to search for from a place to connect to", arguments: [
        ("raspi", false),
        ("prod", false),
        ("web-01", false),
        ("", false),
        ("a@b", true),
        ("10.0.0.5", true),
        ("host:22", true),
        ("sftp://x", true),
        ("prod.corp", true),
        ("a/b", true),
    ])
    func tellsShape(text: String, hasShape: Bool) {
        #expect(TypedDestination.hasShape(text) == hasShape)
    }
}
