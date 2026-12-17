// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

private let mebibyte: UInt64 = 1_048_576

struct OpenRuleTests {
    static let table: [(String, OpenRule.Viewer)] = [
        ("png", .preview), ("jpg", .preview), ("jpeg", .preview), ("gif", .preview), ("tif", .preview),
        ("tiff", .preview), ("heic", .preview), ("webp", .preview), ("bmp", .preview), ("pdf", .preview),
        ("mp3", .quickTime), ("m4a", .quickTime), ("wav", .quickTime), ("aif", .quickTime), ("aiff", .quickTime),
        ("mp4", .quickTime), ("m4v", .quickTime), ("mov", .quickTime),
    ]

    @Test("Opens each extension of the table with its viewer, in lowercase and in uppercase", arguments: table)
    func opensTheTableWithItsViewer(ext: String, viewer: OpenRule.Viewer) {
        #expect(OpenRule.decide(name: name("foto." + ext), isRegularFile: true) == .view(viewer))
        #expect(OpenRule.decide(name: name("FOTO." + ext.uppercased()), isRegularFile: true) == .view(viewer))
    }

    @Test("Has the table of viewers, no more and no less, with the viewers of the system")
    func hasTheTableOfViewers() {
        #expect(OpenRule.viewers == Dictionary(uniqueKeysWithValues: Self.table))
        #expect(OpenRule.viewers.count == 18)
        #expect(OpenRule.Viewer.preview.appPath == "/System/Applications/Preview.app")
        #expect(OpenRule.Viewer.quickTime.appPath == "/System/Applications/QuickTime Player.app")
    }

    @Test("Takes anything else as a candidate to edit, which its bytes decide", arguments: [
        "nginx.conf", ".env", ".htaccess", "Makefile", "archivo.", "index.html", "logo.svg", "app.ts", "run.sh",
        "x.command", "perfil.mobileconfig", "enlace.webloc", "paquete.pkg", "disco.dmg", "copia.tar.gz",
        "documento.docx", "cancion.ogg", "video.webm",
    ])
    func editsEverythingElse(text: String) {
        #expect(OpenRule.decide(name: name(text), isRegularFile: true) == .edit)
    }

    @Test("Refuses by its name a name that hides its real extension, not by what it looks like")
    func refusesANameThatHidesItsExtension() {
        let hidden = name("foto\u{202E}gnp.sh")

        #expect(OpenRule.pathExtension(of: hidden) == "sh")
        #expect(OpenRule.decide(name: hidden, isRegularFile: true) == .refuse(.name(.suspiciousName)))
    }

    @Test("Looks at the name before the table: a name of the table this Mac does not take is refused")
    func looksAtTheNameBeforeTheTable() {
        let long = name(String(repeating: "a", count: 252) + ".png")
        let broken = FileName([0x62, 0xFF, 0x2E, 0x70, 0x6E, 0x67])!

        #expect(OpenRule.decide(name: long, isRegularFile: true) == .refuse(.name(.notAllowedOnMac)))
        #expect(OpenRule.decide(name: broken, isRegularFile: true) == .refuse(.name(.notAllowedOnMac)))
        #expect(OpenRule.decide(name: name("foto\u{200B}.png"), isRegularFile: true) == .refuse(.name(.suspiciousName)))
    }

    @Test("Refuses what is not a regular file, whatever it is called")
    func refusesWhatIsNotARegularFile() {
        #expect(OpenRule.decide(name: name("x.png"), isRegularFile: false) == .refuse(.notRegularFile))
        #expect(OpenRule.decide(name: name("notes.txt"), isRegularFile: false) == .refuse(.notRegularFile))
        #expect(OpenRule.decide(name: name("e\u{200B}vil"), isRegularFile: false) == .refuse(.notRegularFile))
    }

