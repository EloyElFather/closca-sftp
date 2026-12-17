// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// What the askpass helper sends to the application (version 2): the byte after the version says which of its roles it plays.
///
/// The role comes from how `ssh` ran the helper, never from a text: a question of `ssh` can carry what the server wrote.
enum AskpassRequest: Equatable {
    /// The version of the messages. Both ends come from the same build, so there is only one.
    static let version: UInt8 = 2

    /// A question of `ssh`: the value of `SSH_ASKPASS_PROMPT`, empty if `ssh` did not set it, and the question as `ssh` gave it.
    case prompt(hint: [UInt8], prompt: [UInt8])

    /// The key `ssh` says the server presented: the name it looks the key up by, its type and its fingerprint.
    case hostKey(host: [UInt8], type: [UInt8], fingerprint: [UInt8])

    /// The arguments of the `ssh` that makes a jump.
    case jumpArguments

    private static let promptRole: UInt8 = 0
    private static let hostKeyRole: UInt8 = 1
    private static let jumpArgumentsRole: UInt8 = 2

    /// Reads a request from the bytes of a message.
    ///
    /// - Throws: `AskpassError.unsupportedVersion` if the version is another one,
    ///   `AskpassError.unknownRole` if the role is none of the three,
    ///   `DecodeError.truncated` if a field is cut short, or
    ///   `AskpassError.trailingBytes` if bytes follow the last field.
    init(decoding bytes: [UInt8]) throws {
        var reader = ByteReader(bytes)
        let version = try reader.readUInt8()
        guard version == Self.version else {
            throw AskpassError.unsupportedVersion(version)
        }
        let role = try reader.readUInt8()
        switch role {
        case Self.promptRole:
            let hint = try reader.readString()
            let prompt = try reader.readString()
            self = .prompt(hint: hint, prompt: prompt)
        case Self.hostKeyRole:
            let host = try reader.readString()
            let type = try reader.readString()
            let fingerprint = try reader.readString()
            self = .hostKey(host: host, type: type, fingerprint: fingerprint)
        case Self.jumpArgumentsRole:
            self = .jumpArguments
        default:
            throw AskpassError.unknownRole(role)
        }
        guard reader.remaining == 0 else {
            throw AskpassError.trailingBytes
        }
    }

    /// Returns the bytes of the message: the version, the role and the fields of that role.
    func encoded() -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt8(Self.version)
        switch self {
        case .prompt(let hint, let prompt):
            writer.writeUInt8(Self.promptRole)
            writer.writeString(hint)
            writer.writeString(prompt)
        case .hostKey(let host, let type, let fingerprint):
            writer.writeUInt8(Self.hostKeyRole)
            writer.writeString(host)
            writer.writeString(type)
            writer.writeString(fingerprint)
        case .jumpArguments:
            writer.writeUInt8(Self.jumpArgumentsRole)
        }
        return writer.bytes
    }
}

/// What the helper that makes a jump becomes: a program, its arguments and its whole environment, as bytes.
///
/// Nothing of it goes through a shell, and the environment is all the program gets: nothing is inherited.
public struct JumpCommand: Equatable, Sendable {
    /// The full path of the program.
    public let program: [UInt8]

    /// The arguments after the name of the program.
    public let arguments: [[UInt8]]

    /// Each variable as `NAME=value`.
    public let environment: [[UInt8]]

    init(program: [UInt8], arguments: [[UInt8]], environment: [[UInt8]]) {
        self.program = program
        self.arguments = arguments
        self.environment = environment
    }

    /// Tells whether the helper can be sent it: whether it fits in one message, as `AskpassResponse.launch`.
    var fitsInOneMessage: Bool {
        AskpassResponse.launch(self).encoded().count <= AskpassChannel.maxMessageLength
    }

    /// Makes the command from text, with the variables sorted by name.
    init(program: String, arguments: [String], environment: [String: String]) {
        self.program = Array(program.utf8)
        self.arguments = arguments.map { Array($0.utf8) }
        self.environment = environment.sorted { $0.key < $1.key }.map { Array("\($0.key)=\($0.value)".utf8) }
    }
}

