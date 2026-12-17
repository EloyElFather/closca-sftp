// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

struct ServerAccountTests {
    @Test("Reads an account written with its user, host and port")
    func readsText() throws {
        let account = try #require(ServerAccount(text: "eloy@host:22"))
        #expect(account.user == "eloy")
        #expect(account.host == "host")
        #expect(account.port == 22)
        #expect(account.text == "eloy@host:22")
    }

    @Test("Refuses text that lacks a part or that is not a safe target", arguments: [
        "host:22",
        "eloy@host",
        "eloy@host:0",
        "-x@host:22",
        "",
        "eloy@-host:22",
        "eloy@host:65536",
    ])
    func refusesText(text: String) {
        #expect(ServerAccount(text: text) == nil)
    }

    @Test("Writes an IPv6 address between brackets")
    func writesIPv6() {
        #expect(ServerAccount(text: "eloy@[::1]:22")?.text == "eloy@[::1]:22")
        #expect(ServerAccount(text: "eloy@[::1]:22")?.host == "::1")
    }

    @Test("Names the account as known_hosts keeps the key of its server: the host on port 22, and between brackets with any other", arguments: [
        ("eloy@host:22", "host"),
        ("eloy@host:2222", "[host]:2222"),
        ("eloy@[::1]:22", "::1"),
        ("eloy@[::1]:2200", "[::1]:2200"),
        ("eloy@10.0.0.1:1", "[10.0.0.1]:1"),
    ])
    func namesForKnownHosts(text: String, name: String) throws {
        #expect(try #require(ServerAccount(text: text)).knownHostsName == name)
    }

    @Test("Takes the account of a target only when it has a user and a port")
    func takesTarget() throws {
        #expect(ServerAccount(try ConnectionTarget(parsing: "eloy@host:2222")) == ServerAccount(text: "eloy@host:2222"))
        #expect(ServerAccount(try ConnectionTarget(parsing: "eloy@host")) == nil)
        #expect(ServerAccount(try ConnectionTarget(parsing: "host:22")) == nil)
    }

    @Test("Applies the rules of a target to an account made from its parts")
    func checksParts() throws {
        #expect(try ServerAccount(user: "eloy", host: "::1", port: 22).text == "eloy@[::1]:22")
        #expect(throws: ConnectionTargetError.invalidUser) {
            try ServerAccount(user: "a b", host: "host", port: 22)
        }
        #expect(throws: ConnectionTargetError.emptyUser) {
            try ServerAccount(user: "", host: "host", port: 22)
        }
        #expect(throws: ConnectionTargetError.invalidHost) {
            try ServerAccount(user: "eloy", host: "-h", port: 22)
        }
        #expect(throws: ConnectionTargetError.invalidPort) {
            try ServerAccount(user: "eloy", host: "host", port: 0)
        }
    }
}
