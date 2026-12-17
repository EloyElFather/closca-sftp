// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core
@testable import sftp_probe

@Suite("Asking at the terminal", .timeLimit(.minutes(1)), .onOwnThreads)
struct TerminalPrompterTests {
    // A terminal with the test in the place of the person: it types and reads what is shown.
    private final class Desk {
        let path: String
        private let near: Int32
        private let far: Int32
        private(set) var shown: [UInt8] = []

        init() throws {
            var nearEnd: Int32 = -1
            var farEnd: Int32 = -1
            var name = [CChar](repeating: 0, count: Int(PATH_MAX))
            try #require(openpty(&nearEnd, &farEnd, &name, nil, nil) == 0)
            near = nearEnd
            far = farEnd
            path = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }

        deinit {
            close(near)
            close(far)
        }

        func type(_ text: String) {
            type(Array(text.utf8))
        }

        func type(_ bytes: [UInt8]) {
            try? PipeIO.writeAll(bytes, to: near)
        }

        var showsTyping: Bool {
            var settings = termios()
            return tcgetattr(near, &settings) == 0 && settings.c_lflag & tcflag_t(ECHO) != 0
        }

        var text: String {
            String(decoding: shown, as: UTF8.self)
        }

        // Reads what the terminal shows until the text is there, and tells whether it came.
        func waitFor(_ text: String, seconds: TimeInterval = 10) -> Bool {
            let wanted = Array(text.utf8)
            let deadline = Date().addingTimeInterval(seconds)
            while shown.firstRange(of: wanted) == nil {
                guard readMore(until: deadline) else {
                    return false
                }
            }
            return true
        }

        // Reads whatever else the terminal shows in a short while.
        func settle(seconds: TimeInterval = 0.2) {
            let deadline = Date().addingTimeInterval(seconds)
            while readMore(until: deadline) {}
        }

        private func readMore(until deadline: Date) -> Bool {
            var waiting = pollfd(fd: near, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
            guard poll(&waiting, 1, milliseconds) == 1, let chunk = try? PipeIO.readChunk(from: near, upTo: 4096),
                  !chunk.isEmpty
            else {
                return false
            }
            shown += chunk
            return true
        }
    }

    // Asks on a thread of its own, as the program does while the person types.
    private func ask(
        _ prompter: TerminalPrompter,
        _ question: String,
        hidden: Bool
    ) -> Latch<[UInt8]?> {
        let answer = Latch<[UInt8]?>()
        Thread.detachNewThread {
            answer.set(prompter.ask(question, hidden: hidden))
        }
        return answer
    }

    private func result(of answer: Latch<[UInt8]?>) throws -> [UInt8]? {
        try #require(answer.wait(until: Date().addingTimeInterval(10)), "the question never returned")
    }

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    @Test("Has no terminal to ask at when it cannot be opened")
    func hasNoTerminalWithoutOne() {
        #expect(TerminalPrompter(path: "/nonexistent-\(UUID().uuidString)") == nil)
    }

    @Test("Shows each line on the terminal")
    func showsLines() throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))

        prompter.show(["one", "two"])
        prompter.show([])

        #expect(desk.waitFor("two\r\n"))
        #expect(desk.text == "one\r\ntwo\r\n")
    }

    @Test("Returns what is typed up to the end of the line, and lets it be seen")
    func returnsTypedLine() throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))
        let answer = ask(prompter, "Trust? ", hidden: false)

        #expect(desk.waitFor("Trust? "))
        let showsTyping = desk.showsTyping
        desk.type("yes\nmore")

        #expect(try result(of: answer) == Self.bytes("yes"))
        #expect(showsTyping)
        #expect(desk.waitFor("yes\r\n"))
    }

    @Test("Hides what is typed at a hidden question, and shows typing again once it is answered")
    func hidesTypedSecret() throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))
        let answer = ask(prompter, "Password: ", hidden: true)

        #expect(desk.waitFor("Password: "))
        let showsTypingMeanwhile = desk.showsTyping
        desk.type("s3cret\n")

        #expect(try result(of: answer) == Self.bytes("s3cret"))
        #expect(!showsTypingMeanwhile)
        #expect(desk.showsTyping)
        desk.settle()
        #expect(desk.text == "Password: \r\n")
    }

    @Test("Throws away what was typed before the question was asked", arguments: [true, false])
    func discardsEarlyTyping(hidden: Bool) throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))
        desk.type("early\n")
        #expect(desk.waitFor("early\r\n"))
        let answer = ask(prompter, "Trust? ", hidden: hidden)

        #expect(desk.waitFor("Trust? "))
        desk.type("real\n")

        #expect(try result(of: answer) == Self.bytes("real"))
    }

    @Test("Answers nothing when the input ends", arguments: [true, false])
    func answersNothingAtEndOfInput(hidden: Bool) throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))
        let answer = ask(prompter, "> ", hidden: hidden)

        #expect(desk.waitFor("> "))
        desk.type([0x04])

        #expect(try result(of: answer) == nil)
        #expect(desk.showsTyping)
    }

    @Test("Takes text that was typed without ending the line as no answer")
    func takesUnfinishedLineAsNoAnswer() throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))
        let answer = ask(prompter, "> ", hidden: true)

        #expect(desk.waitFor("> "))
        desk.type(Self.bytes("s3c") + [0x04])

        #expect(try result(of: answer) == nil)
        #expect(desk.showsTyping)
    }

    @Test("Does not ask a hidden question where typing cannot be hidden")
    func refusesHiddenQuestionWithoutTerminal() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("not-a-terminal-\(UUID().uuidString)")
        try Data("typed\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let prompter = try #require(TerminalPrompter(path: file.path))

        #expect(prompter.ask("Password: ", hidden: true) == nil)
        #expect(try Data(contentsOf: file) == Data("typed\n".utf8))
    }

    @Test("Shows typing again when it is closed with a hidden question open")
    func showsTypingWhenClosed() throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))
        let answer = ask(prompter, "Password: ", hidden: true)
        #expect(desk.waitFor("Password: "))
        try #require(!desk.showsTyping)

        prompter.close()

        #expect(desk.showsTyping)
        #expect(desk.waitFor("Password: \r\n"))
        desk.type("\n")
        _ = try result(of: answer)
        desk.settle()
        #expect(desk.text == "Password: \r\n\r\n")
    }

    @Test("Throws away what was typed at a hidden question that is closed before the line ends")
    func discardsHalfTypedSecretWhenClosed() throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))
        let answer = ask(prompter, "Password: ", hidden: true)
        #expect(desk.waitFor("Password: "))
        try #require(!desk.showsTyping)
        desk.type("s3c")

        prompter.close()

        desk.type("\n")
        #expect(try result(of: answer) == [])
        desk.settle()
        #expect(desk.text == "Password: \r\n\r\n")
    }

    @Test("Asks nothing more once it is closed")
    func asksNothingOnceClosed() throws {
        let desk = try Desk()
        let prompter = try #require(TerminalPrompter(path: desk.path))

        prompter.close()
        desk.type("typed\n")

        #expect(try result(of: ask(prompter, "Password: ", hidden: true)) == nil)
        #expect(try result(of: ask(prompter, "Trust? ", hidden: false)) == nil)
        #expect(desk.showsTyping)
        desk.settle()
        #expect(desk.text == "typed\r\n")
    }
}
