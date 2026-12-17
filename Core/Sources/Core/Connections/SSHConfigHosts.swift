// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// Reads the names a person gives to servers in the configuration of `ssh`, without running anything.
///
/// Asking `ssh` would run the commands of `Match exec` lines, so the files are read here instead, and
/// only their `Host` and `Include` lines, split into words the way `ssh` splits them. A name is kept
/// only if it names one server: no wildcard, not negated, and taken by `ConnectionTarget` as a host.
/// Another program may have written these files, so whatever they hold is counted against a limit.
public enum SSHConfigHosts {
    /// What one configuration file says.
    public struct Parsed: Equatable, Sendable {
        /// The names given to servers, in the order of the file and without repeats.
        public var hosts: [String]
        /// The paths of the `Include` lines that apply to every host, as written.
        public var includes: [String]
    }

    /// The most levels of `Include` followed below the configuration, as in `ssh`.
    public static let maxDepth = 16
    /// The most files tried through `Include` lines, counting each path that leads to none.
    public static let maxFiles = 64
    /// The most bytes read from a file.
    public static let maxBytes = 1 << 20
    /// The most names given back.
    public static let maxHosts = 1000

    /// Reads the names a configuration gives to servers, and what it includes; it runs nothing.
    public static func parse(_ bytes: [UInt8]) -> Parsed {
        var parsed = Parsed(hosts: [], includes: [])
        var seen: Set<String> = []
        scan(bytes) { item in
            switch item {
            case .host(let name):
                guard parsed.hosts.count < maxHosts else {
                    return
                }
                if seen.insert(name).inserted {
                    parsed.hosts.append(name)
                }
            case .include(let path):
                parsed.includes.append(path)
            }
        }
        return parsed
    }

    /// Reads a configuration and all it includes, and returns the names in order.
    public static func load(config: String, sshFolder: String, home: String) -> [String] {
        load(config: config, sshFolder: sshFolder, home: home) { try RegularFile.read($0, upTo: maxBytes) }
    }

    /// Reads a configuration and all it includes with a given way of reading a file, and returns the names in order.
    static func load(config: String, sshFolder: String, home: String, reading: @escaping (String) throws -> [UInt8]) -> [String] {
        let loader = Loader(sshFolder: sshFolder, home: home, reading: reading)
        loader.readFile(config, depth: 0)
        return loader.hosts
    }

