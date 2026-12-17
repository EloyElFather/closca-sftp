// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Testing
@testable import Core

struct SSHConfigHostsTests {
    private static func parse(_ text: String) -> SSHConfigHosts.Parsed {
        SSHConfigHosts.parse(Array(text.utf8))
    }

    @Test("Reads the name of a Host line")
    func readsAName() {
        let parsed = Self.parse("Host raspi\n")

        #expect(parsed.hosts == ["raspi"])
        #expect(parsed.includes.isEmpty)
    }

    @Test("Reads several names, with blanks around them and the keyword in any case")
    func readsSeveralNames() {
        #expect(Self.parse("  host   raspi   casa  ").hosts == ["raspi", "casa"])
        #expect(Self.parse("\tHOST\traspi\tcasa\t").hosts == ["raspi", "casa"])
    }

    @Test("Takes an equals sign or quotes around a name, as ssh does")
    func takesEqualsAndQuotes() {
        for line in ["HOST=raspi", "Host = raspi", "Host= raspi", "Host =raspi", "Host \"raspi\"", "Host 'raspi'"] {
            #expect(Self.parse(line).hosts == ["raspi"], "\(line)")
        }
    }

    @Test("Leaves out patterns with a wildcard and negated ones")
    func leavesOutPatterns() {
        for line in ["Host *", "Host *.corp", "Host web?", "Host !bad"] {
            #expect(Self.parse(line).hosts.isEmpty, "\(line)")
        }
        #expect(Self.parse("Host good !bad *.x").hosts == ["good"])
    }

    @Test("Gives each name once, in the order of the file")
    func givesEachNameOnce() {
        #expect(Self.parse("Host a\nHost a\nHost b a\n").hosts == ["a", "b"])
    }

    @Test("Leaves out a name its own line negates, as ssh never applies that block to it")
    func leavesOutNegatedNames() {
        #expect(Self.parse("Host web1 !web1 web2\nHost !db db\n").hosts == ["web2"])
    }

