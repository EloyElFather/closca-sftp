// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Known host keys")
struct KnownHostKeysTests {
    private static let name = "[example.org]:2222"
    private static let first = HostKeyFixtures.first.fingerprint
    private static let second = HostKeyFixtures.second.fingerprint
    private static let ecdsa = HostKeyFixtures.ecdsa.fingerprint

    private static func header(_ mark: String = "", line: Int = 1, name: String = name) -> String {
        "# Host \(name) found: line \(line) \(mark)\n"
    }

    private static func data(_ type: String = "ED25519", _ fingerprint: String = first, name: String = name, comment: String = "") -> String {
        "\(name) \(type) \(fingerprint)\(comment.isEmpty ? "" : " " + comment)\n"
    }

    private static func read(_ output: String, for name: String = name) -> KnownHostKeys? {
        KnownHostKeys(reading: Array(output.utf8), for: name)
    }

    // Built one by one: as one expression, the compiler takes too long to check it.
    private static let wellFormed: [(String, KnownHostKeys)] = {
        var cases: [(String, KnownHostKeys)] = []
        cases.append((header() + data(), KnownHostKeys(plain: [first])))
        cases.append((header("CA") + data("ECDSA", ecdsa), KnownHostKeys()))
        cases.append((header("REVOKED") + data(), KnownHostKeys(revoked: [first])))
        cases.append((header() + data(comment: "a comment with spaces"), KnownHostKeys(plain: [first])))
        cases.append((header() + data(comment: "made by " + second + " and more"), KnownHostKeys(plain: [first])))
        cases.append((header() + data(comment: "tab\there"), KnownHostKeys(plain: [first])))
        var several = header(line: 1) + data() + header("CA", line: 2) + data("ECDSA", ecdsa)
        several += header("REVOKED", line: 3) + data("ED25519", second)
        several += header(line: 14) + data("ED25519", second, comment: "x SHA256:fake")
        cases.append((several, KnownHostKeys(plain: [first, second], revoked: [second])))
        cases.append(("# Host " + name + " found: line " + String(repeating: "9", count: 20) + " \n" + data(), KnownHostKeys(plain: [first])))
        cases.append(("", KnownHostKeys()))
        return cases
    }()

    @Test("Reads the keys ssh-keygen tells, by their mark", arguments: wellFormed)
    func readsKeys(output: String, keys: KnownHostKeys) {
        #expect(Self.read(output) == keys)
    }

    private static let malformed: [String] = {
        let pair = header() + data()
        var outputs: [String] = []
        outputs.append(data())
        outputs.append(header())
        outputs.append(pair + header())
        outputs.append(header() + pair)
        outputs.append(header(name: "other.org") + data(name: "other.org"))
        outputs.append(header(name: "other.org") + data())
        outputs.append(header(name: "[example.org]:22222") + data())
        outputs.append(header() + data(name: "other.org"))
        outputs.append(header(name: "[example.org]:22222") + data(name: "[example.org]:22222"))
        outputs.append(header() + data(name: "[example.org]:22222"))
        outputs.append(header() + data("ED25519", String(first.dropLast())))
        outputs.append(header() + data("ED25519", first + "A"))
        outputs.append(header() + data("ED25519", first + "x"))
        outputs.append(header() + data("ED25519", "SHA256:" + String(repeating: "!", count: 43)))
        outputs.append(header() + data("ED25519", "MD5:" + String(first.dropFirst(7))))
        outputs.append(header() + data("", first))
        outputs.append(header() + data("ED 25519", first))
        outputs.append(header("OTHER") + data())
        outputs.append(header("ca") + data())
        outputs.append("# Host " + name + " found: line 1\n" + data())
        outputs.append("# Host " + name + " found: line x \n" + data())
        outputs.append("# Host " + name + " found: line  \n" + data())
        outputs.append("# Host " + name + " found: line 1  \n" + data())
        outputs.append("# host " + name + " found: line 1 \n" + data())
        outputs.append("# Host " + name + " found: line " + String(repeating: "9", count: 21) + " \n" + data())
        outputs.append(pair + "hello\n")
        outputs.append("hello\n")
        outputs.append("\n")
        outputs.append(String(pair.dropLast()))
        outputs.append(String((header() + data(comment: "comment")).dropLast()))
        outputs.append(header() + name + " ED25519\n")
        outputs.append(header() + name + " ED25519 \n")
        outputs.append(header() + data().replacingOccurrences(of: "\n", with: "\r\n"))
        outputs.append(header().replacingOccurrences(of: "\n", with: "\r\n") + data())
        outputs.append(header() + data(comment: "with a \u{0} in it"))
        outputs.append("\u{0}" + pair)
        return outputs
    }()

