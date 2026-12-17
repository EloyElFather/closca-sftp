// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import Foundation

/// The sentences the window says about a pane and a connection, in the language of the system.
///
/// Text that came from a server or from `ssh` is never a key of the catalog: it goes in as an argument.
@MainActor
enum Texts {
    /// Says why a folder could not be shown.
    static func failure(_ failure: BrowseFailure) -> String {
        switch failure {
        case .notFound:
            // Also what a link leads to, when it is gone by the time it is followed.
            String(localized: "The folder, or what the link leads to, does not exist.")
        case .accessDenied:
            String(localized: "You do not have permission to open this folder.")
        case .privacyDenied:
            String(localized: "macOS did not let the app into this folder. You can allow it in System Settings, under Privacy & Security.")
        case .notADirectory:
            String(localized: "That is not a folder.")
        case .refused(let message):
            String(localized: "The server refused: \(message)")
        case .invalidName:
            String(localized: "The server listed a name that is not safe to use, so the folder is not shown.")
        case .invalidPath:
            String(localized: "That is not a full path.")
        case .connectionLost:
            String(localized: "The connection was lost.")
        case .other(let text):
            text
        }
    }

    /// Says why what a pane shows is not the whole folder.
    static func incomplete(_ incomplete: PaneModel.Incomplete) -> String {
        switch incomplete {
        case .stopped:
            String(localized: "Stopped: only part of the folder is shown.")
        case .limitReached:
            String(localized: "This folder has more than \(PaneModel.itemLimit) items; only the first \(PaneModel.itemLimit) are shown.")
        case .nameLimitReached:
            String(localized: "The names in this folder take more room than a pane keeps; only the first part of the folder is shown.")
        case .failed(let reason):
            String(localized: "Only part of the folder is shown. \(failure(reason))")
        }
    }

    /// Says what a pane is doing, or nothing when it is idle.
    static func activity(_ activity: PaneModel.Activity) -> String? {
        switch activity {
        case .idle:
            nil
        case .listing(let count):
            String(localized: "Listing… \(count) items")
        case .resolvingLinks(let left):
            String(localized: "Checking where \(left) links lead…")
        }
    }

    /// Says where the connection stands, naming the server as given or else as the connection names it.
    static func connection(_ state: ConnectionModel.State, named name: String? = nil) -> String {
        switch state {
        case .disconnected:
            String(localized: "Not connected")
        case .resolving(let target):
            String(localized: "Reading the ssh configuration for \(name ?? target)…")
        case .connecting(let target):
            String(localized: "Connecting to \(name ?? target)…")
        case .asking(let target, _):
            String(localized: "\(name ?? target) is waiting for an answer")
        case .connected(let target):
            String(localized: "Connected to \(name ?? target)")
        case .failed(let target, _):
            String(localized: "Could not connect to \(name ?? target)")
        case .lost(let target, _):
            String(localized: "The connection to \(name ?? target) was lost")
        }
    }

    /// Says that a password was taken out of the field of the list, without repeating it.
    static let passwordTakenOut = String(localized: "A password does not go in the address. Type it when the server asks for it.")

    /// Says that the server still does not answer a connection, a while after it began.
    static let noAnswerYet = String(localized: "Still no answer. If this server is behind a VPN, check that the VPN is connected.")

    /// Says why no site can be saved while the file of sites is of a newer version of the app.
    static let newerSitesFile = String(localized: "The file of saved sites is from a newer version of the app, so no site can be saved here.")

    /// Names a section of the list of servers, or nothing for the row of what is typed.
    /// What a question for a password or a passphrase says about the one saved for it.
    static func savedSecretNotice(_ notice: PromptQuestion.Notice, isPassphrase: Bool) -> String {
        switch notice {
        case .otherHostKey:
            String(localized: "The key of this server is not the one it had when you saved the password.")
        case .savedNotAccepted:
            isPassphrase
                ? String(localized: "The saved passphrase was not accepted.")
                : String(localized: "The saved password was not accepted.")
        case .savedFailedLastTime:
            isPassphrase
                ? String(localized: "The saved passphrase did not work last time.")
                : String(localized: "The saved password did not work last time.")
        }
    }

