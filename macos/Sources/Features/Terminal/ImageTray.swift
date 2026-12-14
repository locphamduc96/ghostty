import AppKit
import GhosttyKit
import ImageIO
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

/// Images held back from a coding assistant until enter is pressed, one tray
/// per terminal, see `image-tray` in the config. The assistant only ever sees
/// the images that are left in the tray when the message is sent.
final class ImageTray: NSObject, ObservableObject {
    struct Item: Identifiable {
        let id = UUID()
        let url: URL
        let thumbnail: NSImage?
    }

    @Published private(set) var listItems: [Item] = []

    /// A short message shown where the tray is, e.g. after sending timed out.
    @Published private(set) var notice: String?

    /// True from pasting the images until the enter is sent or given up on.
    @Published private(set) var isSending = false

    /// The items pasted by the send in progress.
    private var sendingIDs = Set<UUID>()

    /// Set while the tray, not something else, drives the Quick Look panel.
    var isPreviewing = false
    var previewIndex = 0

    private var noticeTimer: Timer?

    var isEmpty: Bool { listItems.isEmpty }

    func add(_ urls: [URL]) {
        listItems += urls.map { Item(url: $0, thumbnail: Self.thumbnail(for: $0)) }
        clearNotice()
    }

    func remove(_ item: Item) {
        listItems.removeAll { $0.id == item.id }
        reloadPreview()
    }

    func removeAll() {
        listItems = []
        reloadPreview()
    }

    /// Starts a send of every item in the tray and returns their files.
    func beginSending() -> [URL] {
        isSending = true
        sendingIDs = Set(listItems.map(\.id))
        clearNotice()
        return listItems.map(\.url)
    }

    /// The pasted images now belong to the assistant either way, so they leave
    /// the tray: keeping them would paste them a second time on the next enter.
    /// Images added while waiting were not pasted and stay.
    func finishSending(notice: String? = nil) {
        isSending = false
        listItems.removeAll { sendingIDs.contains($0.id) }
        sendingIDs = []
        reloadPreview()
        if let notice { show(notice) }
    }

    enum ReturnAction: Equatable {
        /// The key goes to the terminal as usual.
        case pass
        /// The key is dropped: a send is already waiting for the assistant,
        /// and another enter would send the message without the images.
        case swallow
        case send
    }

    func returnAction(isPlainReturn: Bool, active: Bool) -> ReturnAction {
        guard isPlainReturn else { return .pass }
        if isSending { return .swallow }
        return !isEmpty && active ? .send : .pass
    }

    private func show(_ message: String) {
        notice = message
        noticeTimer?.invalidate()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in
            self?.notice = nil
        }
    }

    private func clearNotice() {
        noticeTimer?.invalidate()
        noticeTimer = nil
        notice = nil
    }

    private func reloadPreview() {
        guard isPreviewing, QLPreviewPanel.sharedPreviewPanelExists() else { return }
        let panel = QLPreviewPanel.shared()
        if listItems.isEmpty {
            panel?.orderOut(nil)
        } else {
            panel?.reloadData()
        }
    }
}

// MARK: Files

extension ImageTray {
    /// The formats the assistants accept. Other images are pasted as a path,
    /// as before, since the assistant would not turn them into an image.
    static let imageTypes: [UTType] = [.png, .jpeg, .gif, .webP]

    /// How long to wait for the assistant to show the pasted images before
    /// giving up on sending the enter.
    static let sendTimeout: TimeInterval = 2

    /// The text the assistant shows for each image it has taken.
    static let placeholder = "[Image #"

