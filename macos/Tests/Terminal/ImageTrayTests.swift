import AppKit
import Foundation
import Testing
@testable import Ghostty

struct ImageTrayTests {
    private func pasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: .init("com.mitchellh.ghostty.tests.\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("image-tray-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func pngData() throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    private func keyDown(keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: keyCode))
    }

    @Test func acceptsOnlyTheFormatsAssistantsTake() {
        for name in ["a.png", "b.JPG", "c.jpeg", "d.gif", "e.webp"] {
            #expect(ImageTray.isImage(URL(fileURLWithPath: "/tmp/\(name)")), "\(name)")
        }
        for name in ["a.heic", "b.svg", "c.txt", "d"] {
            #expect(!ImageTray.isImage(URL(fileURLWithPath: "/tmp/\(name)")), "\(name)")
        }
        #expect(!ImageTray.isImage(URL(string: "https://example.com/a.png")!))
    }

    @Test func dropSplitsImagesFromOtherFilesAndText() {
        let pb = pasteboard()
        pb.writeObjects([
            URL(fileURLWithPath: "/tmp/shot one.png") as NSURL,
            URL(fileURLWithPath: "/tmp/notes file.txt") as NSURL,
        ])
        let drop = ImageTray.split(pb)
        #expect(drop.images == [URL(fileURLWithPath: "/tmp/shot one.png")])
        #expect(drop.rest == ["/tmp/notes\\ file.txt"])

        let text = pasteboard()
        text.setString("hello", forType: .string)
        let textDrop = ImageTray.split(text)
        #expect(textDrop.images.isEmpty)
        #expect(textDrop.rest == ["hello"])
    }

    @Test func clipboardWithOnlyAPictureIsTaken() throws {
        let pb = pasteboard()
        let png = try pngData()
        pb.setData(png, forType: .png)
        #expect(ImageTray.clipboardImage(on: pb) == .data(png))
    }

    @Test func clipboardTiffIsConvertedToPNG() throws {
        let pb = pasteboard()
        let image = try #require(NSImage(data: try pngData()))
        pb.setData(image.tiffRepresentation, forType: .tiff)
        guard case .data(let data) = ImageTray.clipboardImage(on: pb) else {
            Issue.record("expected picture data")
            return
        }
        #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    @Test func clipboardTextWinsOverAPicture() throws {
        let pb = pasteboard()
        let item = NSPasteboardItem()
        item.setString("caption", forType: .string)
        item.setData(try pngData(), forType: .png)
        pb.writeObjects([item])
        #expect(ImageTray.clipboardImage(on: pb) == nil)
    }

    @Test func clipboardFilesAreTakenOnlyWhenAllAreImages() {
        let images = pasteboard()
        let urls = [URL(fileURLWithPath: "/tmp/a.png"), URL(fileURLWithPath: "/tmp/b.jpg")]
        images.writeObjects(urls.map { $0 as NSURL })
        #expect(ImageTray.clipboardImage(on: images) == .files(urls))

        let mixed = pasteboard()
        mixed.writeObjects([URL(fileURLWithPath: "/tmp/a.png") as NSURL, URL(fileURLWithPath: "/tmp/b.txt") as NSURL])
        #expect(ImageTray.clipboardImage(on: mixed) == nil)

        #expect(ImageTray.clipboardImage(on: pasteboard()) == nil)
    }

    @Test func savesPicturesIntoTheDirectory() throws {
        let dir = try tempDirectory()
        let png = try pngData()
        let url = try ImageTray.save(png: png, in: dir)
        #expect(url.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        #expect(url.pathExtension == "png")
        #expect(try Data(contentsOf: url) == png)
        #expect(try ImageTray.save(png: png, in: dir) != url)
    }

    @Test func cleanCacheRemovesOnlyOldFiles() throws {
        let dir = try tempDirectory()
        let now = Date()
        let old = dir.appendingPathComponent("old.png")
        let fresh = dir.appendingPathComponent("fresh.png")
        try Data([1]).write(to: old)
        try Data([2]).write(to: fresh)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-2 * 24 * 60 * 60)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: fresh.path)

        ImageTray.cleanCache(in: dir, now: now)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))

        // A missing directory is not an error.
        ImageTray.cleanCache(in: dir.appendingPathComponent("missing"), now: now)
    }

    @Test func pasteTextEscapesPathsAndJoinsThem() {
        let urls = [URL(fileURLWithPath: "/tmp/img dir/red one.png"), URL(fileURLWithPath: "/tmp/blue.png")]
        #expect(ImageTray.pasteText(for: urls) == "/tmp/img\\ dir/red\\ one.png /tmp/blue.png")
    }

    @Test func countsPlaceholders() {
        #expect(ImageTray.placeholderCount(in: "") == 0)
        #expect(ImageTray.placeholderCount(in: "❯ look [Image #1] and [Image #2]") == 2)
        #expect(ImageTray.placeholderCount(in: "[Image #3]\n> [Image #4][Image #5]") == 3)
    }

    private func agyScreen(above: [String] = [], attached: String?, prompt: String = ">") -> String {
        let rule = String(repeating: "─", count: 80)
        var listLines = above
        if let attached { listLines.append("  ▸ 📎 \(attached)  (ctrl+o to expand)") }
        listLines += [rule, prompt, rule, "? for shortcuts            auto · Gemini 4 Hydrogen · high"]
        return listLines.joined(separator: "\n")
    }

    @Test func countsAgyAttachmentsAboveItsPrompt() {
        #expect(ImageTray.agyAttachmentCount(in: "") == 0)
        #expect(ImageTray.agyAttachmentCount(in: agyScreen(attached: nil)) == 0)
        #expect(ImageTray.agyAttachmentCount(in: agyScreen(
            attached: "1 media attached (file, 9 KB, image/png)")) == 1)
        #expect(ImageTray.agyAttachmentCount(in: agyScreen(attached: "2 media attached")) == 2)
        #expect(ImageTray.agyAttachmentCount(in: agyScreen(
            attached: "3 media attached", prompt: "> line one\n  line two")) == 3)
    }

    @Test func agyCountsAWrappedAttachmentLine() {
        // agy wrapped the rest of the line onto the next one, right above the box.
        let wrapped = agyScreen(
            above: ["", "  ▸ 📎 3 media attached (file, 9 KB,", "  image/png)  (ctrl+o to expand)"],
            attached: nil)
        #expect(ImageTray.agyAttachmentCount(in: wrapped) == 3)
    }

    @Test func agyIgnoresARuleTypedIntoThePrompt() {
        let listTyped = ["> notes", "  " + String(repeating: "-", count: 30), "  " + String(repeating: "─", count: 30), "  end"]
        let typed = listTyped.joined(separator: "\n")
        #expect(ImageTray.agyAttachmentCount(in: agyScreen(attached: "2 media attached", prompt: typed)) == 2)
    }

    @Test func agyIgnoresAttachmentsLeftByEarlierRuns() {
        let rule = String(repeating: "─", count: 80)
        // An earlier agy quit with images held, then a message with one image was sent.
        let earlier = [
            "  ▸ 📎 2 media attached  (ctrl+o to expand)", rule,
            "> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)",
            "→ ghostty git:(mod/background-video) × agy",
            "> ok", "  ▸ 📎 1 image(s) (9 KB)  (ctrl+o to expand)",
            "", "  If you're switching over here to work on the ghostty repository instead, let me know!", "",
        ]
        #expect(ImageTray.agyAttachmentCount(in: agyScreen(above: earlier, attached: nil)) == 0)
        #expect(ImageTray.agyAttachmentCount(in: agyScreen(
            above: earlier, attached: "1 media attached (file, 45 KB, image/png)")) == 1)
    }

    @Test func eachAssistantCountsItsOwnWay() {
        let codex = "› [Image #1] [Image #2]\n\n  GPT-6.1-Sol medium · ~/Documents/self-project/ghostty"
        #expect(ImageTray.Assistant.claude.imageCount(in: codex) == 2)
        #expect(ImageTray.Assistant.codex.imageCount(in: codex) == 2)
        #expect(ImageTray.Assistant.agy.imageCount(in: codex) == 0)
        #expect(ImageTray.Assistant.agy.imageCount(in: agyScreen(attached: "2 media attached")) == 2)
    }

    @Test func onlyPlainReturnSends() throws {
        #expect(ImageTray.isPlainReturn(try keyDown(keyCode: 36)))
        #expect(ImageTray.isPlainReturn(try keyDown(keyCode: 76)))
        #expect(!ImageTray.isPlainReturn(try keyDown(keyCode: 36, modifiers: .shift)))
        #expect(!ImageTray.isPlainReturn(try keyDown(keyCode: 36, modifiers: .option)))
        #expect(!ImageTray.isPlainReturn(try keyDown(keyCode: 36, modifiers: .command)))
        #expect(!ImageTray.isPlainReturn(try keyDown(keyCode: 0)))
    }

    @Test func trayAddsRemovesAndEmptiesAfterSending() {
        let tray = ImageTray()
        tray.add([URL(fileURLWithPath: "/tmp/a.png"), URL(fileURLWithPath: "/tmp/b.png")])
        #expect(tray.listItems.count == 2)

        tray.remove(tray.listItems[0])
        #expect(tray.listItems.map(\.url) == [URL(fileURLWithPath: "/tmp/b.png")])

        #expect(tray.beginSending() == [URL(fileURLWithPath: "/tmp/b.png")])
        #expect(tray.isSending)
        tray.finishSending(notice: "late")
        #expect(!tray.isSending)
        #expect(tray.isEmpty)
        #expect(tray.notice == "late")
    }

    @Test func imagesAddedWhileSendingStayInTheTray() {
        let tray = ImageTray()
        tray.add([URL(fileURLWithPath: "/tmp/a.png")])
        #expect(tray.beginSending() == [URL(fileURLWithPath: "/tmp/a.png")])
        tray.add([URL(fileURLWithPath: "/tmp/late.png")])
        tray.finishSending()
        #expect(tray.listItems.map(\.url) == [URL(fileURLWithPath: "/tmp/late.png")])
    }

    @Test func enterWhileSendingIsSwallowed() {
        let tray = ImageTray()
        #expect(tray.returnAction(isPlainReturn: true, active: true) == .pass)

        tray.add([URL(fileURLWithPath: "/tmp/a.png")])
        #expect(tray.returnAction(isPlainReturn: true, active: true) == .send)
        #expect(tray.returnAction(isPlainReturn: true, active: false) == .pass)
        #expect(tray.returnAction(isPlainReturn: false, active: true) == .pass)

        _ = tray.beginSending()
        // A second enter, or key repeat, before the images show up.
        #expect(tray.returnAction(isPlainReturn: true, active: false) == .swallow)
        #expect(tray.returnAction(isPlainReturn: false, active: false) == .pass)

        tray.finishSending()
        #expect(tray.returnAction(isPlainReturn: true, active: true) == .pass)
    }
}