    static func sectionTitle(_ section: ServerEntry.Section) -> String? {
        switch section {
        case .typed:
            nil
        case .recents:
            String(localized: "Recents")
        case .saved:
            String(localized: "Saved")
        case .config:
            String(localized: "From ~/.ssh/config")
        }
    }

    /// Says what the person should know about the file of saved sites.
    static func catalogNotice(_ notice: ServerCatalog.Notice) -> String {
        switch notice {
        case .setAside:
            String(localized: "The file of saved sites could not be read whole, so it was moved aside before a new one was written. It is here:")
        case .newerVersion:
            String(localized: "The file of saved sites is from a newer version of the app. Its sites are not shown, and it is not changed.")
        case .sitesSkipped(let count):
            String(localized: "\(count) saved sites could not be read and are not shown. The file will be moved aside, not deleted, before the next change.")
        case .unreadable:
            String(localized: "The file of saved sites could not be read. It will be moved aside, not deleted, before the next change.")
        case .cannotSave(.full):
            String(localized: "The site was not saved: the file of saved sites is full.")
        case .cannotSave(.tooLarge):
            String(localized: "The site was not saved: the file of saved sites would be too large to read back.")
        case .cannotSave(.changedMeanwhile):
            String(localized: "The change was not saved, because another program kept changing the file of saved sites at the same time. It lasts until the app quits.")
        case .cannotSave(.busy):
            String(localized: "The change was not saved, because another copy of the app was saving at the same time. It lasts until the app quits.")
        case .cannotSave(.newerVersion):
            String(localized: "Nothing was saved: a newer version of the app wrote the file of saved sites in the meantime.")
        case .cannotSave(.cannotSetAside):
            String(localized: "The change was not saved, because the file of saved sites, which could not be read, could not be moved aside either. It lasts until the app quits.")
        case .cannotSave(.cannotWrite(let code)):
            String(localized: "The change was not saved: \(String(cString: strerror(code))). It lasts until the app quits.")
        case .cannotSaveRecents(.newerVersion):
            String(localized: "The recents were not saved: a newer version of the app wrote their file.")
        case .cannotSaveRecents(.cannotWrite(let code)):
            String(localized: "The recents were not saved: \(String(cString: strerror(code))).")
        case .cannotSaveRecents(.changedMeanwhile):
            String(localized: "The recents were not saved, because another program kept changing their file at the same time.")
        case .cannotSaveRecents(.busy):
            String(localized: "The recents were not saved, because another copy of the app was saving at the same time.")
        case .cannotSaveRecents:
            String(localized: "The recents were not saved.")
        }
    }

    /// Says what is wrong with a field of the sheet of a site.
    static func fieldProblem(_ problem: SiteDraft.FieldProblem) -> String {
        switch problem {
        case .site(.nameEmpty):
            String(localized: "Type a name.")
        case .site(.nameTooLong):
            String(localized: "The name is too long.")
        case .site(.nameHasControl):
            String(localized: "A name cannot have a line break, a tab or another control character.")
        case .site(.nameHasHidden):
            String(localized: "A name cannot have characters that do not show, line separators, or spaces other than the plain one.")
        case .site(.pathNotAbsolute):
            String(localized: "Type a full path, starting with / or ~/.")
        case .site(.pathInvalid):
            String(localized: "The path has a character that is not allowed, or is too long.")
        case .site(.folderInvalid):
            String(localized: "The folder has a character that is not allowed, or is too long.")
        case .target(.emptyHost):
            String(localized: "Type a host.")
        case .target(.invalidHost):
            String(localized: "The host has a character that is not allowed, starts with a dash or is too long.")
        case .target(.emptyUser), .target(.invalidUser):
            String(localized: "The user has a character that is not allowed, starts with a dash or is too long.")
        case .target(.invalidPort), .portNotANumber:
            String(localized: "The port has to be a number from 1 to 65535.")
        case .portInHost:
            String(localized: "The port goes in its own field.")
        case .target(.unbalancedBrackets):
            String(localized: "An IPv6 address goes between brackets, and only a port can follow them: [::1]:22.")
        }
    }

