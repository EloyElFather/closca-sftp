// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// The socket between the askpass helper and the application: how messages cross it,
/// and who is allowed at the other end.
enum AskpassChannel {
    /// The longest message accepted, in bytes.
    static let maxMessageLength = 64 * 1024

    /// The longest socket path, in bytes: a socket address has room for 104, the last one a zero.
    static let maxPathLength = 103

    /// Sends a message, with its length in front as 4 bytes.
    ///
    /// - Throws: `AskpassError.emptyMessage` or `AskpassError.messageTooLarge` for a message
    ///   the other end would refuse, `AskpassError.connectionClosed` if the other end has
    ///   closed, or `AskpassError.systemCallFailed` for any other failure.
    static func send(_ message: [UInt8], to descriptor: Int32) throws {
        guard !message.isEmpty else {
            throw AskpassError.emptyMessage
        }
        guard message.count <= maxMessageLength else {
            throw AskpassError.messageTooLarge
        }
        // Without this, writing to an end that has closed kills this program with SIGPIPE.
        // If the other end has closed already, the system refuses the setting itself with
        // EINVAL, and writing then would be exactly the write that kills.
        guard fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0 else {
            let code = errno
            throw code == EINVAL ? AskpassError.connectionClosed : AskpassError.systemCallFailed(errno: code)
        }
        try translatingErrors {
            try PipeIO.writeAll(PacketFramer.frame(message), to: descriptor)
        }
    }

    /// Waits for a message and returns it without its length.
    ///
    /// The length is checked before any of the message is read.
    ///
    /// - Throws: `AskpassError.emptyMessage` or `AskpassError.messageTooLarge` for a length
    ///   that is not allowed, `AskpassError.connectionClosed` if the other end closes before
    ///   the message is complete, or `AskpassError.systemCallFailed` if a read fails.
    static func receive(from descriptor: Int32) throws -> [UInt8] {
        var reader = ByteReader(try read(4, from: descriptor))
        let length = Int(try reader.readUInt32())
        guard length > 0 else {
            throw AskpassError.emptyMessage
        }
        guard length <= maxMessageLength else {
            throw AskpassError.messageTooLarge
        }
        return try read(length, from: descriptor)
    }

    /// Tells for which `ssh` the process at the other end may be served: the main one, the one of the jump, or none.
    ///
    /// It has to belong to the same user and to be a child of the `ssh` this program launched, or of the process
    /// that was given the arguments of the jump while that one is still a child of the main `ssh`: once a process
    /// has ended its number names another one. Without these checks, any program of the user could connect and make
    /// the application show a real question for a password.
    static func origin(
        peerUser: uid_t,
        peerParent: pid_t?,
        user: uid_t,
        main: pid_t,
        jump: pid_t?,
        jumpParent: pid_t?
    ) -> PromptRequest.Origin? {
        guard peerUser == user, let peerParent else {
            return nil
        }
        if peerParent == main {
            return .destination
        }
        if let jump, peerParent == jump, jumpParent == main {
            return .jump
        }
        return nil
    }

    /// Returns the user of the process at the other end of a socket, that process and its parent,
    /// or `nil` if the system cannot tell the user.
    ///
    /// The process and its parent are `nil` if the system cannot tell them, as when the process has ended.
    static func peer(of descriptor: Int32) -> (user: uid_t, process: pid_t?, parent: pid_t?)? {
        var user: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(descriptor, &user, &group) == 0 else {
            return nil
        }

        var process: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &process, &size) == 0, process > 0,
              let parent = parent(of: process)
        else {
            return (user, nil, nil)
        }
        return (user, process, parent)
    }

    /// Returns the parent of a process, or `nil` if the system cannot tell it, as when the process has ended.
    static func parent(of process: pid_t) -> pid_t? {
        guard process > 0 else {
            return nil
        }
        var info = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else {
            return nil
        }
        return pid_t(info.pbi_ppid)
    }

    /// Returns the audit token of the process at the other end of a socket, or `nil` if the system cannot tell it.
    ///
    /// The token names the process as it is now, with a version that changes when it runs another program:
    /// unlike its number, it cannot come to name another process.
    static func auditToken(of descriptor: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == socklen_t(MemoryLayout<audit_token_t>.size)
        else {
            return nil
        }
        return token
    }

    /// Calls the function with the address of the socket at the given path.
    ///
    /// - Throws: `AskpassError.socketPathTooLong` if the path does not fit in a socket address.
    static func withAddress<Result>(
        of path: String,
        _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Result
    ) throws -> Result {
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathLength else {
            throw AskpassError.socketPathTooLong
        }
        // The address starts as all zeros, so the path is always followed by one.
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                try body(generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    // Reads exactly this many bytes, however many reads it takes.
    private static func read(_ count: Int, from descriptor: Int32) throws -> [UInt8] {
        var bytes: [UInt8] = []
        while bytes.count < count {
            let chunk = try translatingErrors {
                try PipeIO.readChunk(from: descriptor, upTo: count - bytes.count)
            }
            guard !chunk.isEmpty else {
                throw AskpassError.connectionClosed
            }
            bytes += chunk
        }
        return bytes
    }

    /// Runs what the transport knows how to do and reports its failures as errors of this channel.
    static func translatingErrors<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch TransportError.closed {
            throw AskpassError.connectionClosed
        } catch TransportError.systemCallFailed(let code) {
            throw AskpassError.systemCallFailed(errno: code)
        }
    }
}