    @Test("Takes the extension from the bytes after the last dot that is not the first, lowercased and only if ASCII")
    func takesTheExtensionFromTheBytes() {
        #expect(OpenRule.pathExtension(of: name("copia.tar.gz")) == "gz")
        #expect(OpenRule.pathExtension(of: name("FOTO.PNG")) == "png")
        #expect(OpenRule.pathExtension(of: name("Foto.JpEg")) == "jpeg")
        #expect(OpenRule.pathExtension(of: name("archivo.")) == "")
        #expect(OpenRule.pathExtension(of: name(".htaccess")) == nil)
        #expect(OpenRule.pathExtension(of: name("Makefile")) == nil)
        #expect(OpenRule.pathExtension(of: name("a.ñ")) == nil)
        #expect(OpenRule.pathExtension(of: FileName([0x61, 0x2E, 0x80])!) == nil)
    }

    @Test("Edits a name whose extension is not ASCII")
    func editsANameWithAnExtensionThatIsNotASCII() {
        #expect(OpenRule.decide(name: name("a.ñ"), isRegularFile: true) == .edit)
    }

    @Test("Takes as text an empty file and one without a zero byte")
    func takesTextWithoutZeroBytes() {
        #expect(OpenRule.sniffLength == 8_192)
        #expect(OpenRule.isText([]))
        #expect(OpenRule.isText([UInt8](repeating: 0x61, count: 8_192)))
    }

    @Test("Takes as not text a zero byte in the last byte it looks at")
    func findsAZeroInTheLastByteLookedAt() {
        var start = [UInt8](repeating: 0x61, count: 8_192)
        start[8_191] = 0

        #expect(!OpenRule.isText(start))
    }

    @Test("Looks only at the first 8 KiB: a zero byte after them does not count")
    func looksOnlyAtTheFirstPart() {
        var start = [UInt8](repeating: 0x61, count: 8_193)
        start[8_192] = 0

        #expect(OpenRule.isText(start))
        #expect(OpenRule.isText([UInt8](repeating: 0x61, count: 100 * 1_024)))
    }

    @Test("Takes text in UTF-16 as not text: it has zero bytes")
    func takesUTF16AsNotText() {
        let utf16: [UInt8] = [0xFF, 0xFE] + "hola".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }

        #expect(!OpenRule.isText(utf16))
    }

    @Test("Asks before opening more than 10 files")
    func asksAboveTenFiles() {
        #expect(OpenRule.askAboveCount == 10)
        #expect(!OpenRule.mustAsk(sizes: []))
        #expect(!OpenRule.mustAsk(sizes: Array(repeating: 1_024, count: 10)))
        #expect(OpenRule.mustAsk(sizes: Array(repeating: 1_024, count: 11)))
    }

    @Test("Asks before opening more than 100 MiB, counted in all")
    func asksAboveAHundredMebibytes() {
        #expect(OpenRule.askAboveBytes == 100 * mebibyte)
        #expect(!OpenRule.mustAsk(sizes: [100 * mebibyte]))
        #expect(OpenRule.mustAsk(sizes: [100 * mebibyte + 1]))
        #expect(OpenRule.mustAsk(sizes: [60 * mebibyte, 41 * mebibyte]))
        #expect(!OpenRule.mustAsk(sizes: [60 * mebibyte, 40 * mebibyte]))
    }

    @Test("Asks when a size is not known")
    func asksWhenASizeIsNotKnown() {
        #expect(OpenRule.mustAsk(sizes: [1, nil]))
        #expect(OpenRule.mustAsk(sizes: [nil]))
    }

    @Test("Asks, without overflowing, when the sizes a server gives add up past what 64 bits hold")
    func asksWhenTheSizesOverflow() {
        #expect(OpenRule.mustAsk(sizes: [1, UInt64.max]))
        #expect(OpenRule.mustAsk(sizes: [UInt64.max, 1]))
        #expect(OpenRule.mustAsk(sizes: [UInt64.max]))
    }
}