    /// Says why the text typed is not a place to connect to, or nothing if the rows say nothing of it.
    static func targetError(of rows: ServerPicker.Rows) -> String? {
        switch rows.problem {
        case nil:
            nil
        case .passwordInAddress?:
            passwordTakenOut
        case .notSFTP?:
            String(localized: "This app only speaks SFTP: an address has to start with sftp://.")
        case .pathInvalid?:
            String(localized: "The folder of the address has an escape that is not one, or a character that is not allowed.")
        case .target(.emptyHost)?:
            String(localized: "Type a host, as user@host or user@host:port.")
        case .target(.invalidHost)?:
            String(localized: "The host has a character that is not allowed, starts with a dash or is too long.")
        case .target(.emptyUser)?:
            String(localized: "There is nothing before the @.")
        case .target(.invalidUser)?:
            String(localized: "The user has a character that is not allowed, starts with a dash or is too long.")
        case .target(.invalidPort)?:
            String(localized: "The port has to be a number from 1 to 65535.")
        case .target(.unbalancedBrackets)?:
            String(localized: "An IPv6 address goes between brackets, and only a port can follow them: [::1]:22.")
        }
    }

    /// Says why a connection could not be established.
    ///
    /// The reason only explains: nothing is allowed or refused because of it.
    static func connectionFailure(_ failure: ConnectionFailure) -> String {
        switch failure.reason {
        case nil:
            String(localized: "The connection could not be established. The log says what ssh wrote.")
        case .helperMissing?:
            String(localized: "The askpass helper is missing from the app, so ssh could not ask anything. Build the app again.")
        case .hostKeyRejected?:
            String(localized: "You did not trust the key of the server. No password or key was offered to it.")
        case .cancelled?:
            String(localized: "The connection was cancelled.")
        case .hostKeyNotAccepted?:
            String(localized: "The key of the server is not the one you were shown, so the connection was ended. No password or key was offered to it.")
        case .unsendableAnswer?:
            String(localized: "The answer could not reach ssh whole, because it has a line break or is too long, so it was not sent.")
        case .helperNotTrusted?:
            String(localized: "The app on disk is not the one that is running, or its helper is not the one expected, so the connection was ended. If you have just updated the app, quit it and open it again; if it happens again, install it again.")
        case .hostKeyChanged?:
            String(localized: "The key of the server is not the one this Mac has saved for it.")
        case .permissionDenied?:
            String(localized: "The server did not accept the login. Check the user, the password or the key.")
        case .noSFTPSubsystem?:
            String(localized: "The server accepted the login, but it does not offer SFTP.")
        case .unreachable?:
            String(localized: "The server could not be reached. Check the host, the port, the network and, if the server is behind a VPN, that the VPN is connected.")
        case .notSFTP?:
            String(localized: "What came through the connection is not SFTP. The server may print text when a session starts, for example from a shell startup file.")
        case .connectionReset?:
            String(localized: "The server closed the connection as soon as it began. It may be refusing this address for a while after failed attempts: wait a minute before trying again.")
        case .sshFailed?:
            String(localized: "ssh could not connect. The log says what it wrote.")
        case .configurationRejected(.sshFailed)?:
            String(localized: "ssh could not read its configuration. The log says what it wrote.")
        case .configurationRejected(.outputTooLarge)?:
            String(localized: "What ssh -G wrote is longer than the app reads, so the connection was not tried.")
        case .configurationRejected(.outputMalformed)?:
            String(localized: "What ssh -G wrote does not have its usual shape, so the connection was not tried.")
        case .configurationRejected(.invalidValue(let option))?:
            String(localized: "The ssh configuration gives \(option) a value the app does not take, so the connection was not tried.")
        case .configurationRejected(.proxyCommand)?:
            String(localized: "The ssh configuration sets a ProxyCommand for this server. The app does not run it, so the connection was not tried.")
        case .configurationRejected(.severalJumps)?:
            String(localized: "This connection needs more than one jump server, and the app connects through one only.")
        case .configurationRejected(.jumpTooLong)?:
            String(localized: "The ssh configuration gives the jump server more than the app can pass on to it, so the connection was not tried.")
        case .configurationRejected(.cancelled)?:
            String(localized: "The connection was cancelled.")
        }
    }