    static var cacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty")
            .appendingPathComponent("image-tray")
    }

    static func isImage(_ url: URL) -> Bool {
        guard url.isFileURL,
              let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return imageTypes.contains { type.conforms(to: $0) }
    }

    /// Splits a drop into the image files that go to the tray and the text,
    /// such as other paths, that is still pasted.
    static func split(_ pasteboard: NSPasteboard) -> (images: [URL], rest: [String]) {
        var images: [URL] = []
        var rest: [String] = []
        for item in pasteboard.pasteboardItems ?? [] {
            if let plist = item.propertyList(forType: .fileURL),
               let url = NSURL(pasteboardPropertyList: plist, ofType: .fileURL) as URL?,
               url.isFileURL {
                if isImage(url) {
                    images.append(url)
                } else {
                    rest.append(Ghostty.Shell.escape(url.path))
                }
            } else if let string = item.string(forType: .string) {
                rest.append(string)
            }
        }
        return (images, rest)
    }

    enum ClipboardImage: Equatable {
        /// Image files copied in Finder.
        case files([URL])
        /// A picture with no file, such as a screenshot, as PNG.
        case data(Data)
    }

    /// The images a paste would hand to the tray. Text wins: a clipboard with
    /// any text or with a file that is not an image is pasted as before.
    static func clipboardImage(on pasteboard: NSPasteboard) -> ClipboardImage? {
        let items = pasteboard.pasteboardItems ?? []
        guard !items.isEmpty else { return nil }

        let urls = items.compactMap { item -> URL? in
            guard let plist = item.propertyList(forType: .fileURL) else { return nil }
            return NSURL(pasteboardPropertyList: plist, ofType: .fileURL) as URL?
        }
        if !urls.isEmpty {
            guard urls.count == items.count, urls.allSatisfy(isImage) else { return nil }
            return .files(urls)
        }

        guard pasteboard.string(forType: .string) == nil else { return nil }
        if let png = pasteboard.data(forType: .png) {
            return .data(png)
        }
        if let tiff = pasteboard.data(forType: .tiff),
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            return .data(png)
        }
        return nil
    }

    /// Writes a pasted picture to the cache so it can be handed over as a path.
    static func save(png: Data, in directory: URL = cacheDirectory, now: Date = Date()) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let url = directory.appendingPathComponent("pasted-\(formatter.string(from: now))-\(suffix).png")
        try png.write(to: url)
        return url
    }

    /// Removes pasted pictures older than `maxAge`. They are not removed right
    /// after sending because the assistant may read the file later.
    static func cleanCache(
        in directory: URL = cacheDirectory,
        maxAge: TimeInterval = 24 * 60 * 60,
        now: Date = Date()
    ) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for url in urls {
            guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate,
                  now.timeIntervalSince(date) > maxAge else { continue }
            try? fm.removeItem(at: url)
        }
    }

    static func pasteText(for urls: [URL]) -> String {
        urls.map { Ghostty.Shell.escape($0.path) }.joined(separator: " ")
    }

    static func placeholderCount(in text: String) -> Int {
        text.components(separatedBy: placeholder).count - 1
    }

    /// agy shows no placeholder in its prompt. It lists the images it holds on
    /// the line above its prompt box, "📎 2 media attached (ctrl+o to expand)",
    /// and the box is two rules with the prompt between them. Only that line
    /// counts: one left on the screen by an earlier run of agy would otherwise
    /// be read.
    static func agyAttachmentCount(in text: String) -> Int {
        let listLines = text.components(separatedBy: "\n")
        // The top of the box is the last rule followed by the `>` prompt. A
        // rule typed into the prompt is followed by more of the prompt.
        guard let top = listLines.indices.last(where: { index in
            index + 1 < listLines.count && isRule(listLines[index])
                && listLines[index + 1].trimmingCharacters(in: .whitespaces).hasPrefix(">")
        }) else { return 0 }
        // In a narrow terminal agy wraps the line itself, so look at the few
        // lines right above the box, up to a blank one.
        let listAbove = listLines[..<top].reversed()
            .prefix { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .prefix(3)
        for line in listAbove {
            guard let range = line.range(of: " media attached") else { continue }
            return line[..<range.lowerBound].split(separator: " ").last.flatMap { Int($0) } ?? 0
        }
        return 0
    }

    /// A line drawn across the terminal with one repeated symbol.
    private static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 20, let first = trimmed.first,
              !first.isLetter, !first.isNumber else { return false }
        return trimmed.allSatisfy { $0 == first }
    }

    /// Enter without modifiers: shift+enter and the like add a new line in
    /// the assistant instead of sending.
    static func isPlainReturn(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == 36 || event.keyCode == 76 else { return false }
        return event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command])
    }

    private static func thumbnail(for url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: image, size: .zero)
    }
}

// MARK: Assistants

extension ImageTray {
    /// The coding assistants the tray works with, by a name their process
    /// answers to.
    enum Assistant: String, CaseIterable {
        case claude
        case codex
        case agy

        /// How many images the assistant shows as taken in `text`, the rows
        /// where it draws its prompt.
        func imageCount(in text: String) -> Int {
            switch self {
            case .claude, .codex: ImageTray.placeholderCount(in: text)
            case .agy: ImageTray.agyAttachmentCount(in: text)
            }
        }
    }
}

// MARK: Quick Look

extension ImageTray: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        listItems.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        listItems[index].url as NSURL
    }
}

// MARK: Surface

extension Ghostty.SurfaceView {
    /// The assistant the tray holds images for. Images go to the tray only
    /// while one runs here.
    var imageTrayAssistant: ImageTray.Assistant? {
        derivedConfig.imageTray ? runningTrayAssistant : nil
    }

    var imageTrayActive: Bool {
        imageTrayAssistant != nil
    }

    /// Takes the images a paste would hand over. Returns false when the paste
    /// should go ahead as usual.
    func takeClipboardImages(from pasteboard: NSPasteboard) -> Bool {
        guard imageTrayActive, let image = ImageTray.clipboardImage(on: pasteboard) else { return false }
        switch image {
        case .files(let urls):
            imageTray.add(urls)
        case .data(let png):
            guard let url = try? ImageTray.save(png: png) else { return false }
            imageTray.add([url])
        }
        return true
    }

