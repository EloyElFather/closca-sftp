// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Connects to a server through `ssh` and starts an SFTP session over the connection.
///
/// The functions it is given are called from threads of its own: `onPrompt`, `onErrorLine` and `onSecretNote`
/// while `connect(to:)` waits, and `onExit` once the connection it established is over.
public struct SSHConnector: Sendable {
    /// The seconds `ssh` is given to end before a failure is reported without how it ended.
    static let exitWait: TimeInterval = 2

    /// What the program at the other end of the askpass socket has to be, or `nil` for the helper at `askpassURL`, byte
    /// for byte: the code hash of that file, read from it each time a connection begins.
    let helperRequirement: HelperRequirement?

    /// The seal of the app the helper is in, which says what the helper has to be and is looked at before anything is
    /// launched and at each message of a helper, or `nil` if the helper is not in the app this process runs from, by a
    /// path with no links: then the helper is required as its file is, and no saved secret goes without asking.
    let seal: BundleSeal?

    /// Whether a saved secret may be sent without asking: only when the helper is required, this process runs
    /// protected, with Hardened Runtime and no debugging permission, and the app the helper is in has a seal.
    let canSendUnasked: Bool

    private let askpassURL: URL
    private let sshURL: URL
    private let configFile: String?
    private let knownHosts: KnownHostsFiles
    private let keygenURL: URL
    private let secretStore: (any SecretStore)?
    private let onPrompt: @Sendable (PromptRequest) -> PromptReply
    private let onErrorLine: @Sendable ([UInt8]) -> Void
    private let onExit: @Sendable (ProcessExit) -> Void
    private let onSecretNote: @Sendable (SecretNote) -> Void

    /// Creates a connector.
    ///
    /// - Parameters:
    ///   - askpassURL: The askpass helper, which `ssh` runs each time it has a question.
    ///   - sshURL: The `ssh` to read the configuration with and to launch.
    ///   - configFile: The configuration of `ssh` to read, or `nil` for the one `ssh` reads by itself.
    ///   - knownHosts: The files `ssh` looks up the keys of servers in, and saves a key the person accepts to.
    ///   - secretStore: Where passwords and passphrases are saved, or `nil` to save, offer and send none. Unless this
    ///     app runs with Hardened Runtime and no debugging permission, from an app with the helper in it, a saved
    ///     secret is only ever offered, never sent without asking.
    ///   - onPrompt: Answers each question of `ssh` that a saved secret does not. It may take as long as a person needs.
    ///   - onErrorLine: Receives each line `ssh` writes to its error output, as bytes. Part
    ///     of them may come from the server: they go through `String(displaying:)` before
    ///     a person sees them.
    ///   - onExit: Is told once how `ssh` ended, for a connection that `connect(to:)` handed
    ///     over: whether it ended by itself, because the network went down, or because the
    ///     connection was given up. Its last lines have been handed over by then.
    ///   - onSecretNote: Is told what was done with saved secrets, for the log. It never carries a secret.
    public init(
        askpassURL: URL,
        sshURL: URL = SSHCommand.executableURL,
        configFile: String? = nil,
        knownHosts: KnownHostsFiles,
        secretStore: (any SecretStore)? = nil,
        onPrompt: @escaping @Sendable (PromptRequest) -> PromptReply,
        onErrorLine: @escaping @Sendable ([UInt8]) -> Void,
        onExit: @escaping @Sendable (ProcessExit) -> Void = { _ in },
        onSecretNote: @escaping @Sendable (SecretNote) -> Void = { _ in }
    ) {
        self.init(
            askpassURL: askpassURL,
            sshURL: sshURL,
            configFile: configFile,
            knownHosts: knownHosts,
            helperRequirement: nil,
            seal: BundleSeal.ofThisProcess(holding: askpassURL),
            secretStore: secretStore,
            onPrompt: onPrompt,
            onErrorLine: onErrorLine,
            onExit: onExit,
            onSecretNote: onSecretNote
        )
    }

