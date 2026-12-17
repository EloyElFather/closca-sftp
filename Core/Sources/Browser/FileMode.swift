// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Reads the POSIX mode of a file: what kind of file it is and who may do what with it.
public enum FileMode {
    private static let typeMask: UInt32 = 0o170000

    /// Returns the kind of file a mode describes; without a mode, or with type bits it does not know, the kind is unknown.
    public static func kind(of mode: UInt32?) -> FileItem.Kind {
        guard let mode else {
            return .unknown
        }
        switch mode & typeMask {
        case 0o040000: return .directory
        case 0o100000: return .file
        case 0o120000: return .link
        case 0o060000, 0o020000, 0o010000, 0o140000: return .other
        default: return .unknown
        }
    }

    /// Writes a mode as `ls -l` does, such as `drwxr-xr-x`; type bits it does not know are shown as `?`.
    public static func symbolic(_ mode: UInt32) -> String {
        let type: Character = switch mode & typeMask {
        case 0o040000: "d"
        case 0o100000: "-"
        case 0o120000: "l"
        case 0o060000: "b"
        case 0o020000: "c"
        case 0o010000: "p"
        case 0o140000: "s"
        default: "?"
        }
        return String(type)
            + triplet(mode >> 6, special: mode & 0o4000 != 0, marks: ("s", "S"))
            + triplet(mode >> 3, special: mode & 0o2000 != 0, marks: ("s", "S"))
            + triplet(mode, special: mode & 0o1000 != 0, marks: ("t", "T"))
    }

    // Writes one group of three permission bits; a special bit takes the place of x, in lower case when x is also set.
    private static func triplet(_ bits: UInt32, special: Bool, marks: (withX: Character, withoutX: Character)) -> String {
        let canRun = bits & 0o1 != 0
        let last: Character = switch (special, canRun) {
        case (true, true): marks.withX
        case (true, false): marks.withoutX
        case (false, true): "x"
        case (false, false): "-"
        }
        return (bits & 0o4 != 0 ? "r" : "-") + (bits & 0o2 != 0 ? "w" : "-") + String(last)
    }
}