    /// Says how `ssh` ended, if it is known.
    static func exit(of failure: ConnectionFailure) -> String? {
        switch failure.exit {
        case nil:
            nil
        case .exited(let status)?:
            String(localized: "ssh exited with status \(Int(status)).")
        case .signaled(let signal)?:
            String(localized: "ssh was ended by signal \(Int(signal)).")
        }
    }

    /// Says how many rows a pane shows and how many are selected.
    static func count(items: Int, selected: Int) -> String {
        selected == 0
            ? String(localized: "\(items) items")
            : String(localized: "\(selected) of \(items) selected")
    }

    // MARK: Operations

    /// Says why an operation on a file did not happen.
    static func operationFailure(_ failure: OperationFailure) -> String {
        switch failure {
        case .browse(let reason):
            switch reason {
            case .notFound:
                String(localized: "It no longer exists.")
            case .accessDenied:
                String(localized: "You do not have permission.")
            case .privacyDenied:
                String(localized: "macOS did not let the app in there. You can allow it in System Settings, under Privacy & Security.")
            case .notADirectory:
                String(localized: "A part of the path is not a folder.")
            case .refused(let message):
                String(localized: "The server refused: \(message)")
            case .invalidName:
                String(localized: "The server listed a name that is not safe to use.")
            case .invalidPath:
                String(localized: "The path is not valid.")
            case .connectionLost:
                String(localized: "The connection was lost.")
            case .other(let text):
                reason == .serverStalls
                    ? String(localized: "The server sent the file a few bytes at a time, so the download was stopped.")
                    : text
            }
        case .alreadyExists:
            String(localized: "Something with that name already exists.")
        case .invalidName(let problem):
            nameProblem(problem)
        case .notEmptied:
            String(localized: "Some of what it holds could not be deleted, so it stays.")
        case .tooDeep:
            String(localized: "It is too deep to go into.")
        case .tooManyFailures:
            String(localized: "Too much of what it holds could not be deleted, so it was left as it is.")
        case .otherDisk:
            String(localized: "It is on another disk, which is not gone into.")
        case .isLink:
            String(localized: "It is a symbolic link: the permissions of a link are not changed.")
        case .kindUnknown:
            String(localized: "The server did not say what kind of file it is, so its permissions were not changed: if it were a link, those of what it points to would change.")
        case .notAllowedByMacOS:
            String(localized: "macOS did not allow it. The file may be locked, protected by the system, or need a permission you can give in System Settings, under Privacy & Security.")
        case .refusedLongName(let message):
            String(localized: "The server refused the name. It may be too long for this server: most take \(NewName.usualServerByteLimit) bytes at most. The server said: \(message)")
        case .placeChanged:
            String(localized: "The pane moved to another folder or connection before it was confirmed, so nothing was done.")
        }
    }

    /// Says why a typed name cannot be used.
    static func nameProblem(_ problem: NewName.Problem) -> String {
        switch problem {
        case .empty:
            String(localized: "Type a name.")
        case .dotOrDotDot:
            String(localized: "“.” and “..” are not names.")
        case .slash:
            String(localized: "A name cannot have a slash (/).")
        case .control:
            String(localized: "A name cannot have a line break, a tab or another control character.")
        case .tooLong:
            String(localized: "The name is too long.")
        case .invisible:
            String(localized: "A name cannot have characters that do not show, line separators, or spaces other than the plain one.")
        }
    }

    /// Says what an operation of a pane is doing, or nothing when none is running.
    static func operation(_ activity: PaneOperations.Activity) -> String? {
        guard case .running(let kind, let done, _) = activity else {
            return nil
        }
        switch kind {
        case .rename:
            return String(localized: "Renaming…")
        case .makeDirectory:
            return String(localized: "Making the folder…")
        case .makeFile:
            return String(localized: "Making the file…")
        case .delete:
            return String(localized: "Deleting… \(done) done")
        case .trash:
            return String(localized: "Moving to the Trash… \(done) done")
        case .permissions:
            return String(localized: "Changing permissions… \(done) done")
        }
    }