    /// Creates a connector that sends saved secrets without asking as told, however this process runs: for the tests
    /// of the package, which run without Hardened Runtime. The app is not in the package and cannot call it.
    package init(
        askpassURL: URL,
        sshURL: URL,
        knownHosts: KnownHostsFiles,
        secretStore: (any SecretStore)?,
        canSendUnasked: Bool,
        onPrompt: @escaping @Sendable (PromptRequest) -> PromptReply,
        onErrorLine: @escaping @Sendable ([UInt8]) -> Void,
        onExit: @escaping @Sendable (ProcessExit) -> Void,
        onSecretNote: @escaping @Sendable (SecretNote) -> Void
    ) {
        self.init(
            askpassURL: askpassURL,
            sshURL: sshURL,
            knownHosts: knownHosts,
            helperRequirement: nil,
            seal: BundleSeal.ofThisProcess(holding: askpassURL),
            secretStore: secretStore,
            canSendUnasked: canSendUnasked,
            onPrompt: onPrompt,
            onErrorLine: onErrorLine,
            onExit: onExit,
            onSecretNote: onSecretNote
        )
    }

    /// Creates a connector whose helper has to meet the requirement given, which a test chooses, or by default its code
    /// hash, in an app with the seal given, if any, and which sends saved secrets without asking only if told to; by
    /// default, only if the requirement is enforced, the protection of this process allows it and there is a seal.
    /// A test may also choose the `ssh-keygen` that tells the known keys of a server.
    init(
        askpassURL: URL,
        sshURL: URL = SSHCommand.executableURL,
        configFile: String? = nil,
        knownHosts: KnownHostsFiles,
        helperRequirement: HelperRequirement?,
        seal: BundleSeal? = nil,
        secretStore: (any SecretStore)? = nil,
        canSendUnasked: Bool? = nil,
        runtimeAllows: Bool = RuntimeProtection.ofThisProcess,
        keygenURL: URL = KnownHostKeys.programURL,
        onPrompt: @escaping @Sendable (PromptRequest) -> PromptReply,
        onErrorLine: @escaping @Sendable ([UInt8]) -> Void,
        onExit: @escaping @Sendable (ProcessExit) -> Void = { _ in },
        onSecretNote: @escaping @Sendable (SecretNote) -> Void = { _ in }
    ) {
        self.askpassURL = askpassURL
        self.sshURL = sshURL
        self.configFile = configFile
        self.knownHosts = knownHosts
        self.keygenURL = keygenURL
        self.helperRequirement = helperRequirement
        self.seal = seal
        self.canSendUnasked = canSendUnasked ?? ((helperRequirement?.isEnforced ?? true) && runtimeAllows && seal != nil)
        self.secretStore = secretStore
        self.onPrompt = onPrompt
        self.onErrorLine = onErrorLine
        self.onExit = onExit
        self.onSecretNote = onSecretNote
    }

    /// A connection just made: its session, and the key the server presented to the main `ssh`.
    public struct Established: Sendable {
        /// The SFTP session, once the server has greeted.
        public let session: SFTPSession

        /// The key the helper told for the main `ssh`, which through a jump is that of the destination; `nil` if it told none.
        public let hostKey: PresentedHostKey?
    }

    /// Connects as `establish(to:cancellation:onResolved:)` does, and returns only the session.
    ///
    /// - Throws: What `establish(to:cancellation:onResolved:)` throws.
    public func connect(
        to request: ConnectionRequest,
        cancellation: ConnectionCancellation = ConnectionCancellation(),
        onResolved: (ResolvedHost, ResolvedHost?) -> Void = { _, _ in }
    ) throws -> SFTPSession {
        try establish(to: request, cancellation: cancellation, onResolved: onResolved).session
    }

