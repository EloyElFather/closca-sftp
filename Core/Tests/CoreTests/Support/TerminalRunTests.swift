// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Terminal for tests", .timeLimit(.minutes(1)), .onOwnThreads)
struct TerminalRunTests {
    private static let shell = URL(fileURLWithPath: "/bin/sh")

    private func run(_ script: String, terminal: Bool = true) throws -> TerminalRun {
        try TerminalRun(Self.shell, ["-c", script], terminal: terminal)
    }

    private func text(_ transcript: [UInt8]) -> String {
        String(decoding: transcript, as: UTF8.self)
    }

    @Test("Runs a program inside a terminal of its own")
    func runsInsideTerminal() throws {
        let script = #"stty -echo </dev/tty; printf "ask> " >/dev/tty; IFS= read -r x </dev/tty; echo "got:$x"; exit 7"#
        let run = try run(script)

        #expect(run.waitFor("ask> "))
        run.type("s3cret\n")
        let (exit, transcript) = run.finish()

        let written = text(transcript)
        #expect(exit == .exited(7))
        #expect(written.contains("got:s3cret"))
        #expect(written.components(separatedBy: "s3cret").count == 2)
    }

    @Test("Gives the terminal to a program that is not a shell, as the terminal of its session")
    func givesTerminalToAnyProgram() throws {
        let run = try TerminalRun(URL(fileURLWithPath: "/bin/dd"), ["if=/dev/tty", "of=/dev/tty", "bs=1", "count=3"])

        run.type("ab\n")
        let (exit, transcript) = run.finish()

        #expect(exit == .exited(0))
        #expect(text(transcript).hasPrefix("ab\r\nab\r\n"))
    }

    @Test("Runs a program with no terminal at all")
    func runsWithoutTerminal() throws {
        let script = "if (: </dev/tty) 2>/dev/null; then echo terminal; else echo none; fi; echo problem >&2; cat; exit 3"
        let run = try run(script, terminal: false)

        let (exit, transcript) = run.finish()

        #expect(exit == .exited(3))
        #expect(text(transcript) == "none\nproblem\n")
        #expect(run.showsTyping == nil)
    }

    @Test("Tells whether the terminal shows what is typed at it")
    func tellsWhetherTypingShows() throws {
        let run = try run(#"stty -echo; printf "hidden> "; read x; stty echo; printf "shown> "; read y"#)

        #expect(run.waitFor("hidden> "))
        let whileHidden = run.showsTyping
        run.type("\n")
        #expect(run.waitFor("shown> "))
        let whileShown = run.showsTyping
        run.type("\n")
        let (exit, _) = run.finish()

        #expect(whileHidden == false)
        #expect(whileShown == true)
        #expect(exit == .exited(0))
    }

    @Test("Interrupts the program when Ctrl-C is typed, as a terminal does")
    func interruptsOnControlC() throws {
        let run = try run(#"printf "ready> "; exec sleep 30"#)

        #expect(run.waitFor("ready> "))
        run.type([0x03])
        let (exit, _) = run.finish()

        #expect(exit == .signaled(SIGINT))
    }

    @Test("Sends a signal to the program")
    func sendsSignal() throws {
        let run = try run(#"printf "ready> "; exec sleep 30"#)

        #expect(run.waitFor("ready> "))
        run.signal(SIGTERM)
        let (exit, _) = run.finish()

        #expect(exit == .signaled(SIGTERM))
    }

    @Test("Kills a program that does not end in time, and tells that it did not")
    func killsStuckProgram() throws {
        let run = try run(#"trap '' TERM INT HUP; printf "ready> "; exec sleep 30"#)

        #expect(run.waitFor("ready> "))
        let (exit, transcript) = run.finish(seconds: 0.2)

        #expect(exit == nil)
        #expect(text(transcript) == "ready> ")
    }

    @Test("Tells that a text never appeared once the program has ended")
    func tellsMissingText() throws {
        let run = try run("echo one")

        #expect(!run.waitFor("two", seconds: 30))
        _ = run.finish()
    }
}
