// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

struct ParsedTargetExample: Sendable {
    var text: String
    var user: String?
    var host: String
    var port: UInt16?

    init(_ text: String, user: String? = nil, host: String, port: UInt16? = nil) {
        self.text = text
        self.user = user
        self.host = host
        self.port = port
    }
}

@Test("Parses a valid target", arguments: [
    ParsedTargetExample("192.168.1.10", host: "192.168.1.10"),
    ParsedTargetExample("root@192.168.1.10", user: "root", host: "192.168.1.10"),
    ParsedTargetExample("root@192.168.1.10:2222", user: "root", host: "192.168.1.10", port: 2222),
    ParsedTargetExample("pi.local:22", host: "pi.local", port: 22),
    ParsedTargetExample("host:00022", host: "host", port: 22),
    ParsedTargetExample("host:1", host: "host", port: 1),
    ParsedTargetExample("[::1]:2222", host: "::1", port: 2222),
    ParsedTargetExample("[::1]", host: "::1"),
    ParsedTargetExample("root@[fe80::1%en0]", user: "root", host: "fe80::1%en0"),
    ParsedTargetExample("[pi.local]:22", host: "pi.local", port: 22),
    ParsedTargetExample("user@corp@host", user: "user@corp", host: "host"),
    ParsedTargetExample(
        "a.b+c_d-e@my-host_1.example.com:65535",
        user: "a.b+c_d-e",
        host: "my-host_1.example.com",
        port: 65535
    ),
    ParsedTargetExample("  root@host \n", user: "root", host: "host"),
    ParsedTargetExample("\troot@host\r\n", user: "root", host: "host"),
    ParsedTargetExample(String(repeating: "a", count: 253), host: String(repeating: "a", count: 253)),
    ParsedTargetExample(
        String(repeating: "u", count: 255) + "@host",
        user: String(repeating: "u", count: 255),
        host: "host"
    ),
])
func parsesValidTarget(example: ParsedTargetExample) throws {
    let target = try ConnectionTarget(parsing: example.text)

    #expect(target.user == example.user)
    #expect(target.host == example.host)
    #expect(target.port == example.port)
}

@Test("Refuses a target without a host", arguments: ["", "   ", "\n", "root@", "[]", "root@[]", ":22"])
func refusesMissingHost(text: String) {
    #expect(throws: ConnectionTargetError.emptyHost) {
        try ConnectionTarget(parsing: text)
    }
}

@Test("Refuses a target with an empty user", arguments: ["@host", "@", "@host:22"])
func refusesEmptyUser(text: String) {
    #expect(throws: ConnectionTargetError.emptyUser) {
        try ConnectionTarget(parsing: text)
    }
}

@Test("Refuses a host that ssh or a shell could read as something else", arguments: [
    "-oProxyCommand=x",
    "-v",
    "root@-host",
    "[-x]",
    "host;id",
    "host$(id)",
    "host`id`",
    "host|id",
    "host&id",
    "ho st",
    "host\nx",
    "host\u{0}x",
    "host/path",
    "host\\x",
    "host'x",
    "host\"x",
    "host=x",
    "host,other",
    "host%name",
    "hóst",
    "h\u{03BF}st",
    "host\u{00A0}",
    "::1",
    "fe80::1%en0",
    "[::1/64]",
    String(repeating: "a", count: 254),
])
func refusesUnsafeHost(text: String) {
    #expect(throws: ConnectionTargetError.invalidHost) {
        try ConnectionTarget(parsing: text)
    }
}

@Test("Refuses a user that ssh or a shell could read as something else", arguments: [
    "-l@host",
    "-oProxyCommand=x@host",
    "$(id)@host",
    "ro ot@host",
    "ro;ot@host",
    "ro:ot@host",
    "ro/ot@host",
    "ro\\ot@host",
    "ro\not@host",
    "ro\u{0}ot@host",
    "üser@host",
    String(repeating: "u", count: 256) + "@host",
])
func refusesUnsafeUser(text: String) {
    #expect(throws: ConnectionTargetError.invalidUser) {
        try ConnectionTarget(parsing: text)
    }
}