    /// Says how an operation on several rows ended.
    static func reportTitle(_ report: PaneOperations.Report) -> String {
        if report.lostConnection {
            return String(localized: "The connection was lost before the operation ended.")
        }
        if report.stopped {
            return String(localized: "The operation was stopped.")
        }
        switch report.kind {
        case .delete:
            return String(localized: "\(report.failureCount) items could not be deleted.")
        case .trash:
            return String(localized: "\(report.failureCount) items could not be moved to the Trash.")
        case .permissions:
            return String(localized: "\(report.failureCount) items could not be changed.")
        case .rename, .makeDirectory, .makeFile:
            return String(localized: "\(report.failureCount) items failed.")
        }
    }

    /// Says how much of an operation on several rows was done.
    static func reportDone(_ report: PaneOperations.Report) -> String {
        switch report.kind {
        case .delete:
            String(localized: "\(report.done) deleted.")
        case .trash:
            String(localized: "\(report.done) moved to the Trash.")
        case .permissions:
            String(localized: "\(report.done) changed.")
        case .rename, .makeDirectory, .makeFile:
            String(localized: "\(report.done) done.")
        }
    }

    // MARK: Copies

    /// Says what an item of the queue copies: the name chosen, and how many more were chosen with it.
    static func transferTitle(_ item: TransferQueue.Item) -> String {
        let title = Formatting.isolated(item.title)
        return item.count == 1 ? title : String(localized: "\(title) and \(item.count - 1) more")
    }

    /// Says from which folder to which an item copies, by their whole paths and on which side each one is.
    static func transferRoute(_ item: TransferQueue.Item) -> String {
        let from = Formatting.isolated(item.from)
        let to = Formatting.isolated(item.to)
        return item.direction == .upload
            ? String(localized: "From \(from) on this Mac to \(to) on the server")
            : String(localized: "From \(from) on the server to \(to) on this Mac")
    }

    /// Says from which folder to which an item copies by their names alone, «mac → server»: the whole route goes in its help.
    static func transferPath(_ item: TransferQueue.Item) -> String {
        Formatting.isolated(Formatting.lastName(of: item.from)) + " → " + Formatting.isolated(Formatting.lastName(of: item.to))
    }

    /// Says where an item of the queue stands and, while it copies and the server answers, its speed and the time left.
    static func transferStatus(_ item: TransferQueue.Item, silent: Bool) -> String {
        ([transferState(item.state)] + transferPace(item, silent: silent)).joined(separator: " · ")
    }

    /// Returns the speed and the time left of an item while it copies and the server answers; nothing otherwise.
    ///
    /// A speed is only what was measured last: once nothing moves, it would tell what is no longer true.
    static func transferPace(_ item: TransferQueue.Item, silent: Bool) -> [String] {
        guard item.state == .copying, !silent else {
            return []
        }
        var parts: [String] = []
        if let speed = item.progress.bytesPerSecond {
            parts.append(Formatting.speed(speed))
        }
        if let left = item.progress.secondsLeft {
            parts.append(String(localized: "\(Formatting.timeLeft(left)) left"))
        }
        return parts
    }

    /// Says how much of an item is done, bytes in the unit of their total and files: «3.2 MB of 8 MB · 1 of 5»; once it
    /// ended, what happened to its files.
    static func transferAmount(_ item: TransferQueue.Item) -> String {
        switch item.state {
        case .finished(let report), .stopped(let report):
            return transferOutcome(report)
        default:
            break
        }
        let progress = item.progress
        if let total = progress.totalBytes, let files = progress.totalFiles {
            let bytes = Formatting.bytes(progress.doneBytes, of: total)
            return String(localized: "\(bytes.part) of \(bytes.total)") + " · " + String(localized: "\(progress.filesDone) of \(files)")
        }
        return String(localized: "\(Formatting.bytes(progress.doneBytes)) so far") + " · "
            + String(localized: "\(progress.filesDone) of \(progress.filesKnown)…")
    }

    /// Says where an item of the queue stands.
    static func transferState(_ state: TransferQueue.State) -> String {
        switch state {
        case .waiting:
            String(localized: "Waiting")
        case .preparing:
            String(localized: "Preparing…")
        case .copying:
            String(localized: "Copying")
        case .deciding:
            String(localized: "Waiting for your decision")
        case .pausing:
            String(localized: "Pausing…")
        case .paused:
            String(localized: "Paused")
        case .interrupted:
            String(localized: "Interrupted")
        case .finished(let report) where report.failureCount > 0:
            String(localized: "Done, \(report.failureCount) failed")
        case .finished:
            String(localized: "Done")
        case .stopped:
            String(localized: "Stopped")
        }
    }

