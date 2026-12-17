// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// What the program was asked to do on its command line.
enum Command: Equatable {
    /// List a folder of this Mac through its own SFTP server.
    case local(path: String)

    /// List a folder of a server through `ssh`, or through the program given in its place,
    /// with the usual known hosts or those of the file given.
    case remote(target: String, path: String, sshProgram: String?, knownHosts: String?)

    static let usage = """
        usage: sftp-probe [path]
               sftp-probe [--ssh-program file] [--known-hosts file] --ssh [user@]host[:port] [path]
        """

    /// Reads the arguments, or returns `nil` if they are neither of the two forms.
    ///
    /// What follows `--ssh` is the target whatever it looks like: whether it is a valid
    /// one is for `ConnectionTarget` to say, so that nothing is ever taken for an option of `ssh`.
    init?(arguments: [String]) {
        var rest = arguments[...]
        // Each takes the word after it, in this order, and only before `--ssh`: `.some(nil)` when it is not there, `nil` when it is wrong.
        func value(of option: String, before next: [String]) -> String?? {
            guard rest.first == option else {
                return .some(nil)
            }
            guard rest.count >= 3, next.contains(rest[rest.startIndex + 2]) else {
                return nil
            }
            defer { rest = rest.dropFirst(2) }
            return rest[rest.startIndex + 1]
        }
        guard let sshProgram = value(of: "--ssh-program", before: ["--known-hosts", "--ssh"]),
              let knownHosts = value(of: "--known-hosts", before: ["--ssh"])
        else {
            return nil
        }
        if rest.first == "--ssh" {
            rest = rest.dropFirst()
            guard let target = rest.first, rest.count <= 2 else {
                return nil
            }
            self = .remote(
                target: target,
                path: rest.count == 2 ? rest[rest.startIndex + 1] : ".",
                sshProgram: sshProgram,
                knownHosts: knownHosts
            )
        } else {
            guard rest.count <= 1 else {
                return nil
            }
            self = .local(path: rest.first ?? ".")
        }
    }
}
