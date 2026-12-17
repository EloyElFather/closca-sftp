// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security
import Testing
@testable import Core

/// Runs a helper with a confirmation, which it fails without ending anybody, and checks it at the other end of the
/// socket while it waits for the answer, or once it is gone.
func peerVerdict(of helper: URL, against requirement: HelperRequirement, once gone: Bool = false) throws -> PeerSignature.Verdict {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peer-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let socketPath = folder.appendingPathComponent("s").path
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(listener >= 0)
    defer { close(listener) }
    try AskpassChannel.withAddress(of: socketPath) { address, length in
        try #require(bind(listener, address, length) == 0)
    }
    try #require(listen(listener, 1) == 0)
    // A shell of its own in between: the helper ends whoever ran it when nobody answers.
    let shell = try Launched(script: #"SSH_ASKPASS_PROMPT=confirm "$HELPER" question; true"#, environment: [
        "PATH": "/usr/bin:/bin",
        "HELPER": helper.path,
        SSHCommand.askpassSocketVariable: socketPath,
    ])
    defer { _ = shell.finish() }

    var waited = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0)]
    try #require(poll(&waited, 1, 30_000) == 1, "the helper never connected")
    let connection = accept(listener, nil, nil)
    try #require(connection >= 0)
    defer { close(connection) }
    // Once its message is in, the helper is the program at the other end, waiting for the answer.
    _ = try AskpassChannel.receive(from: connection)
    if gone {
        var process: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        try #require(getsockopt(connection, SOL_LOCAL, LOCAL_PEERPID, &process, &size) == 0 && process > 1)
        kill(process, SIGKILL)
        try #require(waitUntil { !FakeSSH.isRunning(process) }, "the helper did not end")
    }
    return PeerSignature.check(connection, against: requirement)
}

/// Returns the text of a requirement of the code, or `nil` when nothing is required.
func requirementText(_ requirement: HelperRequirement?) throws -> String? {
    guard case .code(let code)? = requirement else {
        return nil
    }
    var text: CFString?
    try #require(SecRequirementCopyString(code, [], &text) == errSecSuccess)
    return text as String?
}