/// What the application sends back to the askpass helper.
enum AskpassResponse: Equatable {
    /// Hand these bytes to `ssh` as the answer. For a host key, an empty one says the application took it.
    case answer([UInt8])

    /// Hand nothing to `ssh` and leave with a failure.
    case cancel

    /// Become this program, to make the jump.
    case launch(JumpCommand)

    private static let answerStatus: UInt8 = 0
    private static let cancelStatus: UInt8 = 1
    private static let launchStatus: UInt8 = 2

    /// Reads a response from the bytes of a message.
    ///
    /// - Throws: `AskpassError.unknownStatus` if the status is none of the three,
    ///   `DecodeError.truncated` if a field is cut short, `AskpassError.invalidCommand` if
    ///   what to become has a program that is not a full path or a zero byte anywhere, or
    ///   `AskpassError.trailingBytes` if bytes follow the last field.
    init(decoding bytes: [UInt8]) throws {
        var reader = ByteReader(bytes)
        let status = try reader.readUInt8()
        switch status {
        case Self.answerStatus:
            self = .answer(try reader.readString())
        case Self.cancelStatus:
            _ = try reader.readString()
            self = .cancel
        case Self.launchStatus:
            self = .launch(try Self.readCommand(&reader))
        default:
            throw AskpassError.unknownStatus(status)
        }
        guard reader.remaining == 0 else {
            throw AskpassError.trailingBytes
        }
    }

    /// Returns the bytes of the message: the status and its fields; a cancellation has an empty string.
    func encoded() -> [UInt8] {
        var writer = ByteWriter()
        switch self {
        case .answer(let text):
            writer.writeUInt8(Self.answerStatus)
            writer.writeString(text)
        case .cancel:
            writer.writeUInt8(Self.cancelStatus)
            writer.writeString([UInt8]())
        case .launch(let command):
            writer.writeUInt8(Self.launchStatus)
            writer.writeString(command.program)
            for list in [command.arguments, command.environment] {
                writer.writeUInt32(UInt32(list.count))
                list.forEach { writer.writeString($0) }
            }
        }
        return writer.bytes
    }

    // The program, then the arguments and the environment, each list with its count in front. The strings are read
    // one by one, so a count never makes room for anything: a count larger than the message runs out of bytes first.
    private static func readCommand(_ reader: inout ByteReader) throws -> JumpCommand {
        let program = try reader.readString()
        var lists: [[[UInt8]]] = []
        for _ in 0..<2 {
            let count = try reader.readUInt32()
            var list: [[UInt8]] = []
            var read: UInt32 = 0
            while read < count {
                list.append(try reader.readString())
                read += 1
            }
            lists.append(list)
        }
        // Each one becomes a string of C, which a zero would cut short; and the program is never looked up in a PATH.
        guard program.first == UInt8(ascii: "/"), !([program] + lists[0] + lists[1]).contains(where: { $0.contains(0) }) else {
            throw AskpassError.invalidCommand
        }
        return JumpCommand(program: program, arguments: lists[0], environment: lists[1])
    }
}

/// An error in the channel between the askpass helper and the application.
public enum AskpassError: Error, Equatable {
    /// The request has a version this build does not speak.
    case unsupportedVersion(UInt8)

    /// The request has a role this build does not know.
    case unknownRole(UInt8)

    /// The response has a status this build does not know.
    case unknownStatus(UInt8)

    /// The response is not of the kind the request asks for: an answer for what to become, or the other way round.
    case unexpectedResponse

    /// What the helper of a jump is to become has a program that is not a full path, or a zero byte somewhere.
    case invalidCommand

    /// There are bytes after the last field of a message.
    case trailingBytes

    /// A message declares a length of zero.
    case emptyMessage

    /// A message is longer than `AskpassChannel.maxMessageLength`.
    case messageTooLarge

    /// The other end closed the connection before the message was complete.
    case connectionClosed

    /// The path of the socket does not fit in a socket address.
    case socketPathTooLong

    /// A system call failed with this error number.
    case systemCallFailed(errno: Int32)
}
