// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// The side of the askpass channel that asks: what the helper `ssh` runs does with its question or with the key of the server.
public enum AskpassClient {
    /// Sends a question of `ssh` to the application and returns its answer, or `nil` if the application cancels.
    ///
    /// - Parameters:
    ///   - prompt: The question, as `ssh` gave it.
    ///   - hint: The value of `SSH_ASKPASS_PROMPT`, empty if `ssh` did not set it.
    ///   - socketPath: Where the application listens.
    /// - Throws: `AskpassError` if the application cannot be reached or the question does not fit
    ///   in a message, and `AskpassError` or `DecodeError` if what comes back is not a response.
    public static func ask(prompt: [UInt8], hint: [UInt8], socketPath: String) throws -> [UInt8]? {
        switch try exchange(.prompt(hint: hint, prompt: prompt), socketPath: socketPath) {
        case .answer(let answer):
            return answer
        case .cancel:
            return nil
        case .launch:
            throw AskpassError.unexpectedResponse
        }
    }

    /// Asks the application what to become to make the jump, and returns it, or `nil` if the application gives nothing.
    ///
    /// - Parameter socketPath: Where the application listens.
    /// - Throws: `AskpassError` if the application cannot be reached or does not answer with what to become, and
    ///   `AskpassError` or `DecodeError` if what comes back is not a response.
    public static func jumpCommand(socketPath: String) throws -> JumpCommand? {
        switch try exchange(.jumpArguments, socketPath: socketPath) {
        case .launch(let command):
            return command
        case .cancel:
            return nil
        case .answer:
            throw AskpassError.unexpectedResponse
        }
    }

    /// Tells the application which key `ssh` says the server presented, and returns whether the application took it.
    ///
    /// - Parameters:
    ///   - host: The name `ssh` looks the key up by.
    ///   - type: The type of the key.
    ///   - fingerprint: The fingerprint of the key.
    ///   - socketPath: Where the application listens.
    /// - Throws: `AskpassError` if the application cannot be reached or the key does not fit in a message, and
    ///   `AskpassError` or `DecodeError` if what comes back is not a response.
    public static func tellHostKey(host: [UInt8], type: [UInt8], fingerprint: [UInt8], socketPath: String) throws -> Bool {
        // An empty answer says the key was taken; anything else, that it was not.
        try exchange(.hostKey(host: host, type: type, fingerprint: fingerprint), socketPath: socketPath) == .answer([])
    }

    // Sends one request over a connection of its own and returns the response.
    private static func exchange(_ request: AskpassRequest, socketPath: String) throws -> AskpassResponse {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw AskpassError.systemCallFailed(errno: errno)
        }
        defer { close(descriptor) }

        try AskpassChannel.withAddress(of: socketPath) { address, length in
            guard connect(descriptor, address, length) == 0 else {
                throw AskpassError.systemCallFailed(errno: errno)
            }
        }
        try AskpassChannel.send(request.encoded(), to: descriptor)
        return try AskpassResponse(decoding: AskpassChannel.receive(from: descriptor))
    }

    /// Tells whether `ssh` would take a helper that fails at a question with this hint for an empty answer.
    ///
    /// It does at every question that takes text, which are the ones with no hint: at a
    /// password question it sends an empty password to the server. With `confirm` it takes
    /// the failure for a no, and with `none` it expects no answer.
    public static func failureIsTakenAsAnswer(hint: [UInt8]) -> Bool {
        hint != SSHPrompt.confirmationHint && hint != SSHPrompt.noticeHint
    }

    /// Ends the process that runs this helper, and returns once it is gone.
    ///
    /// It is for the helper to call before it fails at a question nobody answers, so that
    /// `ssh` is not there to take the failure for an answer. The process is asked to end
    /// and, if it is still there after `killDelay` seconds, killed.
    ///
    /// - Parameters:
    ///   - parent: Returns the process that runs this one.
    ///   - kill: Sends a signal to a process.
    ///   - killDelay: The seconds the process is given to end after each signal.
    public static func endAsker(
        parent: () -> pid_t = getppid,
        kill: (pid_t, Int32) -> Int32 = Darwin.kill,
        killDelay: Double = 2
    ) {
        let asker = parent()
        // A process whose parent has ended is handed to the first process of the system:
        // whoever asked is gone already, and that one is never to be signalled.
        guard asker > 1 else {
            return
        }
        for signal in [SIGTERM, SIGKILL] {
            _ = kill(asker, signal)
            let deadline = ContinuousClock.now + .seconds(killDelay)
            while parent() == asker, ContinuousClock.now < deadline {
                usleep(1000)
            }
            // Asked again each time: the number of a process that has ended may come to name another one.
            guard parent() == asker else {
                return
            }
        }
    }
}