    /// Says in a few words how the copy that runs goes, for the status bar: "12 of 340 · 4.2 MB/s · 1 min".
    static func transferSummary(_ item: TransferQueue.Item, silent: Bool) -> String {
        let progress = item.progress
        switch item.state {
        case .deciding:
            return String(localized: "A file already exists")
        case .pausing:
            return String(localized: "Pausing…")
        case .preparing where progress.filesKnown == 0:
            return String(localized: "Preparing the copy…")
        default:
            break
        }
        var parts = [
            progress.totalFiles.map { String(localized: "\(progress.filesDone) of \($0)") }
                ?? String(localized: "\(progress.filesDone) of \(progress.filesKnown)…"),
        ]
        if item.state == .copying, !silent {
            if let speed = progress.bytesPerSecond {
                parts.append(Formatting.speed(speed))
            }
            if let left = progress.secondsLeft {
                parts.append(Formatting.timeLeft(left))
            }
        }
        return parts.joined(separator: " · ")
    }

    /// Says why something of a copy was not copied.
    static func transferFailure(_ reason: TransferQueue.FailureReason) -> String {
        switch reason {
        case .link:
            String(localized: "It is a symbolic link inside a folder, and those are never followed.")
        case .special:
            String(localized: "It is not a regular file or a folder.")
        case .suspiciousName:
            String(localized: "Its name has characters that do not show as what they are, so it is not copied.")
        case .notAllowedOnMac:
            String(localized: "Its name cannot be used on this Mac.")
        case .tooDeep:
            String(localized: "It is too deep inside folders to be copied.")
        case .nameClash:
            String(localized: "On this Mac it would take the name of something else this copy made, which differs only in capitals or accents.")
        case .destinationIsLink:
            String(localized: "A symbolic link has its name at the destination, and those are never followed or replaced.")
        case .destinationIsFolder:
            String(localized: "A folder has its name at the destination, and a file never replaces a folder.")
        case .destinationIsFile:
            String(localized: "A file has its name at the destination, and a folder never replaces a file.")
        case .destinationExists:
            String(localized: "Something with its name appeared at the destination while it was copied.")
        case .destinationChanged:
            String(localized: "The file at the destination is no longer the one that was going to be replaced.")
        case .partialReplaced:
            String(localized: "Something else took the name of its partial file while it was copied, so the copy was not put in its place.")
        case .notRegularFile:
            String(localized: "It is no longer a regular file.")
        case .sourceShrank:
            String(localized: "The file on the server got shorter while it was copied.")
        case .sourceChanged:
            String(localized: "The file on this Mac changed while it was copied.")
        case .noSpace:
            String(localized: "There is no room for it on the disk of this Mac.")
        case .sizeMismatch:
            String(localized: "The copy does not measure what the original does.")
        case .failed(let failure):
            operationFailure(failure)
        }
    }

    /// Says how a copy ended.
    static func transferReportTitle(_ report: TransferQueue.Report) -> String {
        if report.lostConnection {
            return String(localized: "The connection was lost before the copy ended.")
        }
        if report.stopped {
            return String(localized: "The copy was stopped.")
        }
        if report.failureCount == 0 {
            return String(localized: "The copy is done.")
        }
        return String(localized: "\(report.failureCount) items could not be copied.")
    }

    /// Says in one line what happened to the files of a copy that ended, each count only if there is any: «3 copied ·
    /// 1 skipped · 2 ._/.DS_Store left out · 1 failed», or «0 copied» when nothing happened to any.
    static func transferOutcome(_ report: TransferQueue.Report) -> String {
        var parts: [String] = []
        if report.done > 0 {
            parts.append(String(localized: "\(report.done) copied"))
        }
        if report.skipped > 0 {
            parts.append(String(localized: "\(report.skipped) skipped"))
        }
        if report.omitted > 0 {
            parts.append(String(localized: "\(report.omitted) ._/.DS_Store left out"))
        }
        if report.failureCount > 0 {
            parts.append(String(localized: "\(report.failureCount) failed"))
        }
        return parts.isEmpty ? String(localized: "\(report.done) copied") : parts.joined(separator: " · ")
    }