    /// Returns the names in a folder that match a pattern of the shell, sorted by their bytes, keeping only the first `keep`.
    static func names(in folder: String, matching pattern: String, keep: Int) -> [String] {
        guard let directory = opendir(folder) else {
            return []
        }
        defer { closedir(directory) }
        // As in a shell, a wildcard finds a name that starts with a dot only if the pattern starts with one.
        let findsDotted = pattern.utf8.first == UInt8(ascii: ".")
        var chosen: [String] = []
        while let entry = readdir(directory) {
            let length = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(length)) }
            guard findsDotted || bytes.first != UInt8(ascii: ".") else {
                continue
            }
            // A name that is not UTF-8 cannot be put in a path of text.
            let name = String(decoding: bytes, as: UTF8.self)
            guard name.utf8.elementsEqual(bytes), fnmatch(pattern, name, 0) == 0 else {
                continue
            }
            if chosen.count == keep, let last = chosen.last, !name.utf8.lexicographicallyPrecedes(last.utf8) {
                continue
            }
            let place = chosen.firstIndex { name.utf8.lexicographicallyPrecedes($0.utf8) } ?? chosen.endIndex
            chosen.insert(name, at: place)
            if chosen.count > keep {
                chosen.removeLast()
            }
        }
        return chosen
    }

    private enum Item {
        case host(String)
        case include(String)
    }

    /// Visits the names and the included paths of a configuration in order.
    ///
    /// As in `ssh`, an `Include` inside a `Host` or `Match` block applies only when that block does, so one is
    /// followed only above the first such line, or in a block for every host (`Host *` with nothing negated, or
    /// `Match all`). A name its own line negates is left out: `ssh` never applies that block to it.
    private static func scan(_ bytes: [UInt8], _ visit: (Item) -> Void) {
        var inBlockForAll = true
        var rest = bytes[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(of: UInt8(ascii: "\n")) ?? rest.endIndex
            var line = rest[..<end]
            rest = rest[(end < rest.endIndex ? end + 1 : end)...]
            // As in `ssh`, blanks and form feeds at the end of a line are not part of it.
            while let last = line.last, isBlank(last) || last == 0x0C {
                line.removeLast()
            }
            let (keyword, wordsStart) = keyword(of: line)
            if isKeyword(keyword, "match") {
                inBlockForAll = words(of: line[wordsStart...]).map { $0.count == 1 && isKeyword($0[0][...], "all") } ?? false
            } else if isKeyword(keyword, "host") {
                guard let words = words(of: line[wordsStart...]) else {
                    inBlockForAll = false
                    continue
                }
                let negated = Set(words.filter { $0.first == UInt8(ascii: "!") }.map { Array($0.dropFirst()) })
                inBlockForAll = negated.isEmpty && words.contains([UInt8(ascii: "*")])
                for word in words where !negated.contains(word) {
                    let text = String(decoding: word, as: UTF8.self)
                    if isName(word, text) {
                        visit(.host(text))
                    }
                }
            } else if inBlockForAll, isKeyword(keyword, "include"), let words = words(of: line[wordsStart...]) {
                for word in words {
                    let text = String(decoding: word, as: UTF8.self)
                    // A path that is not UTF-8 would be another path once put in text, so it is left out.
                    if text.utf8.elementsEqual(word) {
                        visit(.include(text))
                    }
                }
            }
        }
    }

    // A wildcard or a leading `!` makes a pattern that names no single server. `ConnectionTarget` refuses all
    // three characters as well, so this is a second barrier, kept in case its rules ever let them through.
    private static func isName(_ word: [UInt8], _ text: String) -> Bool {
        guard !word.contains(UInt8(ascii: "*")), !word.contains(UInt8(ascii: "?")), word.first != UInt8(ascii: "!") else {
            return false
        }
        return (try? ConnectionTarget(user: nil, host: text, port: nil)) != nil
    }

    /// Returns the keyword of a line, empty for a line with none, and where its words start.
    ///
    /// As in `ssh`: the keyword ends at a blank or at `=`, and one `=` with blanks around it may stand
    /// between the keyword and the words.
    private static func keyword(of line: ArraySlice<UInt8>) -> (keyword: ArraySlice<UInt8>, wordsStart: Int) {
        var index = line.startIndex
        while index < line.endIndex, isBlank(line[index]) {
            index += 1
        }
        let start = index
        while index < line.endIndex, !isBlank(line[index]), line[index] != UInt8(ascii: "=") {
            index += 1
        }
        let keyword = line[start..<index]
        while index < line.endIndex, isBlank(line[index]) {
            index += 1
        }
        if index < line.endIndex, line[index] == UInt8(ascii: "=") {
            index += 1
        }
        return (keyword, index)
    }

    // Without telling apart upper and lower case in ASCII, as `ssh` reads its keywords.
    private static func isKeyword(_ bytes: ArraySlice<UInt8>, _ keyword: String) -> Bool {
        bytes.count == keyword.utf8.count && zip(bytes, keyword.utf8).allSatisfy { byte, letter in
            byte == letter || byte == letter - 32
        }
    }

    /// Splits what follows a keyword into words as `ssh` does, or returns nil if a quote is left open, which `ssh` refuses.
    ///
    /// Words are parted by spaces and tabs; double and single quotes keep blanks inside a word; a backslash
    /// makes a quote, a backslash or (outside quotes) a space part of the word; and a `#` that starts a word
    /// ends the line.
    private static func words(of text: ArraySlice<UInt8>) -> [[UInt8]]? {
        var words: [[UInt8]] = []
        var index = text.startIndex
        while index < text.endIndex {
            let first = text[index]
            if first == UInt8(ascii: " ") || first == UInt8(ascii: "\t") {
                index += 1
                continue
            }
            if first == UInt8(ascii: "#") {
                break
            }
            var word: [UInt8] = []
            var quote: UInt8?
            while index < text.endIndex {
                let byte = text[index]
                if byte == UInt8(ascii: "\\"), index + 1 < text.endIndex, isEscapable(text[index + 1], quoted: quote != nil) {
                    word.append(text[index + 1])
                    index += 2
                } else if quote == nil, byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") {
                    break
                } else if quote == nil, byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                    quote = byte
                    index += 1
                } else if byte == quote {
                    quote = nil
                    index += 1
                } else {
                    word.append(byte)
                    index += 1
                }
            }
            guard quote == nil else {
                return nil
            }
            words.append(word)
        }
        return words
    }

    private static func isEscapable(_ byte: UInt8, quoted: Bool) -> Bool {
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "\\"):
            true
        case UInt8(ascii: " "):
            !quoted
        default:
            false
        }
    }

    private static func isBlank(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r") || byte == UInt8(ascii: "\n")
    }

    // The characters that make the shell look a part of a path up in a folder.
    private static func hasWildcard(_ text: String) -> Bool {
        text.utf8.contains { $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "[") }
    }

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    /// Follows the files of one configuration, keeping count of what it has read and found.
    private final class Loader {
        let sshFolder: String
        let home: String
        let reading: (String) throws -> [UInt8]
        var hosts: [String] = []
        var seen: Set<String> = []
        var filesLeft = maxFiles
        var alreadyRead: Set<FileIdentity> = []

        init(sshFolder: String, home: String, reading: @escaping (String) throws -> [UInt8]) {
            self.sshFolder = sshFolder
            self.home = home
            self.reading = reading
        }

        /// Reads a file at `depth` if it was not read already, and follows what it includes.
        func readFile(_ path: String, depth: Int) {
            var info = stat()
            guard stat(path, &info) == 0,
                  alreadyRead.insert(FileIdentity(device: info.st_dev, inode: info.st_ino)).inserted,
                  let bytes = try? reading(path)
            else {
                return
            }
            scan(bytes) { item in
                switch item {
                case .host(let name):
                    guard hosts.count < maxHosts else {
                        return
                    }
                    if seen.insert(name).inserted {
                        hosts.append(name)
                    }
                case .include(let written):
                    include(written, from: depth)
                }
            }
        }

        /// Follows one path of an `Include` line of a file at `depth`.
        private func include(_ written: String, from depth: Int) {
            guard depth < maxDepth, let path = resolved(written) else {
                return
            }
            // A path from `resolved` always has a slash; it is split on its bytes, where a slash is always one.
            let bytes = Array(path.utf8)
            guard let slash = bytes.lastIndex(of: UInt8(ascii: "/")) else {
                return
            }
            let folder = String(decoding: bytes[..<slash], as: UTF8.self)
            let last = String(decoding: bytes[(slash + 1)...], as: UTF8.self)
            // Looking a pattern up in each folder on the way could go through the whole disk.
            guard !hasWildcard(folder) else {
                return
            }
            guard hasWildcard(last) else {
                take(path, depth: depth + 1)
                return
            }
            // Listing costs a try of its own only when it finds nothing; otherwise each file it finds is one.
            guard filesLeft > 0 else {
                return
            }
            let found = names(in: folder + "/", matching: last, keep: filesLeft)
            if found.isEmpty {
                filesLeft -= 1
            }
            for name in found {
                take(folder + "/" + name, depth: depth + 1)
            }
        }

        /// Reads one more included file, if a try is left.
        private func take(_ path: String, depth: Int) {
            guard filesLeft > 0 else {
                return
            }
            filesLeft -= 1
            readFile(path, depth: depth)
        }

        /// Turns an included path into one from the root, or nil for one that is not followed.
        ///
        /// As in `ssh`: from the root as written, from the home with `~/`, and otherwise from the ssh folder.
        private func resolved(_ written: String) -> String? {
            // The system would stop the path at the NUL and follow a shorter one.
            guard !written.utf8.contains(0) else {
                return nil
            }
            if written.utf8.first == UInt8(ascii: "/") {
                return written
            }
            if written.utf8.first == UInt8(ascii: "~") {
                // `~name/` is the home of another account.
                guard written.utf8.dropFirst().first == UInt8(ascii: "/") else {
                    return nil
                }
                return home + String(decoding: written.utf8.dropFirst(), as: UTF8.self)
            }
            return sshFolder + "/" + written
        }
    }
}