    @Test("Gives only the Include lines above the first Host or Match line, or in a block for every host")
    func givesIncludesThatApplyToAll() {
        #expect(Self.parse("Include a\nHost x\nInclude b\nHost *\nInclude c\nMatch host x\nInclude d\nMatch all\nInclude e\n").includes
            == ["a", "c", "e"])
    }

    @Test("Tells names apart by case, as ssh does")
    func tellsCaseApart() {
        #expect(Self.parse("Host Raspi raspi\n").hosts == ["Raspi", "raspi"])
    }

    @Test("Leaves out comments and blank lines")
    func leavesOutComments() {
        #expect(Self.parse("# Host x\n  # Host w\n#Host v\nHost y # nota\n\n   \n").hosts == ["y"])
    }

    @Test("Reads only Host lines, not keywords that start like it or take it as a value")
    func readsOnlyHostLines() {
        #expect(Self.parse("Hostname raspi\nHostKeyAlias x\nUser Host\nHosts y\n").hosts.isEmpty)
    }

    @Test("Ignores a Match line and reads the Host line after it")
    func ignoresMatch() {
        #expect(Self.parse("Match host x exec \"touch /tmp/x\"\nHost z\n").hosts == ["z"])
    }

    @Test("Leaves out what ConnectionTarget refuses as a host, and keeps a good name beside it")
    func leavesOutUnsafeNames() {
        for line in ["Host -oProxyCommand=x", "Host a;b", "Host $(x)", "Host a@b", "Host [::1]"] {
            #expect(Self.parse(line).hosts.isEmpty, "\(line)")
        }
        #expect(Self.parse("Host a b\\c").hosts == ["a"])
    }

    @Test("Gives nothing from a line whose quotes are not closed, which ssh refuses")
    func refusesOpenQuotes() {
        #expect(Self.parse("Host a b'c\n").hosts.isEmpty)
        #expect(Self.parse("Host a \"b\n").hosts.isEmpty)
        #expect(Self.parse("Include a \"b\n").includes.isEmpty)
        #expect(Self.parse("Host a \"b\nHost c\n").hosts == ["c"])
    }

    @Test("Joins into one word what a backslash escapes, as ssh does")
    func joinsEscapes() {
        #expect(Self.parse("Host a\\ b c").hosts == ["c"])
        #expect(Self.parse("Host \"a\\\"b\" c").hosts == ["c"])
        #expect(Self.parse("Include /x/y\\ z").includes == ["/x/y z"])
        #expect(Self.parse("Include \"/x/\\'y\\\\\"").includes == ["/x/'y\\"])
        #expect(Self.parse("Include \"/x/y\\ z\"").includes == ["/x/y\\ z"])
    }

    @Test("Keeps names with a colon or a percent sign, which name IPv6 addresses")
    func keepsAddresses() {
        #expect(Self.parse("Host fe80::1%en0 ::1\n").hosts == ["fe80::1%en0", "::1"])
    }

    @Test("Refuses a name longer than a host may be")
    func refusesLongNames() {
        #expect(Self.parse("Host " + String(repeating: "a", count: 254)).hosts.isEmpty)
        #expect(Self.parse("Host " + String(repeating: "a", count: 253)).hosts == [String(repeating: "a", count: 253)])
    }

    @Test("Leaves out a name that is not ASCII, a line that is not UTF-8 and a path that is not UTF-8")
    func leavesOutOtherEncodings() {
        #expect(SSHConfigHosts.parse(Array("Host caf".utf8) + [0xC3, 0xA9]).hosts.isEmpty)
        #expect(SSHConfigHosts.parse(Array("Host ra".utf8) + [0xFF] + Array("spi\n".utf8)).hosts.isEmpty)
        #expect(SSHConfigHosts.parse(Array("Include caf".utf8) + [0xE9]).includes.isEmpty)
    }

    @Test("Reads the paths of Include lines as they are written")
    func readsIncludes() {
        let parsed = Self.parse("Include conf.d/*\ninclude ~/x \"/abs/y z\"\n")

        #expect(parsed.hosts.isEmpty)
        #expect(parsed.includes == ["conf.d/*", "~/x", "/abs/y z"])
    }

    @Test("Reads lines that end in CR LF as lines that end in LF, and leaves out a form feed at the end")
    func readsCRLF() {
        let parsed = Self.parse("Include d\r\nHost a\r\nHost b c\r\nHost e\u{0C}\n")

        #expect(parsed.hosts == ["a", "b", "c", "e"])
        #expect(parsed.includes == ["d"])
    }

    @Test("Keeps the first thousand names")
    func keepsAThousand() {
        let text = (0..<2000).map { "Host h\($0)\n" }.joined()

        #expect(Self.parse(text).hosts == (0..<1000).map { "h\($0)" })
    }

    @Test("Gives nothing back from a line of two mebibytes without an end")
    func readsALongLine() {
        let bytes = Array("Host ".utf8) + [UInt8](repeating: UInt8(ascii: "a"), count: 2 << 20)

        #expect(SSHConfigHosts.parse(bytes) == SSHConfigHosts.Parsed(hosts: [], includes: []))
    }
}

@Suite("ssh configuration hosts, loaded", .timeLimit(.minutes(1)), .onOwnThreads)
struct SSHConfigHostsLoadTests {
    private struct Layout {
        let root: URL
        var ssh: URL { root.appendingPathComponent("ssh") }
        var home: URL { root.appendingPathComponent("home") }
        var config: URL { ssh.appendingPathComponent("config") }
    }

    // A folder of its own for each test, under its real path, with an ssh folder and a home inside.
    private static func makeLayout() throws -> Layout {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        let real = try #require(realpath(made.path, nil))
        defer { free(real) }
        let layout = Layout(root: URL(fileURLWithPath: String(cString: real)))
        try FileManager.default.createDirectory(at: layout.ssh, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: layout.home, withIntermediateDirectories: false)
        return layout
    }