@Test("Refuses a port that is not a number from 1 to 65535", arguments: [
    "host:0",
    "host:00000",
    "host:65536",
    "host:99999",
    "host:123456",
    "host:000022",
    "host:" + String(repeating: "9", count: 40),
    "host:",
    "host:22x",
    "host:x22",
    "host:-1",
    "host:+22",
    "host: 22",
    "host:2 2",
    "host:\u{FF11}\u{FF12}",
    "host:\u{0661}\u{0662}",
    "[::1]:",
    "[::1]:0",
    "sftp://host",
])
func refusesInvalidPort(text: String) {
    #expect(throws: ConnectionTargetError.invalidPort) {
        try ConnectionTarget(parsing: text)
    }
}

@Test("Refuses brackets that do not close around the host", arguments: ["[::1", "root@[::1", "[::1]x", "[::1]22", "[::1]]"])
func refusesUnbalancedBrackets(text: String) {
    #expect(throws: ConnectionTargetError.unbalancedBrackets) {
        try ConnectionTarget(parsing: text)
    }
}

private let lettersAndDigits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

private func asciiCharacters(where isAccepted: (String) -> Bool) -> String {
    let accepted = (UInt8(0)...127).filter { isAccepted("a\(Character(UnicodeScalar($0)))a") }
    return String(decoding: accepted, as: UTF8.self)
}

@Test("Accepts only letters, digits and . _ - @ + inside a user")
func userCharacters() {
    let accepted = asciiCharacters { (try? ConnectionTarget(user: $0, host: "h", port: nil)) != nil }

    #expect(accepted.sorted() == (lettersAndDigits + "._-@+").sorted())
}

@Test("Accepts only letters, digits and . - _ inside a host written without brackets")
func hostCharacters() {
    let accepted = asciiCharacters { (try? ConnectionTarget(parsing: $0))?.host == $0 }

    #expect(accepted.sorted() == (lettersAndDigits + ".-_").sorted())
}

@Test("Accepts a colon and a percent sign as well inside a host written in brackets")
func bracketedHostCharacters() {
    let accepted = asciiCharacters { (try? ConnectionTarget(parsing: "[\($0)]"))?.host == $0 }

    #expect(accepted.sorted() == (lettersAndDigits + ".-_:%").sorted())
}

@Test("Builds the same target from its parts as from text")
func buildsFromParts() throws {
    let target = try ConnectionTarget(user: "root", host: "::1", port: 2222)

    #expect(target == (try ConnectionTarget(parsing: "root@[::1]:2222")))
    #expect(target.user == "root")
    #expect(target.host == "::1")
    #expect(target.port == 2222)
}

@Test("Applies the same rules to a target built from its parts")
func checksParts() {
    #expect(throws: ConnectionTargetError.invalidUser) {
        try ConnectionTarget(user: "-x", host: "h", port: nil)
    }
    #expect(throws: ConnectionTargetError.emptyUser) {
        try ConnectionTarget(user: "", host: "h", port: nil)
    }
    #expect(throws: ConnectionTargetError.invalidHost) {
        try ConnectionTarget(user: nil, host: "h;x", port: nil)
    }
    #expect(throws: ConnectionTargetError.invalidHost) {
        try ConnectionTarget(user: nil, host: "-h", port: nil)
    }
    #expect(throws: ConnectionTargetError.emptyHost) {
        try ConnectionTarget(user: nil, host: "", port: nil)
    }
    #expect(throws: ConnectionTargetError.invalidPort) {
        try ConnectionTarget(user: nil, host: "h", port: 0)
    }
}

@Test("Names a target the way ssh saves it in known_hosts", arguments: [
    ("h", "h"),
    ("root@h:22", "h"),
    ("h:2222", "[h]:2222"),
    ("[::1]", "::1"),
    ("root@[::1]:2222", "[::1]:2222"),
    ("[fe80::1%en0]:22", "fe80::1%en0"),
])
func namesForKnownHosts(text: String, name: String) throws {
    #expect(try ConnectionTarget(parsing: text).knownHostsName == name)
}

@Test("Writes a target as it was parsed, and the text parses back into the same target", arguments: [
    "eloy@host:2222",
    "host",
    "eloy@host",
    "host:22",
    "[::1]:22",
    "root@[fe80::1%en0]",
])
func writesText(text: String) throws {
    let target = try ConnectionTarget(parsing: text)
    #expect(target.text == text)
    #expect(try ConnectionTarget(parsing: target.text) == target)
}

@Test("Writes a host with a percent sign between brackets even without a colon, so the text parses back")
func writesPercentInBrackets() throws {
    let target = try ConnectionTarget(user: nil, host: "a%b", port: 22)
    #expect(target.text == "[a%b]:22")
    #expect(try ConnectionTarget(parsing: target.text) == target)
}