    @Test("Decides nothing from output that does not have the shape ssh-keygen gives it", arguments: malformed)
    func readsNothingMalformed(output: String) {
        #expect(Self.read(output) == nil)
    }

    @Test("Takes up to 64 KiB of output and no more")
    func capsOutput() {
        let limit = 64 * 1024
        let pair = Self.header() + Self.data()
        var output = String(repeating: pair, count: limit / pair.utf8.count - 2)
        let room = limit - output.utf8.count - pair.utf8.count - 1
        output += Self.header() + Self.data(comment: String(repeating: "c", count: room))

        #expect(output.utf8.count == limit)
        #expect(Self.read(output) == KnownHostKeys(plain: [Self.first]))
        #expect(Self.read(output + Self.header() + Self.data()) == nil)
        #expect(Self.read(String(output.dropLast()) + "c\n") == nil)
    }

    private static func key(_ type: String = "ssh-ed25519", _ fingerprint: String = first) throws -> PresentedHostKey {
        try PresentedHostKey(type: Array(type.utf8), fingerprint: Array(fingerprint.utf8))
    }

    @Test("Takes a key for changed only when other keys are known for the server and none is it, of any type")
    func decides() throws {
        let presented = try Self.key()

        #expect(KnownHostKeys.isChanged(presented, known: KnownHostKeys(plain: [Self.second])))
        #expect(KnownHostKeys.isChanged(presented, known: KnownHostKeys(plain: [Self.ecdsa])))
        #expect(KnownHostKeys.isChanged(try Self.key("ecdsa-sha2-nistp256", Self.ecdsa), known: KnownHostKeys(plain: [Self.first])))
        #expect(KnownHostKeys.isChanged(presented, known: KnownHostKeys(plain: [Self.second, Self.ecdsa], revoked: [Self.second])))
    }

    @Test("Does not take a key for changed with a key it knows, a new server, a revoked key, a certificate or half the data")
    func decidesNotChanged() throws {
        let presented = try Self.key()

        #expect(!KnownHostKeys.isChanged(nil, known: KnownHostKeys(plain: [Self.second])))
        #expect(!KnownHostKeys.isChanged(presented, known: nil))
        #expect(!KnownHostKeys.isChanged(presented, known: KnownHostKeys()))
        #expect(!KnownHostKeys.isChanged(presented, known: KnownHostKeys(plain: [Self.first])))
        #expect(!KnownHostKeys.isChanged(presented, known: KnownHostKeys(plain: [Self.second, Self.first])))
        #expect(!KnownHostKeys.isChanged(presented, known: KnownHostKeys(revoked: [Self.second])))
        #expect(!KnownHostKeys.isChanged(presented, known: KnownHostKeys(plain: [Self.second], revoked: [Self.first])))
        #expect(!KnownHostKeys.isChanged(try Self.key("ssh-ed25519-cert-v01@openssh.com"), known: KnownHostKeys(plain: [Self.second])))
        #expect(!KnownHostKeys.isChanged(try Self.key("ecdsa-sha2-nistp256-cert-v01@openssh.com", Self.ecdsa), known: KnownHostKeys(plain: [Self.second])))
    }
}

@Suite("Known host keys with the real ssh-keygen", .timeLimit(.minutes(1)), .onOwnThreads)
struct KnownHostKeysLookupTests {
    private static let name = "[example.org]:2222"
    private static let first = HostKeyFixtures.first
    private static let second = HostKeyFixtures.second
    private static let environment = SSHEnvironment.base(agentSocket: nil)