    /// Reads the configuration of `ssh` for what was asked, launches `ssh` bound to what it resolved to,
    /// answers its questions and returns the SFTP session once the server has greeted, with the key the server presented.
    ///
    /// It blocks until the session is established, the connection fails or it is given up.
    /// Reading the configuration has no time limit of its own: a command of a `Match exec` may take long.
    /// A jump, of the site or of the configuration, is read with the same configuration and launched by the app,
    /// with the same protections as the main `ssh`; a jump that needs another one is not tried, nor one whose command
    /// would not fit in a message to the helper. A saved password goes unasked only to an `ssh` that asks again for one refused.
    /// When a connection fails by itself after a server presented its key, that key is compared with the known hosts
    /// to tell whether it changed: `ssh-keygen` reads them, for two seconds at most.
    ///
    /// - Parameters:
    ///   - request: What to connect to, and the key and the jump of the site.
    ///   - cancellation: What another thread gives the connection up with. Giving it up ends
    ///     `ssh` (or the `ssh -G` reading the configuration) and makes this call fail as if the person
    ///     had cancelled at a question. It goes on covering the session that is returned: giving it up
    ///     later ends that `ssh` too.
    ///   - onResolved: Is told, once, what the configuration resolved the destination and the jump to, before `ssh`
    ///     is launched.
    /// - Throws: A `ConnectionError` that says why there is no connection, and at which of the two servers, or the
    ///   error itself when it is not about how the connection ended: `ssh` could not be launched,
    ///   the askpass socket could not be created, or the server speaks another version of SFTP.
    public func establish(
        to request: ConnectionRequest,
        cancellation: ConnectionCancellation = ConnectionCancellation(),
        onResolved: (ResolvedHost, ResolvedHost?) -> Void = { _, _ in }
    ) throws -> Established {
        // Without its helper ssh takes every question as answered with nothing, and it
        // would send an empty password to the server.
        guard Self.isProgram(askpassURL) else {
            throw ConnectionError(reason: .helperMissing, exit: nil, lines: [])
        }
        // Before anything is launched, not even ssh to read the configuration.
        let requirement = try requirementOfHelper()
        let base = SSHEnvironment.current
        // Without the helper or its socket, which does not exist yet: what the configuration runs cannot ask anything.
        let resolver = SSHResolver(sshURL: sshURL, configFile: configFile, environment: base)
        let resolved = try Self.resolving(for: .destination) {
            try resolver.resolve(request, cancellation: cancellation)
        }
        let bastion: ResolvedHost?
        if let jump = resolved.jump {
            // The jump of the site, or else that of the configuration, through the same closed list.
            let through = try Self.resolving(for: .jump) {
                try resolver.resolve(ConnectionRequest(target: jump), cancellation: cancellation)
            }
            // Only one jump is made: the ssh of the jump goes nowhere through another.
            guard through.jump == nil else {
                throw ConnectionError(reason: .configurationRejected(.severalJumps), exit: nil, lines: [], origin: .jump)
            }
            bastion = through
        } else {
            bastion = nil
        }
        onResolved(resolved, bastion)
        let recent = OSAllocatedUnfairLock(initialState: RecentLines())
        let begun = try cancellation.begin(
            launching: {
                let server = try AskpassServer()
                // Made before ssh is launched: one that the helper could not be sent is never tried.
                let jump = bastion.map { jumpCommand(through: $0, to: resolved.account, base: base, socketPath: server.socketPath) }
                if let jump, !jump.fitsInOneMessage {
                    throw ConnectionError(reason: .configurationRejected(.jumpTooLong), exit: nil, lines: [], origin: .jump)
                }
                let transport = try ProcessTransport(
                    executableURL: sshURL,
                    arguments: SSHCommand.arguments(for: resolved, knownHosts: knownHosts, askpassURL: askpassURL),
                    environment: SSHEnvironment.launching(
                        base: base,
                        askpassURL: askpassURL,
                        socketPath: server.socketPath,
                        throughJump: bastion != nil
                    ),
                    onErrorLine: { [onErrorLine] line in
                        recent.withLock { $0.append(line) }
                        onErrorLine(line)
                    }
                )
                return (server: server, transport: transport, jump: jump)
            },
            endedBy: { launched in
                let (server, handle) = (launched.server, launched.transport.handle)
                return {
                    // First ssh, then the questions: a helper that found nobody to ask would
                    // fail, and ssh would take that for an empty answer. Closing the questions
                    // here, and not only when this call notices, removes the socket before
                    // whoever gave the connection up goes on, which may be to end the program.
                    handle.terminateAndWait()
                    server.close()
                }
            }
        )
        guard let (server, transport, jump) = begun else {
            throw ConnectionError(reason: .cancelled, exit: nil, lines: [])
        }
        // The questions end with this call, however it ends.
        defer { server.close() }
        let handle = transport.handle
        // The account each ssh was given: a password question has to name it to be answered with a saved one.
        var accounts: [PromptRequest.Origin: ServerAccount] = [.destination: resolved.account]
        accounts[.jump] = bastion?.account
        // Each ssh by what its own configuration says: one that does not ask again would hide a saved password that fails.
        var asksPasswordAgain: Set<PromptRequest.Origin> = resolved.asksPasswordAgain ? [.destination] : []
        if bastion?.asksPasswordAgain == true {
            asksPasswordAgain.insert(.jump)
        }
        let secrets = secretStore.map { store in
            ConnectionSecrets(
                store: store, accounts: accounts, canSendUnasked: canSendUnasked, asksPasswordAgain: asksPasswordAgain, onNote: onSecretNote
            )
        }
        let sealHolds: (@Sendable () -> Bool)?
        if let seal {
            sealHolds = { seal.holds() }
        } else {
            sealHolds = nil
        }
        server.start(
            servingChildrenOf: handle.identifier,
            requiring: requirement,
            sealHolds: sealHolds,
            jump: jump,
            secrets: secrets,
            onPrompt: onPrompt,
            // The group of ssh, while it leads it: the ssh of the jump and every helper end with it.
            endProcess: { handle.terminateAndWait() }
        )

        // Tells how ssh ended and what it wrote last.
        func ending() -> (exit: ProcessExit?, lines: [[UInt8]]) {
            // First of all, so that nobody is asked anything for a connection that is over.
            server.close()
            let exit = transport.waitForExit(upTo: Self.exitWait)
            return (exit, recent.withLock { $0.lines })
        }

        // Tells why the connection was ended on purpose, if it was: at a question or from outside.
        func endedOnPurpose() -> PromptEnd? {
            server.end ?? (cancellation.isCancelled ? .cancelled : nil)
        }

        // Which ssh asked the question that ended the connection; given up from outside, none in particular.
        func endedAt() -> PromptRequest.Origin {
            server.end == nil ? .destination : server.endOrigin ?? .destination
        }

        let session: SFTPSession
        do {
            // The greeting comes once ssh has finished with its questions.
            session = try SFTPSession(transport: transport)
        } catch {
            let (exit, lines) = ending()
            // Only for a connection that closed by itself: one ended on purpose says why, and so does one that is not SFTP.
            let changed = endedOnPurpose() == nil && ConnectionError.isClosed(error)
                ? changedKey(told: server, main: handle.identifier, destination: resolved.account, bastion: bastion?.account, base: base)
                : nil
            // Asked again: ending the connection on purpose has the last word, also while the keys were compared.
            throw ConnectionError.explaining(
                error, end: endedOnPurpose(), endOrigin: endedAt(), exit: exit, lines: lines, throughJump: bastion != nil,
                changedKey: changed
            )
        }

        // Ending the connection on purpose has the last word, whatever ssh did after it.
        if let end = endedOnPurpose() {
            session.close()
            let (exit, lines) = ending()
            throw ConnectionError(reason: ConnectionError.Reason(end), exit: exit, lines: lines, origin: endedAt())
        }
        // Established: what was sent loses its mark, and what was to be kept is kept. Not before: a connection that
        // never gets here leaves the mark, and keeps nothing typed.
        secrets?.connectionEstablished()
        // The cancellation keeps the connection: giving it up ends the ssh of this session too.
        transport.onExit(lastLineWait: Self.exitWait, onExit)
        // Told by the helper the main ssh ran, which through a jump went to the destination.
        return Established(session: session, hostKey: server.presented(by: handle.identifier))
    }