    /// Takes the image files of a drop and pastes the rest. Returns false when
    /// the drop should go ahead as usual.
    func takeDroppedImages(from pasteboard: NSPasteboard) -> Bool {
        guard imageTrayActive else { return false }
        let drop = ImageTray.split(pasteboard)
        guard !drop.images.isEmpty else { return false }
        imageTray.add(drop.images)
        if !drop.rest.isEmpty {
            surfaceModel?.pasteText(drop.rest.joined(separator: " "))
        }
        return true
    }

    /// Sends the tray along with an enter: pastes the images, waits for the
    /// assistant to show a placeholder for each, then sends the enter. The
    /// assistant takes a pasted path a moment later, so an enter sent right
    /// away would send the message without the images.
    func sendImageTray(on event: NSEvent) -> Bool {
        let isPlainReturn = ImageTray.isPlainReturn(event)
        // Only look up the foreground process when the answer matters.
        let assistant = isPlainReturn && !imageTray.isEmpty && !imageTray.isSending ? imageTrayAssistant : nil
        switch imageTray.returnAction(isPlainReturn: isPlainReturn, active: assistant != nil) {
        case .pass: return false
        case .swallow: return true
        case .send: break
        }
        guard let surfaceModel, let assistant else { return false }

        let before = assistant.imageCount(in: readActiveText())
        let urls = imageTray.beginSending()
        let target = before + urls.count
        surfaceModel.pasteText(ImageTray.pasteText(for: urls))
        waitForImagePlaceholders(target, of: assistant, until: Date().addingTimeInterval(ImageTray.sendTimeout))
        return true
    }

    private func waitForImagePlaceholders(_ target: Int, of assistant: ImageTray.Assistant, until deadline: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            if assistant.imageCount(in: self.readActiveText()) >= target {
                self.imageTray.finishSending()
                self.surfaceModel?.sendKeyEvent(.init(key: .enter, action: .press, text: "\r", unshiftedCodepoint: 13))
                self.surfaceModel?.sendKeyEvent(.init(key: .enter, action: .release, unshiftedCodepoint: 13))
            } else if Date() >= deadline {
                self.imageTray.finishSending(
                    notice: "The images were pasted but did not show up in time. Check the prompt, then press Enter.")
            } else {
                self.waitForImagePlaceholders(target, of: assistant, until: deadline)
            }
        }
    }

    /// The rows at the bottom of the terminal, where the assistant draws its
    /// prompt. Unlike the viewport this does not move while scrolled back, so
    /// counts taken before and after the paste, which scrolls, compare.
    private func readActiveText() -> String {
        guard let surface else { return "" }
        var text = ghostty_text_s()
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: GHOSTTY_POINT_ACTIVE,
                coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                x: 0,
                y: 0),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_ACTIVE,
                coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                x: 0,
                y: 0),
            rectangle: false)
        guard ghostty_surface_read_text(surface, sel, &text) else { return "" }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text)
    }

    func previewImageTray(at index: Int) {
        guard imageTray.listItems.indices.contains(index) else { return }
        imageTray.previewIndex = index
        imageTray.isPreviewing = true
        window?.makeFirstResponder(self)
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible {
            panel.reloadData()
            panel.currentPreviewItemIndex = index
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        imageTray.isPreviewing
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = imageTray
        panel.delegate = imageTray
        panel.currentPreviewItemIndex = imageTray.previewIndex
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        imageTray.isPreviewing = false
    }
}

// MARK: View

/// A column of thumbnails along the right edge of a terminal, kept above the
/// rows an assistant uses at the bottom for its prompt and status lines.
struct ImageTrayView: View {
    @ObservedObject var tray: ImageTray
    /// The space left free at the bottom, so the column clears the prompt.
    let bottomInset: CGFloat
    let onPreview: (Int) -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let notice = tray.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .frame(maxWidth: 260, alignment: .trailing)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }

            if !tray.isEmpty {
                VStack(spacing: 8) {
                    ForEach(Array(tray.listItems.enumerated()), id: \.element.id) { index, item in
                        thumbnail(item, index: index)
                    }

                    if tray.isSending {
                        ProgressView().controlSize(.small)
                    } else {
                        VStack(spacing: 2) {
                            Text("↩ sends")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Button("Clear") { tray.removeAll() }
                                .buttonStyle(.link)
                                .font(.system(size: 11))
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(.trailing, 8)
        .padding(.bottom, bottomInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .animation(.easeOut(duration: 0.15), value: tray.listItems.map(\.id))
    }

    private func thumbnail(_ item: ImageTray.Item, index: Int) -> some View {
        Button {
            onPreview(index)
        } label: {
            Group {
                if let image = item.thumbnail {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(item.url.lastPathComponent)
        .overlay(alignment: .topTrailing) {
            Button {
                tray.remove(item)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.7))
                    .font(.system(size: 15))
            }
            .buttonStyle(.plain)
            .offset(x: 5, y: -5)
            .disabled(tray.isSending)
        }
    }
}