    private static func descriptors(at path: String) -> Int {
        var found = 0
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else {
                continue
            }
            let length = buffer.firstIndex(of: 0) ?? buffer.count
            if String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self) == path {
                found += 1
            }
        }
        return found
    }

    private static func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private static func load(_ layout: Layout, config: URL? = nil) -> [String] {
        SSHConfigHosts.load(config: (config ?? layout.config).path, sshFolder: layout.ssh.path, home: layout.home.path)
    }

    // Loads as the app does, and tells which files were read.
    private static func loadCounting(_ layout: Layout) -> (hosts: [String], reads: [String]) {
        var reads: [String] = []
        let hosts = SSHConfigHosts.load(config: layout.config.path, sshFolder: layout.ssh.path, home: layout.home.path) { path in
            reads.append(path)
            return try RegularFile.read(path, upTo: SSHConfigHosts.maxBytes)
        }
        return (hosts, reads)
    }

    // The Include line of a chain that leads to the file of a level; every other one is a pattern that finds only that file.
    private static func chainLine(to level: Int) -> String {
        String(format: level.isMultiple(of: 2) ? "Include [c]%02d\n" : "Include c%02d\n", level)
    }

    @Test("Reads what an Include brings in at its place in the file")
    func readsIncludedInPlace() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("Include extra\nHost a\nHost c\n", to: layout.config)
        try Self.write("Host b a\n", to: layout.ssh.appendingPathComponent("extra"))

        #expect(Self.load(layout) == ["b", "a", "c"])
    }

    @Test(
        "Follows an Include only above the first Host or Match line, or in a block for every host, and reads nothing else",
        arguments: [
            ("Host x\n", false),
            ("Host *\n", true),
            ("Host * other\n", true),
            ("Host * !bad\n", false),
            ("Host *\nHost x\n", false),
            ("Host x \"y\n", false),
            ("Match all\n", true),
            ("MATCH ALL\n", true),
            ("Match host x\n", false),
            ("Match all host x\n", false),
            ("Match host x\nHost *\n", true),
        ]
    )
    func followsIncludesThatApplyToAll(block: String, followed: Bool) throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write(block + "Include extra\n", to: layout.config)
        try Self.write("Host b\n", to: layout.ssh.appendingPathComponent("extra"))

        let loaded = Self.loadCounting(layout)

        #expect(loaded.hosts.contains("b") == followed)
        #expect(loaded.reads == [layout.config.path] + (followed ? [layout.ssh.appendingPathComponent("extra").path] : []))
    }

    @Test("Keeps the blocks of each file apart: an included file starts above its first Host line, and does not change where the including one is")
    func keepsBlocksPerFile() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("Include a\nInclude b\n", to: layout.config)
        try Self.write("Include c\nHost x\nInclude d\n", to: layout.ssh.appendingPathComponent("a"))
        try Self.write("Host y\n", to: layout.ssh.appendingPathComponent("b"))
        try Self.write("Host z\n", to: layout.ssh.appendingPathComponent("c"))
        try Self.write("Host w\n", to: layout.ssh.appendingPathComponent("d"))

        let loaded = Self.loadCounting(layout)

        #expect(loaded.hosts == ["z", "x", "y"])
        #expect(loaded.reads == ["config", "a", "c", "b"].map { $0 == "config" ? layout.config.path : layout.ssh.appendingPathComponent($0).path })
    }

    @Test("Takes a relative Include from the ssh folder, not from the folder of the configuration")
    func takesRelativeFromSSHFolder() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let elsewhere = layout.root.appendingPathComponent("elsewhere/config")
        try Self.write("Include extra\n", to: elsewhere)
        try Self.write("Host wrong\n", to: layout.root.appendingPathComponent("elsewhere/extra"))
        try Self.write("Host right\n", to: layout.ssh.appendingPathComponent("extra"))

        #expect(Self.load(layout, config: elsewhere) == ["right"])
    }

    @Test("Reads an Include from the home with ~/ and an absolute one as written, and not another account's home")
    func readsHomeAndAbsolute() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let absolute = layout.root.appendingPathComponent("abs/y")
        try Self.write("Include ~/otros/x\nInclude \(absolute.path)\nInclude ~otro/x\n", to: layout.config)
        try Self.write("Host fromhome\n", to: layout.home.appendingPathComponent("otros/x"))
        try Self.write("Host absolute\n", to: absolute)
        try Self.write("Host other\n", to: layout.ssh.appendingPathComponent("~otro/x"))
        try Self.write("Host joined\n", to: layout.root.appendingPathComponent("homeotro/x"))

        #expect(Self.load(layout) == ["fromhome", "absolute"])
    }

    @Test("Reads the files a wildcard finds in the last part of a path, in the order of their bytes, without hidden ones")
    func readsWildcards() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let folder = layout.ssh.appendingPathComponent("conf.d")
        try Self.write("Host hb\n", to: folder.appendingPathComponent("b.conf"))
        try Self.write("Host ha\n", to: folder.appendingPathComponent("a.conf"))
        try Self.write("Host hidden\n", to: folder.appendingPathComponent(".oculto.conf"))
        try Self.write("Host text\n", to: folder.appendingPathComponent("c.txt"))

        try Self.write("Include conf.d/*.conf\n", to: layout.config)
        #expect(Self.load(layout) == ["ha", "hb"])

        try Self.write("Include conf.d/.*.conf\n", to: layout.config)
        #expect(Self.load(layout) == ["hidden"])

        try Self.write("Include conf.d/[bc].conf\n", to: layout.config)
        #expect(Self.load(layout) == ["hb"])

        try Self.write("Include conf.d/?.conf\n", to: layout.config)
        #expect(Self.load(layout) == ["ha", "hb"])
    }

    @Test("Reads a file named in a folder it may only go through, and finds nothing with a pattern there")
    func readsThroughAFolderItCannotList() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let folder = layout.ssh.appendingPathComponent("locked")
        try Self.write("Host dentro\n", to: folder.appendingPathComponent("extra"))
        try #require(chmod(folder.path, 0o100) == 0)
        defer { chmod(folder.path, 0o755) }

        try Self.write("Include locked/extra\n", to: layout.config)
        #expect(Self.load(layout) == ["dentro"])

        try Self.write("Include locked/*\n", to: layout.config)
        #expect(Self.load(layout).isEmpty)
    }

    @Test("Skips a wildcard before the last part of a path without looking through anything")
    func skipsWildcardFolders() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("Include */x\nInclude /*/*/*\n", to: layout.config)
        try Self.write("Host sub\n", to: layout.ssh.appendingPathComponent("sub/x"))
        try Self.write("Host star\n", to: layout.ssh.appendingPathComponent("*/x"))

        let loaded = Self.loadCounting(layout)

        #expect(loaded.hosts.isEmpty)
        #expect(loaded.reads == [layout.config.path])
    }

    @Test("Does not follow an Include whose path has a NUL in it")
    func skipsNul() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Data(Array("Include conf.d".utf8) + [0] + Array("x/*.conf\nInclude extra".utf8) + [0] + Array("x\n".utf8))
            .write(to: layout.config)
        try Self.write("Host found\n", to: layout.ssh.appendingPathComponent("conf.d/a.conf"))
        try Self.write("Host extra\n", to: layout.ssh.appendingPathComponent("extra"))

        let loaded = Self.loadCounting(layout)

        #expect(loaded.hosts.isEmpty)
        #expect(loaded.reads == [layout.config.path])
    }

    @Test("Reads a file that includes itself once, also through a link")
    func readsItselfOnce() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("Include config\nInclude \(layout.config.path)\nInclude link\nHost a\n", to: layout.config)
        try FileManager.default.createSymbolicLink(atPath: layout.ssh.appendingPathComponent("link").path, withDestinationPath: "config")

        let loaded = Self.loadCounting(layout)

        #expect(loaded.hosts == ["a"])
        #expect(loaded.reads == [layout.config.path])
    }

    @Test("Follows a chain of Include lines sixteen levels below the configuration, as ssh, with patterns or without")
    func followsSixteenLevels() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write(Self.chainLine(to: 1) + "Host h0\n", to: layout.config)
        for level in 1..<20 {
            try Self.write(Self.chainLine(to: level + 1) + "Host h\(level)\n", to: layout.ssh.appendingPathComponent(String(format: "c%02d", level)))
        }

        #expect(Self.load(layout) == (0...16).reversed().map { "h\($0)" })
    }

    @Test("Reads at most sixty-four included files")
    func readsSixtyFourFiles() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("Include conf.d/*\n", to: layout.config)
        for number in (0..<100).shuffled() {
            let name = String(format: "%03d", number)
            try Self.write("Host h\(name)\n", to: layout.ssh.appendingPathComponent("conf.d/f\(name)"))
        }

        #expect(Self.load(layout) == (0..<64).map { String(format: "h%03d", $0) })
    }

    @Test("Counts a missing file and a pattern that finds nothing against the files it may read")
    func countsFailedTries() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("Host real\n", to: layout.ssh.appendingPathComponent("real"))
        try FileManager.default.createDirectory(at: layout.ssh.appendingPathComponent("empty"), withIntermediateDirectories: false)
        let tries = (0..<32).map { "Include missing\($0)\nInclude empty/*\($0)\n" }.joined()

        try Self.write(tries + "Include real\n", to: layout.config)
        #expect(Self.load(layout).isEmpty)

        try Self.write(tries.split(separator: "\n").dropLast().map { $0 + "\n" }.joined() + "Include real\n", to: layout.config)
        #expect(Self.load(layout) == ["real"])
    }

    @Test("Skips a file over the size limit, a missing one, a folder and a named pipe, and reads the rest")
    func skipsWhatItCannotRead() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let limit = SSHConfigHosts.maxBytes
        let exact = "Host exact\n#" + String(repeating: "x", count: limit - 13) + "\n"
        let big = "Host big\n#" + String(repeating: "x", count: limit - 10) + "\n"
        try #require(exact.utf8.count == limit)
        try #require(big.utf8.count == limit + 1)
        try Self.write(exact, to: layout.ssh.appendingPathComponent("exact"))
        try Self.write(big, to: layout.ssh.appendingPathComponent("big"))
        try FileManager.default.createDirectory(at: layout.ssh.appendingPathComponent("folder"), withIntermediateDirectories: false)
        let pipe = layout.ssh.appendingPathComponent("pipe").path
        try #require(mkfifo(pipe, 0o600) == 0)
        try Self.write("Include big\nInclude missing\nInclude folder\nInclude pipe\nInclude exact\nHost good\n", to: layout.config)

        let done = Latch<[String]>()
        Thread.detachNewThread {
            done.set(Self.load(layout))
        }
        let hosts = done.wait(until: Date(timeIntervalSinceNow: 10))
        if hosts == nil {
            // A reader stuck opening the pipe is let go by a writer, so the test fails without hanging.
            let writer = open(pipe, O_WRONLY | O_NONBLOCK)
            if writer >= 0 {
                close(writer)
            }
        }

        #expect(hosts == ["exact", "good"])
        _ = done.wait(until: Date(timeIntervalSinceNow: 10))
    }

    @Test("Gives nothing when the configuration or the ssh folder is not there")
    func givesNothingWhenMissing() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }

        #expect(Self.load(layout).isEmpty)
        #expect(SSHConfigHosts.load(
            config: layout.root.appendingPathComponent("none/config").path,
            sshFolder: layout.root.appendingPathComponent("none").path,
            home: layout.home.path
        ).isEmpty)
    }

    @Test("Reads a configuration that is a link to a regular file")
    func followsALinkedConfiguration() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("Host linked\n", to: layout.root.appendingPathComponent("dotfiles/config"))
        try FileManager.default.createSymbolicLink(atPath: layout.config.path, withDestinationPath: "../dotfiles/config")

        #expect(Self.load(layout) == ["linked"])
    }

    @Test("Runs nothing a Match line names")
    func runsNothing() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let touched = layout.root.appendingPathComponent("touched")
        try Self.write("Match exec \"/usr/bin/touch \(touched.path)\"\nMatch all exec \"/usr/bin/touch \(touched.path)\"\nHost z\n", to: layout.config)

        #expect(Self.load(layout) == ["z"])
        #expect(!FileManager.default.fileExists(atPath: touched.path))
    }

    @Test("Keeps the first thousand names of all the files together")
    func keepsAThousandInAll() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("Include extra\n" + (0..<600).map { "Host a\($0)\n" }.joined(), to: layout.config)
        try Self.write((0..<600).map { "Host b\($0)\n" }.joined(), to: layout.ssh.appendingPathComponent("extra"))

        #expect(Self.load(layout) == (0..<600).map { "b\($0)" } + (0..<400).map { "a\($0)" })
    }

    @Test("Leaves no folder open after looking a pattern up in it")
    func closesTheFolder() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try Self.write("", to: layout.ssh.appendingPathComponent("a.conf"))

        #expect(SSHConfigHosts.names(in: layout.ssh.path + "/", matching: "*.conf", keep: 64) == ["a.conf"])
        #expect(Self.descriptors(at: layout.ssh.path) == 0)
    }

    @Test("Keeps only the first names of a folder, by their bytes, when it has more")
    func keepsTheFirstNames() throws {
        let layout = try Self.makeLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        for number in (0..<10).shuffled() {
            try Self.write("", to: layout.ssh.appendingPathComponent("n\(number)"))
        }

        #expect(SSHConfigHosts.names(in: layout.ssh.path, matching: "n*", keep: 3) == ["n0", "n1", "n2"])
    }
}