    /// Returns what the program at the other end of the socket has to be in this connection, before anything is launched.
    ///
    /// With a seal, it is the code hash the signature of the app sealed for its helper, which no file on disk changes,
    /// and the app has to be as it was signed just before and just after. Without one, it is the code hash of the file
    /// `ssh` will be told to run, read now: one replaced on disk since the last connection is required as it is now.
    ///
    /// - Throws: A `ConnectionError` with `helperNotTrusted` when the seal does not hold or the hash cannot be read.
    private func requirementOfHelper() throws -> HelperRequirement {
        let notTrusted = ConnectionError(reason: .helperNotTrusted, exit: nil, lines: [])
        guard seal?.holds() ?? true else {
            throw notTrusted
        }
        let requirement: HelperRequirement
        if let helperRequirement {
            requirement = helperRequirement
        } else if let seal {
            guard let sealed = seal.helperRequirement() else {
                throw notTrusted
            }
            requirement = sealed
        } else {
            do {
                requirement = try HelperRequirement.ofHelper(at: askpassURL)
            } catch {
                throw notTrusted
            }
        }
        guard seal?.holds() ?? true else {
            throw notTrusted
        }
        return requirement
    }

    /// Returns which `ssh` was presented a key the known hosts do not hold for its server, while they hold another, and
    /// that key: first the `ssh` of the jump, then the main one, each only if its helper told a key.
    ///
    /// It is how `ssh` decides that a key changed, done again by comparing keys, because what `ssh` writes about it can
    /// come from any server. `ssh-keygen` runs with the environment made from nothing, and all of it within `exitWait`.
    private func changedKey(
        told server: AskpassServer,
        main: pid_t,
        destination: ServerAccount,
        bastion: ServerAccount?,
        base: [String: String]
    ) -> (origin: PromptRequest.Origin, key: PresentedHostKey)? {
        let deadline = Date().addingTimeInterval(Self.exitWait)
        var sshs: [(origin: PromptRequest.Origin, process: pid_t?, account: ServerAccount)] = []
        if let bastion {
            sshs.append((.jump, server.jump, bastion))
        }
        sshs.append((.destination, main, destination))
        for ssh in sshs {
            guard let process = ssh.process, let key = server.presented(by: process) else {
                continue
            }
            // The home of the account, as the system has it: the one ssh takes `~/` for.
            let known = KnownHostKeys.lookUp(
                ssh.account.knownHostsName, in: knownHosts, home: base["HOME"], program: keygenURL, environment: base, until: deadline
            )
            if KnownHostKeys.isChanged(key, known: known) {
                return (ssh.origin, key)
            }
        }
        return nil
    }

    /// Returns what the helper that makes the jump becomes: this same `ssh`, with the arguments of the jump and the
    /// environment of the main one, made from nothing, but for the program of the jump, which it does not run.
    private func jumpCommand(through bastion: ResolvedHost, to destination: ServerAccount, base: [String: String], socketPath: String) -> JumpCommand {
        JumpCommand(
            program: sshURL.path,
            arguments: SSHCommand.jumpArguments(bastion: bastion, destination: destination, knownHosts: knownHosts, askpassURL: askpassURL),
            environment: SSHEnvironment.launching(base: base, askpassURL: askpassURL, socketPath: socketPath)
        )
    }

    // Turns what went wrong reading the configuration into why there is no connection, at the server it was read for.
    private static func resolving(for origin: PromptRequest.Origin, _ resolve: () throws -> ResolvedHost) throws -> ResolvedHost {
        do {
            return try resolve()
        } catch ResolveError.cancelled {
            throw ConnectionError(reason: .cancelled, exit: nil, lines: [])
        } catch let error as ResolveError {
            throw ConnectionError(reason: .configurationRejected(error), exit: nil, lines: [], origin: origin)
        }
    }

    private static func isProgram(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return url.isFileURL
            && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }
}