    /// Says how much of a copy was done: copied, skipped and left out, each only if there is any; empty for none.
    static func transferReportDone(_ report: TransferQueue.Report) -> String {
        var parts: [String] = []
        if report.done > 0 {
            parts.append(String(localized: "\(report.done) copied."))
        }
        if report.skipped > 0 {
            parts.append(String(localized: "\(report.skipped) left as they were."))
        }
        if report.omitted > 0 {
            parts.append(String(localized: "\(report.omitted) left out (.DS_Store and ._ files of macOS)."))
        }
        return parts.joined(separator: " ")
    }

    // MARK: Files of the server open for editing

    /// Says why the folder of the copies of files being edited cannot be used, and so files of the server do not open.
    static func editingProblem(_ error: ServerCatalog.EditingError) -> String {
        switch error {
        case .isLink:
            String(localized: "The folder for their copies, Editing.noindex, is a symbolic link.")
        case .notFolder:
            String(localized: "Something that is not a folder has the name of the folder for their copies, Editing.noindex.")
        case .notPrivate:
            String(localized: "The folder for their copies, Editing.noindex, can be opened by other users of this Mac.")
        case .notOwned:
            String(localized: "The folder for their copies, Editing.noindex, belongs to another user.")
        case .cannotCreate(let code):
            String(localized: "The folder for their copies could not be made or opened: \(String(cString: strerror(code))).")
        }
    }

    /// Says where a file open for editing stands, and why its changes wait when they do.
    static func openFileState(_ state: OpenFiles.State) -> String {
        switch state {
        case .downloading:
            String(localized: "Downloading…")
        case .open(let uploaded?) where Calendar.current.isDateInToday(uploaded):
            String(localized: "Uploaded at \(uploaded.formatted(date: .omitted, time: .shortened))")
        case .open(let uploaded?):
            String(localized: "Uploaded on \(uploaded.formatted(date: .abbreviated, time: .shortened))")
        case .open(nil):
            String(localized: "Up to date")
        case .saving:
            String(localized: "Saving…")
        case .uploading:
            String(localized: "Uploading…")
        case .unsent(.uploadOff):
            String(localized: "Changes not uploaded: Upload on Save is off")
        case .unsent(.offline):
            String(localized: "Changes not uploaded: not connected")
        case .unsent(.otherServer):
            String(localized: "Changes not uploaded: connected to another server")
        case .unsent(.waitingAnswer):
            String(localized: "Changes not uploaded: waiting for your answer")
        case .unsent(.fromBefore):
            String(localized: "Changes not uploaded, from before")
        case .unsent(.failed(let failure)):
            String(localized: "Could not upload: \(operationFailure(failure))")
        case .missing:
            String(localized: "Its copy has no file: it was moved or deleted")
        }
    }

    /// Says why a file of the server does not open.
    static func openRefusal(_ refusal: OpenRule.Refusal) -> String {
        switch refusal {
        case .notRegularFile:
            String(localized: "It is not a regular file.")
        case .name(.suspiciousName):
            String(localized: "Its name has characters that do not show as what they are.")
        case .name:
            String(localized: "Its name cannot be used on this Mac.")
        case .notText:
            String(localized: "It is not text, so it does not open in the editor.")
        }
    }

    /// Says what a row is.
    static func kind(of item: FileItem) -> String {
        switch item.kind {
        case .directory:
            String(localized: "Folder")
        case .file:
            String(localized: "File")
        case .link:
            String(localized: "Symbolic link")
        case .other:
            String(localized: "Device, pipe or socket")
        case .unknown:
            String(localized: "Unknown kind")
        }
    }

    /// Says why a row is marked, followed by the bytes of its name.
    static func warning(for item: FileItem) -> String? {
        guard !item.warnings.isEmpty else {
            return nil
        }
        var lines: [String] = []
        if item.warnings.contains(.suspiciousCharacters) {
            lines.append(String(localized: "This name has characters that do not show as what they are."))
        }
        if item.warnings.contains(.looksLikeAnother) {
            lines.append(String(localized: "This name looks the same as another one in this folder."))
        }
        lines.append(String(localized: "Bytes: \(item.hexName)"))
        return lines.joined(separator: "\n")
    }
}
