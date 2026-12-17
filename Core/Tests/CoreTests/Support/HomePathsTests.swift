// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Paths of the home among the arguments of ssh")
struct HomePathsTests {
    private static let resolved = ResolvedHost(
        account: try! ServerAccount(user: "root", host: "127.0.0.1", port: 1),
        options: [], jump: nil, unapplied: [], configurationChoseAccount: false
    )

    private static let helper = builtProductURL("sftp-askpass")

    @Test("Finds the known hosts of the person among the arguments the app gives ssh")
    func findsStandardKnownHosts() {
        let found = HomePaths.found(in: SSHCommand.arguments(for: Self.resolved, knownHosts: .standard, askpassURL: Self.helper))

        #expect(found == [#"UserKnownHostsFile="~/.ssh/known_hosts" "~/.ssh/known_hosts2""#])
    }

    @Test("Finds a path inside the home, written out or with ~, and nothing else", arguments: [
        ("identityfile=\"/Users/someone/.ssh/id\"", true),
        ("/Users/someone", true),
        ("~/x", true),
        ("/Users/someoneelse/x", false),
        ("/tmp/test/known_hosts", false),
    ])
    func findsHome(argument: String, found: Bool) {
        #expect(!HomePaths.found(in: [argument], home: "/Users/someone").isEmpty == found)
    }

    @Test("Takes only the helper it is told of, between quotes, for no file of the person", arguments: [
        (#"KnownHostsCommand="/Users/someone/build/sftp-askpass" --role hostkey %H %t %f"#, false),
        (#"KnownHostsCommand="/Users/someone/other/sftp-askpass" --role hostkey %H %t %f"#, true),
        (#"KnownHostsCommand=/Users/someone/build/sftp-askpass --role hostkey %H %t %f"#, true),
        (#"KnownHostsCommand="/Users/someone/build/sftp-askpass" ~/.ssh/known_hosts"#, true),
        (#"UserKnownHostsFile="/Users/someone/build/sftp-askpass" "/Users/someone/.ssh/known_hosts""#, true),
    ])
    func allowsOnlyTheHelper(argument: String, found: Bool) {
        let programs = ["/Users/someone/build/sftp-askpass"]

        #expect(!HomePaths.found(in: [argument], home: "/Users/someone", allowing: programs).isEmpty == found)
    }

    @Test("Finds nothing among the arguments of a test with its own known hosts")
    func findsNothingInTests() {
        #expect(HomePaths.found(in: SSHCommand.arguments(for: Self.resolved, knownHosts: .forTests, askpassURL: Self.helper)).isEmpty)
    }
}
