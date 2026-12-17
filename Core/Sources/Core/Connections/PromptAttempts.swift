// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Counts how many times each question has been asked during a connection.
///
/// It remembers a limited number of questions: a server can make `ssh` ask as many
/// different ones as it likes, and each can be as long as a message of the channel.
struct PromptAttempts {
    /// How many different questions are remembered. The oldest one is forgotten first.
    static let capacity = 16

    private var counts: [(question: [UInt8], count: Int)] = []

    /// Notes that the question has been asked and returns which attempt this is: 1 the first time.
    mutating func record(_ question: [UInt8]) -> Int {
        if let index = counts.firstIndex(where: { $0.question == question }) {
            counts[index].count += 1
            return counts[index].count
        }
        if counts.count == Self.capacity {
            counts.removeFirst()
        }
        counts.append((question, 1))
        return 1
    }
}
