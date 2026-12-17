// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Prompt attempts")
struct PromptAttemptsTests {
    private static func question(_ number: Int) -> [UInt8] {
        Array("question \(number)".utf8)
    }

    @Test("Numbers from 1 each time the same question comes")
    func numbersRepeatedQuestion() {
        var attempts = PromptAttempts()

        #expect(attempts.record([0x61]) == 1)
        #expect(attempts.record([0x61]) == 2)
        #expect(attempts.record([0x61]) == 3)
    }

    @Test("Numbers each question apart from the others")
    func numbersQuestionsApart() {
        var attempts = PromptAttempts()

        #expect(attempts.record([0x61]) == 1)
        #expect(attempts.record([0x62]) == 1)
        #expect(attempts.record([0x61, 0x62]) == 1)
        #expect(attempts.record([]) == 1)
        #expect(attempts.record([0x62]) == 2)
        #expect(attempts.record([0x61]) == 2)
    }

    @Test("Remembers 16 questions")
    func remembersUpToCapacity() {
        var attempts = PromptAttempts()
        for number in 1...16 {
            #expect(attempts.record(Self.question(number)) == 1)
        }

        #expect(attempts.record(Self.question(1)) == 2)
    }

    @Test("Forgets the oldest question when the seventeenth comes")
    func forgetsOldestQuestion() {
        var attempts = PromptAttempts()
        for number in 1...17 {
            #expect(attempts.record(Self.question(number)) == 1)
        }

        #expect(attempts.record(Self.question(2)) == 2)
        #expect(attempts.record(Self.question(1)) == 1)
    }

    @Test("Keeps the count of a question that is still remembered")
    func keepsCountWhileRemembered() {
        var attempts = PromptAttempts()
        #expect(attempts.record(Self.question(0)) == 1)
        #expect(attempts.record(Self.question(0)) == 2)
        for number in 1..<16 {
            #expect(attempts.record(Self.question(number)) == 1)
        }

        #expect(attempts.record(Self.question(0)) == 3)
    }
}