    // A folder of the test, with a program that notes each launch and runs the real ssh-keygen.
    private final class Files {
        let folder: URL

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("known-hosts-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try program("counting", "echo x >> \(FakeSSH.quoted(path("launches")))\nexec /usr/bin/ssh-keygen \"$@\"")
        }

        func path(_ name: String) -> String {
            folder.appendingPathComponent(name).path
        }

        @discardableResult
        func write(_ name: String, _ lines: [String]) throws -> String {
            try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: folder.appendingPathComponent(name))
            return path(name)
        }

        @discardableResult
        func program(_ name: String, _ body: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data("#!/bin/sh\nhere=\(FakeSSH.quoted(folder.path))\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        var counting: URL {
            folder.appendingPathComponent("counting")
        }

        var launches: Int {
            (try? String(contentsOfFile: path("launches"), encoding: .utf8))?.split(separator: "\n").count ?? 0
        }

        func lines(of name: String) -> [String] {
            ((try? String(contentsOfFile: path(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static func lookUp(
        _ name: String = name,
        user: [String],
        global: [String] = [],
        home: String? = nil,
        program: URL = KnownHostKeys.programURL,
        environment: [String: String] = environment,
        seconds: TimeInterval = 10
    ) -> KnownHostKeys? {
        KnownHostKeys.lookUp(
            name,
            in: KnownHostsFiles(user: user, global: global),
            home: home,
            program: program,
            environment: environment,
            until: Date().addingTimeInterval(seconds)
        )
    }

    @Test("Tells the keys of a file, whether its names are plain or hashed")
    func readsFile() throws {
        let files = try Files()
        defer { files.remove() }
        let lines = [
            "\(Self.name) \(Self.first.line)",
            "@revoked \(Self.name) \(Self.second.line)",
            "@cert-authority \(Self.name) \(HostKeyFixtures.ecdsa.line)",
            "other.org \(Self.second.line)",
        ]
        let plain = try files.write("plain", lines)
        let hashed = try files.write("hashed", lines)
        _ = try Launched(KnownHostKeys.programURL, ["-q", "-H", "-f", hashed], environment: Self.environment).finish()
        let expected = KnownHostKeys(plain: [Self.first.fingerprint], revoked: [Self.second.fingerprint])

        #expect(files.lines(of: "hashed").first?.hasPrefix("|1|") == true)
        #expect(Self.lookUp(user: [plain]) == expected)
        #expect(Self.lookUp(user: [hashed]) == expected)
    }

    @Test("Looks the name up as ssh does: in lowercase, with wildcards and negations")
    func matchesNamesAsSSH() throws {
        let files = try Files()
        defer { files.remove() }
        let hashed = try files.write("hashed", ["\(Self.name) \(Self.first.line)"])
        _ = try Launched(KnownHostKeys.programURL, ["-q", "-H", "-f", hashed], environment: Self.environment).finish()
        let patterns = try files.write("patterns", ["*.example.org,!bad.example.org \(Self.second.line)"])

        #expect(Self.lookUp("[EXAMPLE.org]:2222", user: [hashed]) == KnownHostKeys(plain: [Self.first.fingerprint]))
        #expect(Self.lookUp("a.example.org", user: [patterns]) == KnownHostKeys(plain: [Self.second.fingerprint]))
        #expect(Self.lookUp("bad.example.org", user: [patterns]) == KnownHostKeys())
        #expect(Self.lookUp("[a.example.org]:2222", user: [patterns]) == KnownHostKeys())
    }

    @Test("Adds up the keys of the files of the person and of the system")
    func addsUpFiles() throws {
        let files = try Files()
        defer { files.remove() }
        let user = try files.write("user", ["\(Self.name) \(Self.first.line)"])
        let empty = try files.write("empty", [])
        let global = try files.write("global", ["\(Self.name) \(Self.second.line)", "@revoked \(Self.name) \(Self.first.line)"])

        let keys = Self.lookUp(user: [user, empty], global: [files.path("missing"), global])

        #expect(keys == KnownHostKeys(plain: [Self.first.fingerprint, Self.second.fingerprint], revoked: [Self.first.fingerprint]))
    }

    @Test("Finds no keys, without running anything, in a file that does not exist or in the null device")
    func readsNothingMissing() throws {
        let files = try Files()
        defer { files.remove() }
        let link = files.path("dangling")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: files.path("nowhere"))

        let keys = Self.lookUp(user: [files.path("missing"), link], global: ["/dev/null"], program: files.counting)

        #expect(keys == KnownHostKeys())
        #expect(files.launches == 0)
    }

    @Test("Finds no keys in an empty file, and the keys of the file a link points to")
    func readsEmptyAndLinked() throws {
        let files = try Files()
        defer { files.remove() }
        let empty = try files.write("empty", [])
        let target = try files.write("target", ["\(Self.name) \(Self.first.line)"])
        let link = files.path("link")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        #expect(Self.lookUp(user: [empty], program: files.counting) == KnownHostKeys())
        #expect(Self.lookUp(user: [link], program: files.counting) == KnownHostKeys(plain: [Self.first.fingerprint]))
        #expect(files.launches == 2)
    }

    @Test("Decides nothing, without running anything, for what is not a file, and does not wait on a named pipe")
    func readsNothingFromOtherThings() throws {
        let files = try Files()
        defer { files.remove() }
        let good = try files.write("good", ["\(Self.name) \(Self.first.line)"])
        let pipe = files.path("pipe")
        #expect(mkfifo(pipe, 0o600) == 0)
        let started = Date()

        #expect(Self.lookUp(user: [good, pipe], program: files.counting, seconds: 20) == nil)
        #expect(Self.lookUp(user: [good], global: [files.folder.path], program: files.counting) == nil)
        #expect(Self.lookUp(user: [good], global: ["/dev/zero"], program: files.counting) == nil)
        #expect(Self.lookUp(user: [good, good + "/inside"], program: files.counting) == nil)
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(files.launches == 0)
    }

    @Test("Takes ~/ in a file of the person for the home given, and decides nothing for any other path that is not whole")
    func expandsHome() throws {
        let files = try Files()
        defer { files.remove() }
        try files.write("known", ["\(Self.name) \(Self.first.line)"])

        #expect(Self.lookUp(user: ["~/known"], home: files.folder.path) == KnownHostKeys(plain: [Self.first.fingerprint]))
        #expect(Self.lookUp(user: ["~"], home: files.path("known")) == KnownHostKeys(plain: [Self.first.fingerprint]))
        #expect(Self.lookUp(user: ["~/known"], home: nil, program: files.counting) == nil)
        #expect(Self.lookUp(user: ["~/known"], home: "relative", program: files.counting) == nil)
        #expect(Self.lookUp(user: ["~other/known"], home: files.folder.path, program: files.counting) == nil)
        #expect(Self.lookUp(user: ["known"], home: files.folder.path, program: files.counting) == nil)
        #expect(Self.lookUp(user: [], global: ["~/known"], home: files.folder.path, program: files.counting) == nil)
        #expect(files.launches == 0)
    }

    @Test("Runs ssh-keygen with the name in lowercase and the file, the environment given and nothing to read")
    func runsSSHKeygen() throws {
        let files = try Files()
        defer { files.remove() }
        let file = try files.write("known", [])
        let program = try files.program("recording", """
            printf '%s\\n' "$@" > "$here/arguments"
            env > "$here/environment"
            cat > "$here/input"
            exit 1
            """)
        var environment = Self.environment
        environment["MARK"] = "given"

        #expect(Self.lookUp("[Example.ORG]:2222", user: [file], program: program, environment: environment) == KnownHostKeys())
        #expect(files.lines(of: "arguments") == ["-l", "-E", "sha256", "-F", "[example.org]:2222", "-f", file])
        #expect(files.lines(of: "environment").contains("MARK=given"))
        #expect(files.lines(of: "input").isEmpty)
    }

    @Test("Decides nothing when ssh-keygen does not end as it does when it found keys or none", arguments: [
        "exit 255",
        "exit 0",
        #"printf '# Host [example.org]:2222 found: line 1 \n[example.org]:2222 ED25519 \#(HostKeyFixtures.first.fingerprint)\n'; exit 1"#,
        #"printf '# Host [example.org]:2222 found: line 1 \n[example.org]:2222 ED25519 \#(HostKeyFixtures.first.fingerprint)\n'; exit 2"#,
        #"printf '# Host [example.org]:2222 found: line 1 \n[example.org]:2222 ED25519 \#(HostKeyFixtures.first.fingerprint)\n'; kill -9 $$"#,
    ])
    func readsNothingFromFailure(body: String) throws {
        let files = try Files()
        defer { files.remove() }
        let file = try files.write("known", [])
        let program = try files.program("ending", body)

        #expect(Self.lookUp(user: [file], program: program) == nil)
    }

    @Test("Takes the keys of ssh-keygen when it ends as it does when it found some, and decides nothing when it cannot run")
    func readsKeysOfProgram() throws {
        let files = try Files()
        defer { files.remove() }
        let file = try files.write("known", [])
        let program = try files.program("found", #"printf '# Host [example.org]:2222 found: line 1 \n[example.org]:2222 ED25519 \#(Self.first.fingerprint)\n'"#)

        #expect(Self.lookUp(user: [file], program: program) == KnownHostKeys(plain: [Self.first.fingerprint]))
        #expect(Self.lookUp(user: [file], program: URL(fileURLWithPath: files.path("missing-program"))) == nil)
    }

    @Test("Ends ssh-keygen and all it launched when the time is over, and decides nothing")
    func endsAtDeadline() throws {
        let files = try Files()
        defer { files.remove() }
        let file = try files.write("known", [])
        let program = try files.program("slow", """
            sleep 30 & echo $! > "$here/child"
            echo $$ > "$here/pid"
            wait
            """)
        let started = Date()

        let keys = Self.lookUp(user: [file], program: program, seconds: 1)

        #expect(keys == nil)
        #expect(Date().timeIntervalSince(started) < 15)
        for name in ["pid", "child"] {
            let pid = try #require(files.lines(of: name).first.flatMap { Int32($0) }, "the program never wrote its \(name)")
            #expect(FakeSSH.waitForEnd(of: pid))
        }
    }

    @Test("Ends an ssh-keygen that closed its output and goes on when the time is over, and decides nothing")
    func endsAfterOutputClosed() throws {
        let files = try Files()
        defer { files.remove() }
        let file = try files.write("known", [])
        let program = try files.program("lingering", """
            echo $$ > "$here/pid"
            exec 1>&-
            exec sleep 30
            """)
        let started = Date()

        let keys = Self.lookUp(user: [file], program: program, seconds: 1)

        #expect(keys == nil)
        #expect(Date().timeIntervalSince(started) < 15)
        let pid = try #require(files.lines(of: "pid").first.flatMap { Int32($0) })
        #expect(FakeSSH.waitForEnd(of: pid))
    }

    @Test("Stops reading past 64 KiB, ends ssh-keygen and decides nothing, without waiting for the time to be over")
    func endsPastCap() throws {
        let files = try Files()
        defer { files.remove() }
        let file = try files.write("known", [])
        let program = try files.program("talkative", """
            echo $$ > "$here/pid"
            head -c \(KnownHostKeys.maxOutputLength + 100) /dev/zero | tr '\\0' 'a'
            exec sleep 30
            """)
        let started = Date()

        let keys = Self.lookUp(user: [file], program: program, seconds: 25)

        #expect(keys == nil)
        #expect(Date().timeIntervalSince(started) < 15)
        let pid = try #require(files.lines(of: "pid").first.flatMap { Int32($0) })
        #expect(FakeSSH.waitForEnd(of: pid))
    }
}
