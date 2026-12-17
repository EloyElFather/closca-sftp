// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Options bound from the ssh configuration")
struct BoundOptionsTests {
    private typealias Dump = [(key: String, value: [UInt8])]

    // As `ssh -F none -G -- 192.168.1.10` writes it on this Mac, shortened.
    private static let baselineLines: [(String, String)] = [
        ("host", "192.168.1.10"),
        ("user", "eloy"),
        ("hostname", "192.168.1.10"),
        ("port", "22"),
        ("addressfamily", "any"),
        ("compression", "no"),
        ("identitiesonly", "no"),
        ("kbdinteractiveauthentication", "yes"),
        ("passwordauthentication", "yes"),
        ("pubkeyauthentication", "true"),
        ("connectionattempts", "1"),
        ("numberofpasswordprompts", "3"),
        ("ciphers", "chacha20-poly1305@openssh.com,aes128-gcm@openssh.com,aes256-ctr"),
        ("hostkeyalgorithms", "ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512"),
        ("kexalgorithms", "mlkem768x25519-sha256,curve25519-sha256"),
        ("casignaturealgorithms", "ssh-ed25519,rsa-sha2-512"),
        ("macs", "umac-64-etm@openssh.com,hmac-sha2-256"),
        ("pubkeyacceptedalgorithms", "ssh-ed25519,rsa-sha2-512"),
        ("identityfile", "~/.ssh/id_rsa"),
        ("identityfile", "~/.ssh/id_ed25519"),
        ("globalknownhostsfile", "/etc/ssh/ssh_known_hosts /etc/ssh/ssh_known_hosts2"),
        ("userknownhostsfile", "/Users/someone/.ssh/known_hosts /Users/someone/.ssh/known_hosts2"),
        ("addkeystoagent", "false"),
        ("connecttimeout", "none"),
        ("stricthostkeychecking", "ask"),
        ("hashknownhosts", "no"),
        ("revokedhostkeys", "none"),
    ]

    private static func dump(_ lines: [(String, String)]) -> Dump {
        lines.map { (key: $0.0, value: Array($0.1.utf8)) }
    }

    private static var baseline: Dump {
        dump(baselineLines)
    }

    // The baseline with the lines of each key given in place of its own, and those of new keys at the end.
    private static func configured(_ changes: [(String, [String])]) -> Dump {
        var lines = baselineLines
        for (key, values) in changes {
            let at = lines.firstIndex { $0.0 == key } ?? lines.endIndex
            lines.removeAll { $0.0 == key }
            lines.insert(contentsOf: values.map { (key, $0) }, at: min(at, lines.endIndex))
        }
        return dump(lines)
    }

    private static func configured(_ key: String, _ values: String...) -> Dump {
        configured([(key, values)])
    }

    private static let target = try! ConnectionTarget(parsing: "192.168.1.10")

    private static func bind(
        _ configured: Dump,
        baseline: Dump = baseline,
        request: ConnectionRequest = ConnectionRequest(target: target)
    ) throws -> ResolvedHost {
        try BoundOptions.bind(configured: configured, baseline: baseline, request: request)
    }

    private static func option(_ key: String, _ value: String) -> BoundOption {
        BoundOption(key: key, value: value)
    }

