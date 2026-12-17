// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import os

/// Hands the questions of `ssh`, which come on a thread of the connector, to the main thread, and the answers back.
///
/// The thread that asks waits until the person answers or the bridge is retired; once
/// retired, every question is cancelled. Notices are shown and answered at once.
///
/// No two questions of the program have the same number, whichever bridge asks them, so an
/// answer typed for a question of one connection can never be taken for one of the next.
final class PromptBridge: Sendable {
    private static let lastID = OSAllocatedUnfairLock(initialState: 0)

    private struct State {
        var pending: (id: Int, reply: Latch<PromptReply>)?
        var isRetired = false
        // The ssh whose answer just before was an empty passphrase, if it was: that ssh then sets that key aside.
        var emptyPassphraseFrom: PromptRequest.Origin?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onQuestion: @MainActor @Sendable (PromptQuestion) -> Void
    private let onNotice: @MainActor @Sendable (ClippedLines) -> Void

    /// Creates a bridge that shows questions and notices through these functions, on the main thread.
    init(
        onQuestion: @escaping @MainActor @Sendable (PromptQuestion) -> Void,
        onNotice: @escaping @MainActor @Sendable (ClippedLines) -> Void
    ) {
        self.onQuestion = onQuestion
        self.onNotice = onNotice
    }

    /// Shows the question and waits for the answer; it blocks, so it is never called from the main thread.
    func ask(_ request: PromptRequest) -> PromptReply {
        if case .notice(let text) = request.prompt {
            let notice = ClippedLines(displaying: text)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.showNotice(notice) }
            }
            // ssh waits for no answer to a notice.
            return .accept
        }
        let asked: (PromptQuestion, Latch<PromptReply>)? = state.withLock { state in
            // One question at a time: the askpass server never asks two at once.
            guard !state.isRetired, state.pending == nil else {
                return nil
            }
            let id = Self.lastID.withLock { last in
                last += 1
                return last
            }
            let afterEmptyPassphrase = state.emptyPassphraseFrom == request.origin
            guard let question = PromptQuestion(id: id, request: request, afterEmptyPassphrase: afterEmptyPassphrase) else {
                return nil
            }
            let reply = Latch<PromptReply>()
            state.pending = (id, reply)
            return (question, reply)
        }
        guard let (question, reply) = asked else {
            return .cancel
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.show(question) }
        }
        let answer = reply.wait(until: nil) ?? .cancel
        state.withLock { state in
            // An empty passphrase sets the key aside, whether or not the person ticked to keep it.
            if case .passphrase = request.prompt, answer == .text([]) || answer == .remember([]) {
                state.emptyPassphraseFrom = request.origin
            } else {
                state.emptyPassphraseFrom = nil
            }
        }
        return answer
    }

    /// Hands the answer to the thread that asked, if the question is still the one waiting.
    func answer(_ reply: PromptReply, to id: Int) {
        let waiting: Latch<PromptReply>? = state.withLock { state in
            guard let pending = state.pending, pending.id == id else {
                return nil
            }
            state.pending = nil
            return pending.reply
        }
        waiting?.set(reply)
    }

    /// Cancels the question waiting, if any, and every question after it.
    func retire() {
        let waiting: Latch<PromptReply>? = state.withLock { state in
            state.isRetired = true
            defer { state.pending = nil }
            return state.pending?.reply
        }
        waiting?.set(.cancel)
    }

    /// Tells whether a question is waiting for an answer.
    var isAsking: Bool {
        state.withLock { $0.pending != nil }
    }

    // A question answered or retired before the main thread got to it is not shown.
    @MainActor
    private func show(_ question: PromptQuestion) {
        guard state.withLock({ $0.pending?.id == question.id }) else {
            return
        }
        onQuestion(question)
    }

    // A notice that comes once the bridge is retired is not shown.
    @MainActor
    private func showNotice(_ notice: ClippedLines) {
        guard !state.withLock({ $0.isRetired }) else {
            return
        }
        onNotice(notice)
    }
}