@Suite(
    "ssh configuration hosts, against the real ssh",
    .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")),
    .timeLimit(.minutes(1)),
    .onOwnThreads
)
struct SSHConfigHostsRealSSHTests {
    // Asks the real ssh which host name it would use for a name, without connecting to anything.
    private static func hostname(of name: String, configuration: URL) throws -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-F", configuration.path, "-G", name]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        endIfStuck(process)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .first { $0.hasPrefix("hostname ") }
            .map { String($0.dropFirst("hostname ".count)) }
    }

    @Test("Lists the names to which the real ssh gives a host of their own, and no pattern")
    func agreesWithRealSSH() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-config-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: made) }
        let extra = made.appendingPathComponent("extra.conf")
        let blocked = made.appendingPathComponent("blocked.conf")
        let config = made.appendingPathComponent("config")
        try Data("Host eta\n  HostName eta.example\n".utf8).write(to: extra)
        try Data("Host theta\n  HostName theta.example\n".utf8).write(to: blocked)
        try Data("""
            Include \(extra.path)
            Host alpha
              HostName alpha.example
              Include \(blocked.path)
            Host kappa !kappa
              HostName kappa.example
            Host beta gamma
              HostName %h.multi.example
            Host *.wild
              HostName wild.example
            Host delta !epsilon
              HostName delta.example
            Host w?ld
              HostName q.example
            Host "quoted" 'single'
              HostName %h.quoted.example
            Host fe80::1%en0
              HostName v6.example
            Host ALPHA
              HostName upper.example
            Host !neg
              HostName neg.example

            """.utf8).write(to: config)
        let expected = [
            "eta": "eta.example",
            "alpha": "alpha.example",
            "beta": "beta.multi.example",
            "gamma": "gamma.multi.example",
            "delta": "delta.example",
            "quoted": "quoted.quoted.example",
            "single": "single.quoted.example",
            "fe80::1%en0": "v6.example",
            "ALPHA": "upper.example",
        ]

        let hosts = SSHConfigHosts.load(config: config.path, sshFolder: made.path, home: made.path)

        #expect(hosts == ["eta", "alpha", "beta", "gamma", "delta", "quoted", "single", "fe80::1%en0", "ALPHA"])
        for name in hosts {
            #expect(try Self.hostname(of: name, configuration: config) == expected[name], "\(name)")
        }
        for unapplied in ["theta", "kappa"] {
            #expect(try Self.hostname(of: unapplied, configuration: config) == unapplied)
        }
    }
}