    @Test("Has the closed list it says, and no other key")
    func hasClosedList() {
        #expect(BoundOptions.keys == [
            "hostname", "user", "port",
            "identityfile", "certificatefile", "identitiesonly", "identityagent",
            "pubkeyauthentication", "passwordauthentication", "kbdinteractiveauthentication",
            "preferredauthentications", "numberofpasswordprompts",
            "ciphers", "macs", "kexalgorithms", "hostkeyalgorithms", "pubkeyacceptedalgorithms", "casignaturealgorithms",
            "compression", "addressfamily", "connecttimeout", "connectionattempts",
            "stricthostkeychecking", "hashknownhosts", "revokedhostkeys",
            "proxyjump", "proxycommand",
        ])
    }

    @Test("Passes no option when the configuration changes nothing, and takes the account of ssh")
    func passesNothingUnchanged() throws {
        let resolved = try Self.bind(Self.baseline)

        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied.isEmpty)
        #expect(resolved.jump == nil)
        #expect(resolved.account == (try ServerAccount(user: "eloy", host: "192.168.1.10", port: 22)))
        #expect(!resolved.differs(from: Self.target))
    }

    @Test("Uses the host, the user and the port the configuration gives, as the destination and not as options")
    func usesHostUserAndPort() throws {
        let resolved = try Self.bind(Self.configured([
            ("hostname", ["10.20.0.5"]), ("user", ["root"]), ("port", ["2222"]),
        ]))

        #expect(resolved.account == (try ServerAccount(user: "root", host: "10.20.0.5", port: 2222)))
        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied.isEmpty)
    }

    @Test("Takes an IPv6 address as the host")
    func takesIPv6Host() throws {
        let resolved = try Self.bind(Self.configured("hostname", "fe80::1%en0"))

        #expect(resolved.account.host == "fe80::1%en0")
    }

    @Test("Refuses a host, a user or a port that are not safe to give ssh", arguments: [
        ("hostname", "pwn;touch x"), ("hostname", "-oProxyCommand=pwn"), ("hostname", ""), ("hostname", "pwn host"),
        ("user", "x;touch pwn"), ("user", "-pwn"), ("user", ""), ("user", "pwn$(id)"),
        ("port", "0"), ("port", "65536"), ("port", "22pwn"), ("port", ""), ("port", "-1"), ("port", "99999999999999999999"),
    ])
    func refusesUnsafeDestination(key: String, value: String) {
        #expect(throws: ResolveError.invalidValue(option: key)) {
            try Self.bind(Self.configured(key, value))
        }
    }

    @Test("Refuses an output without a host, a user or a port, or with two of one", arguments: ["hostname", "user", "port"])
    func refusesMissingDestination(key: String) {
        #expect(throws: ResolveError.outputMalformed) {
            try Self.bind(Self.configured([(key, [])]))
        }
        #expect(throws: ResolveError.outputMalformed) {
            try Self.bind(Self.configured([(key, ["1", "2"])]))
        }
    }

    @Test("Refuses an output where a changed option of the list has no line, or two of one that takes one", arguments: [
        ("identitiesonly", [] as [String]), ("identitiesonly", ["yes", "no"]), ("connecttimeout", ["5", "6"]),
        ("proxyjump", ["a", "b"]), ("identityfile", []), ("hostkeyalgorithms", ["ssh-ed25519", "rsa-sha2-512"]),
    ])
    func refusesWrongLineCount(key: String, values: [String]) {
        #expect(throws: ResolveError.outputMalformed) {
            try Self.bind(Self.configured([(key, values)]))
        }
    }

    @Test("Passes each value that passes its rule as it is", arguments: [
        ("identitiesonly", "yes"),
        ("compression", "yes"),
        ("passwordauthentication", "no"),
        ("kbdinteractiveauthentication", "no"),
        ("pubkeyauthentication", "false"),
        ("pubkeyauthentication", "unbound"),
        ("pubkeyauthentication", "host-bound"),
        ("identityagent", "none"),
        ("identityagent", "SSH_AUTH_SOCK"),
        ("identityagent", "/Users/a/agent.sock"),
        ("identityagent", "~/agent.sock"),
        ("ciphers", "aes128-ctr,aes256-gcm@openssh.com"),
        ("macs", "hmac-sha2-512"),
        ("kexalgorithms", "curve25519-sha256@libssh.org,diffie-hellman-group14-sha256"),
        ("pubkeyacceptedalgorithms", "+ssh-rsa"),
        ("casignaturealgorithms", "ssh-ed25519"),
        ("addressfamily", "inet"),
        ("addressfamily", "inet6"),
        ("connecttimeout", "0"),
        ("connecttimeout", "3600"),
        ("connectionattempts", "100"),
        ("numberofpasswordprompts", "0"),
        ("numberofpasswordprompts", "10"),
        ("preferredauthentications", "publickey,password"),
        ("preferredauthentications", "keyboard-interactive"),
        ("preferredauthentications", "PublicKey"),
        ("certificatefile", "/Users/a/id-cert.pub"),
        ("identityfile", "%d/.ssh/id_work"),
        ("hashknownhosts", "yes"),
        ("revokedhostkeys", "/Users/a/.ssh/revoked keys"),
    ])
    func passesValidValue(key: String, value: String) throws {
        let resolved = try Self.bind(Self.configured(key, value))

        #expect(resolved.options == [Self.option(key, value)])
        #expect(resolved.unapplied.isEmpty)
    }

    @Test("Refuses each value that does not pass its rule, and the connection is not tried", arguments: [
        ("identitiesonly", "true"), ("identitiesonly", "YES"), ("identitiesonly", ""),
        ("compression", "maybe"), ("compression", "true"),
        ("passwordauthentication", "true"), ("kbdinteractiveauthentication", "false"),
        ("pubkeyauthentication", "yes"), ("pubkeyauthentication", "no"), ("pubkeyauthentication", "pwn"),
        ("identityagent", "$HOME/pwn"), ("identityagent", "pwn/agent"), ("identityagent", ""), ("identityagent", "~pwn/agent"),
        ("ciphers", "aes128-ctr aes256-ctr"), ("ciphers", "pwn;touch"), ("ciphers", ""), ("ciphers", "aes*"),
        ("macs", "hmac sha2"), ("kexalgorithms", "a$(pwn)"), ("pubkeyacceptedalgorithms", "ssh-rsa\""),
        ("casignaturealgorithms", "pwn/x"), ("hostkeyalgorithms", "ssh-ed25519 pwn"), ("hostkeyalgorithms", ""),
        ("addressfamily", "INET"), ("addressfamily", "pwn"),
        ("connecttimeout", "3601"), ("connecttimeout", "-1"), ("connecttimeout", "10s"), ("connecttimeout", ""),
        ("connecttimeout", "99999999999999999999"),
        ("connectionattempts", "0"), ("connectionattempts", "101"), ("connectionattempts", "pwn"),
        ("numberofpasswordprompts", "11"), ("numberofpasswordprompts", "-1"),
        ("preferredauthentications", "a;pwn"), ("preferredauthentications", "a,,b"), ("preferredauthentications", ",a"),
        ("preferredauthentications", "a,"), ("preferredauthentications", ""), ("preferredauthentications", "public key"),
        ("preferredauthentications", "pwn2"),
        ("identityfile", ""), ("certificatefile", ""),
        ("proxyjump", "pwn;touch x"), ("proxyjump", "-oProxyCommand=pwn"),
        ("hashknownhosts", "true"), ("hashknownhosts", "YES"), ("hashknownhosts", ""),
        ("revokedhostkeys", ""), ("revokedhostkeys", "/Users/a/${HOME}/revoked"), ("revokedhostkeys", "${HOME}"),
        ("identityagent", "/Users/a/${HOME}/agent"), ("identityagent", "~/${X}"),
    ])
    func refusesInvalidValue(key: String, value: String) {
        #expect(throws: ResolveError.invalidValue(option: key)) {
            try Self.bind(Self.configured(key, value))
        }
    }

    @Test("Refuses a value with a control character, whatever its option", arguments: [
        ("identityfile", "/Users/a/id\rpwn"), ("identityagent", "/tmp/a\npwn"), ("user", "root\u{7F}"),
        ("ciphers", "aes128-ctr\u{1B}[2J"), ("certificatefile", "/a/\u{0}b"), ("identityfile", "/Users/a/id\u{7F}pwn"),
    ])
    func refusesControlCharacter(key: String, value: String) {
        #expect(throws: ResolveError.invalidValue(option: key)) {
            try Self.bind(Self.configured(key, value))
        }
    }

    @Test("Refuses a value that is not UTF-8")
    func refusesBytesThatAreNotText() {
        var configured = Self.configured("identityfile", "/Users/a/id")
        let index = configured.firstIndex { $0.key == "identityfile" }!
        configured[index].value += [0xFF]

        #expect(throws: ResolveError.invalidValue(option: "identityfile")) {
            try Self.bind(configured)
        }
    }

    @Test("Takes a value of 4,096 bytes, and refuses one of 4,097")
    func refusesLongValue() throws {
        let longest = "/" + String(repeating: "a", count: 4095)

        #expect(try Self.bind(Self.configured("identityagent", longest)).options == [Self.option("identityagent", longest)])
        #expect(throws: ResolveError.invalidValue(option: "identityagent")) {
            try Self.bind(Self.configured("identityagent", longest + "a"))
        }
    }

    @Test("Takes 32 keys, and refuses 33", arguments: ["identityfile", "certificatefile"])
    func refusesManyKeys(key: String) throws {
        let keys = (1...33).map { "/Users/a/key\($0)" }

        #expect(try Self.bind(Self.configured([(key, Array(keys.prefix(32)))])).options.count == 32)
        #expect(throws: ResolveError.invalidValue(option: key)) {
            try Self.bind(Self.configured([(key, keys)]))
        }
    }

    @Test("Passes every key file the configuration gives, one option each, as ssh -G writes them")
    func passesKeyFiles() throws {
        let resolved = try Self.bind(Self.configured([
            ("identityfile", ["/Users/a/my keys/id", "%d/.ssh/id_%h", "~/.ssh/id_work"]),
            ("certificatefile", ["/Users/a/id-cert.pub"]),
            ("identitiesonly", ["yes"]),
        ]))

        #expect(resolved.options == [
            Self.option("identityfile", "/Users/a/my keys/id"),
            Self.option("identityfile", "%d/.ssh/id_%h"),
            Self.option("identityfile", "~/.ssh/id_work"),
            Self.option("certificatefile", "/Users/a/id-cert.pub"),
            Self.option("identitiesonly", "yes"),
        ])
    }

    @Test("Uses only the key of the site, with its percent signs doubled and only that key offered, in place of those of the configuration")
    func usesKeyOfSite() throws {
        let request = ConnectionRequest(target: Self.target, identityFile: "/Users/a/keys/100%/id")
        let resolved = try Self.bind(Self.configured([
            ("identityfile", ["/Users/a/other"]), ("certificatefile", ["/Users/a/other-cert.pub"]), ("identitiesonly", ["no"]),
        ]), request: request)

        #expect(resolved.options == [
            Self.option("identityfile", "/Users/a/keys/100%%/id"),
            Self.option("identitiesonly", "yes"),
        ])
    }

    @Test("Uses the key of the site also when the configuration sets no key")
    func usesKeyOfSiteAlone() throws {
        let request = ConnectionRequest(target: Self.target, identityFile: "/Users/a/id")

        #expect(try Self.bind(Self.baseline, request: request).options == [
            Self.option("identityfile", "/Users/a/id"), Self.option("identitiesonly", "yes"),
        ])
    }

    @Test("Refuses a key of the site that is empty, has a control character or has ${, which ssh would expand", arguments: [
        "", "/Users/a/id\npwn", "/Users/a/${HOME}/id",
    ])
    func refusesBadKeyOfSite(path: String) {
        #expect(throws: ResolveError.invalidValue(option: "identityfile")) {
            try Self.bind(Self.baseline, request: ConnectionRequest(target: Self.target, identityFile: path))
        }
    }

    @Test("Refuses servers it does not know without asking only when the configuration says so, and names any other value as not applied", arguments: [
        ("true", true, [] as [String]),
        ("false", false, ["stricthostkeychecking"]),
        ("accept-new", false, ["stricthostkeychecking"]),
        ("ask", false, []),
        ("yes", false, ["stricthostkeychecking"]),
    ])
    func bindsStrictHostKeyChecking(value: String, refuses: Bool, unapplied: [String]) throws {
        let resolved = try Self.bind(Self.configured("stricthostkeychecking", value))

        #expect(resolved.strictHostKeyChecking == refuses)
        #expect(resolved.unapplied == unapplied)
        #expect(resolved.options.isEmpty)
    }

    @Test("Asks about servers it does not know when the configuration does not say otherwise")
    func asksAboutUnknownServersByDefault() throws {
        #expect(!(try Self.bind(Self.baseline)).strictHostKeyChecking)
    }

    @Test("Passes the socket of the agent with its percent signs doubled, since ssh -G has expanded it and ssh would again")
    func doublesPercentOfAgent() throws {
        let resolved = try Self.bind(Self.configured("identityagent", "/tmp/100%/agent"))

        #expect(resolved.options == [Self.option("identityagent", "/tmp/100%%/agent")])
    }

    @Test("Passes the file of revoked keys with its percent signs doubled, since ssh -G has expanded it and ssh would again")
    func doublesPercentOfRevokedKeys() throws {
        let resolved = try Self.bind(Self.configured("revokedhostkeys", "/Users/a/100%/revoked"))

        #expect(resolved.options == [Self.option("revokedhostkeys", "/Users/a/100%%/revoked")])
    }

    @Test("Tells whether ssh asks again for a password it was refused: with the three tries of ssh, or two or more", arguments: [
        ("0", false), ("1", false), ("2", true), ("10", true),
    ])
    func tellsWhetherPasswordIsAskedAgain(prompts: String, asksAgain: Bool) throws {
        #expect(try Self.bind(Self.configured("numberofpasswordprompts", prompts)).asksPasswordAgain == asksAgain)
        #expect(try Self.bind(Self.baseline).asksPasswordAgain)
    }

    @Test("Passes the options in the order of the closed list")
    func passesInOrder() throws {
        let resolved = try Self.bind(Self.configured([
            ("connecttimeout", ["7"]), ("ciphers", ["aes256-ctr"]), ("identitiesonly", ["yes"]), ("compression", ["yes"]),
        ]))

        #expect(resolved.options.map(\.key) == ["identitiesonly", "ciphers", "compression", "connecttimeout"])
    }

    @Test("Passes the host key algorithms so that ssh keeps preferring the kind of key it knows", arguments: [
        ("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-rsa,ssh-dss", "+ssh-rsa,ssh-dss"),
        ("ssh-ed25519,rsa-sha2-512", "-ecdsa-sha2-nistp256"),
        ("rsa-sha2-512", "-ssh-ed25519,ecdsa-sha2-nistp256"),
        ("ssh-rsa,ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512", "ssh-rsa,ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512"),
        ("rsa-sha2-512,ssh-ed25519", "rsa-sha2-512,ssh-ed25519"),
        ("ssh-ed25519,rsa-sha2-512,ssh-rsa", "ssh-ed25519,rsa-sha2-512,ssh-rsa"),
        ("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-ed25519", "ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-ed25519"),
        ("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-rsa,ssh-rsa", "ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-rsa,ssh-rsa"),
        ("ssh-ed25519,rsa-sha2-512,rsa-sha2-512", "ssh-ed25519,rsa-sha2-512,rsa-sha2-512"),
        ("ecdsa-sha2-nistp256,ssh-ed25519,rsa-sha2-512,ssh-rsa", "ecdsa-sha2-nistp256,ssh-ed25519,rsa-sha2-512,ssh-rsa"),
    ])
    func passesHostKeyAlgorithms(configured: String, passed: String) throws {
        let resolved = try Self.bind(Self.configured("hostkeyalgorithms", configured))

        #expect(resolved.options == [Self.option("hostkeyalgorithms", passed)])
    }

    @Test("Takes the jump of the configuration, by its rules")
    func takesJumpOfConfiguration() throws {
        let resolved = try Self.bind(Self.configured("proxyjump", "admin@bastion.example.com:2222"))

        #expect(resolved.jump == (try ConnectionTarget(parsing: "admin@bastion.example.com:2222")))
        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied.isEmpty)
    }

    @Test("Refuses more than one jump", arguments: ["a,b", "admin@a:22,b", ","])
    func refusesSeveralJumps(value: String) {
        #expect(throws: ResolveError.severalJumps) {
            try Self.bind(Self.configured("proxyjump", value))
        }
    }

    @Test("Takes the jump of the site over that of the configuration")
    func prefersJumpOfSite() throws {
        let jump = try ConnectionTarget(parsing: "root@site-bastion")
        let request = ConnectionRequest(target: Self.target, jump: jump)

        #expect(try Self.bind(Self.configured("proxyjump", "config-bastion"), request: request).jump == jump)
        #expect(try Self.bind(Self.baseline, request: request).jump == jump)
    }

    @Test("Lets a configuration that turns the proxy command off through, and refuses any other")
    func refusesProxyCommand() throws {
        #expect(try Self.bind(Self.configured("proxycommand", "none")).options.isEmpty)
        #expect(throws: ResolveError.proxyCommand) {
            try Self.bind(Self.configured("proxycommand", "nc %h %p"))
        }
        #expect(throws: ResolveError.proxyCommand) {
            try Self.bind(Self.configured("proxycommand", "none x"))
        }
    }

    @Test("Names the options the configuration changed and that are not applied, sorted and once each")
    func namesUnapplied() throws {
        let resolved = try Self.bind(Self.configured([
            ("userknownhostsfile", ["/tmp/pwn_known_hosts"]),
            ("hostkeyalias", ["other"]),
            ("localcommand", ["touch /tmp/pwn"]),
            ("permitlocalcommand", ["yes"]),
            ("addkeystoagent", ["true"]),
            ("sendenv", ["FOO", "BAR"]),
            ("ciphers", ["aes256-ctr"]),
        ]))

        #expect(resolved.unapplied == ["addkeystoagent", "hostkeyalias", "localcommand", "permitlocalcommand", "sendenv", "userknownhostsfile"])
        #expect(resolved.options == [Self.option("ciphers", "aes256-ctr")])
    }

    @Test("Does not take the name asked for an option, though an alias always differs from its host")
    func ignoresNameAsked() throws {
        #expect(try Self.bind(Self.configured("host", "raspi")).unapplied.isEmpty)
    }

    @Test("Names an option the configuration took away")
    func namesRemovedOption() throws {
        var configured = Self.baseline
        configured.removeAll { $0.key == "userknownhostsfile" }

        #expect(try Self.bind(configured).unapplied == ["userknownhostsfile"])
    }

    @Test("Does not name the variables that macOS sends, and names any other")
    func namesVariablesSentBeyondThoseOfMacOS() throws {
        let macOS = try Self.bind(Self.configured([("sendenv", ["LANG", "LC_*"])]))
        let more = try Self.bind(Self.configured([("sendenv", ["LANG", "LC_*", "FOO"])]))
        let fewer = try Self.bind(Self.configured([("sendenv", ["LANG"])]))

        #expect(macOS.unapplied.isEmpty)
        #expect(more.unapplied == ["sendenv"])
        #expect(fewer.unapplied == ["sendenv"])
    }

    @Test("Never carries the value it refused", arguments: [
        ("user", "x;touch pwn-marker"), ("identityagent", "$HOME/pwn-marker"), ("ciphers", "pwn-marker ssh"),
        ("identityfile", "/pwn-marker\r"), ("proxyjump", "pwn-marker;x"), ("connecttimeout", "pwn-marker"),
        ("proxycommand", "touch /tmp/pwn-marker"), ("proxyjump", "pwn-marker,b"),
    ])
    func carriesNoValue(key: String, value: String) {
        do {
            _ = try Self.bind(Self.configured(key, value))
            Issue.record("the value was taken")
        } catch {
            let shown = String(describing: error) + String(reflecting: error)
            #expect(!shown.contains("pwn-marker"))
        }
    }

    @Test("Tells when the account is not the one the target names", arguments: [
        ("192.168.1.10", [] as [(String, [String])], false),
        ("192.168.1.10", [("hostname", ["10.0.0.1"])], true),
        ("raspi", [("hostname", ["raspi"])], false),
        ("RasPi", [("hostname", ["raspi"])], false),
        ("root@192.168.1.10:22", [("user", ["root"])], false),
        ("root@192.168.1.10", [("user", ["admin"])], true),
        ("192.168.1.10:2222", [("port", ["2222"])], false),
        ("192.168.1.10:2222", [("port", ["22"])], true),
        ("192.168.1.10", [("user", ["root"])], true),
        ("192.168.1.10", [("port", ["2222"])], true),
    ] as [(String, [(String, [String])], Bool)])
    func tellsDifference(typed: String, changes: [(String, [String])], differs: Bool) throws {
        let target = try ConnectionTarget(parsing: typed)
        var configured = Self.configured(changes)
        if let user = target.user, !changes.contains(where: { $0.0 == "user" }) {
            configured = configured.map { $0.key == "user" ? (key: "user", value: Array(user.utf8)) : $0 }
        }
        let resolved = try Self.bind(configured, request: ConnectionRequest(target: target))

        #expect(resolved.differs(from: target) == differs)
    }
}
