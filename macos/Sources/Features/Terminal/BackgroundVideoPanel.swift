import AppKit
import GhosttyKit
import SwiftUI
import UniformTypeIdentifiers

/// What the Background Video panel sets, kept in its own config file. It is
/// loaded after every other config file so the panel always wins over the
/// same options set elsewhere.
enum BackgroundVideoSettings {
    struct Values {
        /// `nil` writes an empty value, which turns the video off even if
        /// another config file sets one.
        var source: String?
        var opacity: Double
        var blur: Double
        var volume: Double
        var playInBackground: Bool
        var maxFps: Int
        /// `nil` leaves the option out of the config so it keeps following
        /// `background-video`.
        var cellOpacity: Double?
        var cellRounded: Bool?
        var showControls: Bool
    }

    static var configURL: URL {
        let configHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
            .map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return configHome.appendingPathComponent("ghostty/background-video.conf")
    }

    static func load(into config: ghostty_config_t) {
        let path = configURL.path
        guard FileManager.default.fileExists(atPath: path) else { return }
        ghostty_config_load_file(config, path)
    }

    /// The config file to write for `values`. An unset cell option is left
    /// out entirely rather than written at its resolved value, so it keeps
    /// following `background-video` instead of being frozen at whatever the
    /// video state happened to be when the panel read it.
    static func configText(_ values: Values) -> String {
        let source = values.source?.components(separatedBy: .newlines).joined() ?? ""
        var lines = [
            "# Written by View > Background Video… in Ghostty. Loaded after all",
            "# other config files, so it overrides these options set elsewhere.",
            "background-video = \(source)",
            "background-video-opacity = \(String(format: "%.2f", values.opacity))",
            "background-video-blur = \(String(format: "%.1f", values.blur))",
            "background-video-volume = \(String(format: "%.2f", values.volume))",
            "background-video-play-in-background = \(values.playInBackground)",
            "background-video-max-fps = \(values.maxFps)",
        ]
        if let cellOpacity = values.cellOpacity {
            lines.append("cell-background-opacity = \(String(format: "%.2f", cellOpacity))")
        }
        if let cellRounded = values.cellRounded {
            lines.append("cell-background-rounded = \(cellRounded)")
        }
        lines.append("background-video-controls = \(values.showControls)")
        return lines.joined(separator: "\n") + "\n"
    }

    static func save(_ values: Values) throws {
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try configText(values).write(to: configURL, atomically: true, encoding: .utf8)
    }
}

/// View > Background Video… (Cmd+Shift+B): a floating panel to pick the
/// video and tune it while watching the terminal.
final class BackgroundVideoPanel: NSObject, NSMenuItemValidation {
    static let shared = BackgroundVideoPanel()

    /// Shared with the control bar in the windows, so a volume change made
    /// there is saved and shown here.
    let model = BackgroundVideoPanelModel()
    private var panel: NSPanel?

    static func installMenuItem(in menu: NSMenu?) {
        guard let menu else { return }
        let item = NSMenuItem(
            title: "Background Video…",
            action: #selector(show(_:)),
            keyEquivalent: "b")
        item.keyEquivalentModifierMask = [.command, .shift]
        item.target = shared

        // Pausing is something to do while working, so it also gets a menu
        // item with a shortcut, not only the button in the panel.
        let pauseItem = NSMenuItem(
            title: "Pause Background Video",
            action: #selector(togglePause(_:)),
            keyEquivalent: "b")
        pauseItem.keyEquivalentModifierMask = [.command, .option]
        pauseItem.target = shared

        menu.addItem(.separator())
        menu.addItem(item)
        menu.addItem(pauseItem)
    }

    @objc func togglePause(_ sender: Any?) {
        model.togglePause()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(togglePause(_:)) else { return true }
        let player = BackgroundVideoPlayer.shared
        menuItem.title = player.isPaused ? "Resume Background Video" : "Pause Background Video"
        return player.source != nil
    }

    @objc func show(_ sender: Any?) {
        loadModelIfIdle()
        reveal()
    }

    /// Fills the model from `config`, or the app's current config, unless the
    /// panel is open and showing values of its own, or one of them is still
    /// waiting to be saved, or the volume slider of a control bar is held.
    ///
    /// Anything other than the panel that changes the model must call this
    /// first, and the model must follow every config change. The model only
    /// has its defaults until it is loaded, and every save writes all of its
    /// values, so a volume change from the control bar would otherwise
    /// overwrite the dim, blur and the rest of the user's settings with those
    /// defaults, or with the values from before a reload.
    ///
    /// A pending save is not enough to skip a load during a drag: the save
    /// goes out 0.3 s after the last step, and the reload it causes arrives
    /// while the thumb may still be held, which would reset the slider under
    /// the pointer. Hence the explicit `isVolumeSliderHeld`.
    func loadModelIfIdle(from config: Ghostty.Config? = nil) {
        guard panel?.isVisible != true, !model.hasPendingSave, !model.isVolumeSliderHeld,
              let config = config ?? (NSApp.delegate as? AppDelegate)?.ghostty.config else { return }
        model.reset(from: config)
    }

    /// Brings the panel forward without reloading its values, e.g. to show
    /// an error for the video that was just picked.
    func reveal() {
        let panel = self.panel ?? makePanel()
        panel.makeKeyAndOrderFront(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = BackgroundVideoEditablePanel(
            contentRect: .zero,
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false)
        panel.title = "Background Video"
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(rootView: BackgroundVideoPanelView(model: model))
        panel.center()
        self.panel = panel
        return panel
    }
}

final class BackgroundVideoPanelModel: ObservableObject {
    @Published var link = ""
    @Published var error: String?

    @Published var opacity = 0.3 {
        didSet { tuningDidChange() }
    }

    @Published var blur = 2.0 {
        didSet { tuningDidChange() }
    }

    @Published var volume = 0.0 {
        didSet { tuningDidChange() }
    }

    @Published var playInBackground = false {
        didSet { tuningDidChange() }
    }

    /// 30 or 60, the choices the panel offers.
    @Published var maxFps = 60 {
        didSet { tuningDidChange() }
    }

    /// The boxes that programs such as Claude Code paint with a background
    /// color. The renderer draws them, so they follow the saved config.
    /// These two show the value the renderer resolves while they are unset,
    /// so the sliders have something to display, and `cellOpacitySet` /
    /// `cellRoundedSet` tell whether that is a real setting or just the
    /// default being echoed back. Only a touched one is saved.
    @Published var cellOpacity = 0.5 {
        didSet {
            if !isResetting { cellOpacitySet = true }
            tuningDidChange()
        }
    }

    @Published var cellRounded = true {
        didSet {
            if !isResetting { cellRoundedSet = true }
            tuningDidChange()
        }
    }

    private var cellOpacitySet = false
    private var cellRoundedSet = false

    /// What an unset cell option resolves to, matching `deriveConfig` in the
    /// renderer: translucent, rounded cards over a video, and a plain
    /// terminal without one.
    static func defaultCellOpacity(hasVideo: Bool) -> Double { hasVideo ? 0.5 : 1 }
    static func defaultCellRounded(hasVideo: Bool) -> Bool { hasVideo }

    /// The control bar at the bottom of each window.
    @Published var showControls = true {
        didSet { tuningDidChange() }
    }

    /// The last volume above zero, so the speaker button in the control bar
    /// can bring it back after muting. Not published: nothing displays it.
    var rememberedVolume = 0.0

    /// The saved video, as opposed to `link`, which may still be being typed.
    private var source: String?
    private var pendingSave: DispatchWorkItem?
    private var isResetting = false

    /// A change is waiting for its delayed save, so the model is newer than
    /// the config.
    var hasPendingSave: Bool { pendingSave != nil }

    /// The volume slider of a control bar is being dragged.
    var isVolumeSliderHeld = false

    /// Writing the config and reloading it for every slider tick would be
    /// wasteful, so sliders preview live and save once they settle.
    private static let saveDelay: TimeInterval = 0.3

    func reset(from config: Ghostty.Config) {
        isResetting = true
        defer { isResetting = false }
        source = config.backgroundVideo
        link = source ?? ""
        opacity = config.backgroundVideoOpacity
        blur = config.backgroundVideoBlur
        volume = config.backgroundVideoVolume
        playInBackground = config.backgroundVideoPlayInBackground
        maxFps = config.backgroundVideoMaxFps <= 30 ? 30 : 60
        applyCellSettings(
            opacity: config.cellBackgroundOpacity,
            rounded: config.cellBackgroundRounded,
            hasVideo: source != nil)
        showControls = config.backgroundVideoControls
        error = nil
    }

    func togglePause() {
        let player = BackgroundVideoPlayer.shared
        player.setPaused(!player.isPaused)
    }

    func play() {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        setSource(trimmed.isEmpty ? nil : trimmed)
    }

    func turnOff() {
        setSource(nil)
    }

    func chooseFile() {
        let openPanel = NSOpenPanel()
        openPanel.title = "Choose a Background Video"
        openPanel.allowedContentTypes = [.movie]
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = false
        guard openPanel.runModal() == .OK, let url = openPanel.url else { return }
        link = url.path
        play()
    }

    private func setSource(_ newSource: String?) {
        error = nil
        if let newSource, newSource != BackgroundVideoPlayer.shared.source {
            BackgroundVideoPlayer.shared.onNextFailure(of: newSource) { [weak self] message in
                self?.error = message
                BackgroundVideoPanel.shared.reveal()
            }
        }
        source = newSource
        applyUnsetCellDefaults(hasVideo: newSource != nil)
        save()
    }

    /// Takes the cell options the way the config has them, `nil` meaning
    /// unset, and displays what the renderer resolves for the unset ones
    /// without marking them as set. Kept apart from `reset` so it can be
    /// driven without building a `Ghostty.Config`, which would pull in the
    /// panel's own config file.
    func applyCellSettings(opacity: Double?, rounded: Bool?, hasVideo: Bool) {
        let wasResetting = isResetting
        isResetting = true
        defer { isResetting = wasResetting }
        cellOpacitySet = opacity != nil
        cellRoundedSet = rounded != nil
        cellOpacity = opacity ?? Self.defaultCellOpacity(hasVideo: hasVideo)
        cellRounded = rounded ?? Self.defaultCellRounded(hasVideo: hasVideo)
    }

    /// The sliders show what an unset cell option resolves to, and that
    /// depends on whether a video is set. `loadModelIfIdle` skips the reload
    /// while the panel is open, so turning a video on or off from an open
    /// panel has to recompute those displayed defaults here. An option the
    /// user set is left alone, and `isResetting` keeps this from marking an
    /// unset one as set or from scheduling a save of its own.
    func applyUnsetCellDefaults(hasVideo: Bool) {
        let wasResetting = isResetting
        isResetting = true
        defer { isResetting = wasResetting }
        if !cellOpacitySet { cellOpacity = Self.defaultCellOpacity(hasVideo: hasVideo) }
        if !cellRoundedSet { cellRounded = Self.defaultCellRounded(hasVideo: hasVideo) }
    }

    private func tuningDidChange() {
        guard !isResetting else { return }
        BackgroundVideoPlayer.shared.preview(opacity: opacity, blurRadius: blur)
        BackgroundVideoPlayer.shared.setVolume(volume)
        BackgroundVideoPlayer.shared.setPlaysInBackground(playInBackground)
        BackgroundVideoPlayer.shared.setMaxFps(maxFps)

        pendingSave?.cancel()
        let save = DispatchWorkItem { [weak self] in self?.save() }
        pendingSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDelay, execute: save)
    }

    /// What `save` would write. A cell option the user never touched stays
    /// `nil` here so it is left out of the config and keeps following
    /// `background-video`, rather than being pinned to the default that
    /// happens to be on display.
    var currentValues: BackgroundVideoSettings.Values {
        .init(
            source: source,
            opacity: opacity,
            blur: blur,
            volume: volume,
            playInBackground: playInBackground,
            maxFps: maxFps,
            cellOpacity: cellOpacitySet ? cellOpacity : nil,
            cellRounded: cellRoundedSet ? cellRounded : nil,
            showControls: showControls)
    }

    private func save() {
        pendingSave?.cancel()
        pendingSave = nil
        do {
            try BackgroundVideoSettings.save(currentValues)
        } catch {
            self.error = "Could not save \(BackgroundVideoSettings.configURL.path): \(error.localizedDescription)"
            return
        }
        (NSApp.delegate as? AppDelegate)?.reloadConfig(nil)
    }
}

struct BackgroundVideoPanelView: View {
    @ObservedObject var model: BackgroundVideoPanelModel
    @ObservedObject private var player = BackgroundVideoPlayer.shared
    @ObservedObject private var login = BackgroundVideoLogin.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("YouTube link, video link or file path", text: $model.link)
                .textFieldStyle(.roundedBorder)

            HStack {
                Button("Choose File…") { model.chooseFile() }
                Button {
                    model.togglePause()
                } label: {
                    Label(
                        player.isPaused ? "Resume" : "Pause",
                        systemImage: player.isPaused ? "play.fill" : "pause.fill")
                }
                .disabled(player.source == nil)
                Spacer()
                Button("Turn Off") { model.turnOff() }
                Button("Play") { model.play() }
                    .keyboardShortcut(.defaultAction)
            }

            BackgroundVideoProgressRow(progress: player.progress)

            if let error = model.error {
                Text(error)
                    .font(.callout)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                sliderRow("Dim", value: $model.opacity, in: 0...1, label: percent(model.opacity))
                sliderRow("Blur", value: $model.blur, in: 0...20, label: String(format: "%.1f", model.blur))
                sliderRow(
                    "Volume",
                    value: $model.volume,
                    in: 0...1,
                    label: model.volume > 0 ? percent(model.volume) : "Off")
                sliderRow("Boxes", value: $model.cellOpacity, in: 0...1, label: percent(model.cellOpacity))
                    .help("How opaque the boxes that programs such as Claude Code paint with a background color are.")
                GridRow {
                    Text("Frame rate")
                    Picker("Frame rate", selection: $model.maxFps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .help("The highest frame rate to use for web links. Local files play at their own.")
                    Text("")
                }
            }

            Toggle("Keep playing in background", isOn: $model.playInBackground)
                .help("Don't pause the video while the windows are covered or minimized.")

            Toggle("Round and outline boxes", isOn: $model.cellRounded)
                .help("Round the corners of blocks of cells that share a background color and outline them.")

            Toggle("Show controls at the bottom", isOn: $model.showControls)
                .help("Show pause, progress and volume at the bottom of each window while the mouse is near its bottom edge, and a thin progress line otherwise.")

            Divider()

            HStack {
                Text("YouTube account")
                Text(login.isSignedIn ? "Signed in" : "Not signed in")
                    .foregroundColor(.secondary)
                Spacer()
                if login.isSignedIn {
                    Button("Sign Out") { login.signOut() }
                } else {
                    Button("Sign In…") { login.show() }
                }
            }
            .help("YouTube sometimes asks yt-dlp to sign in to prove it is not a bot.")
        }
        .padding(16)
        .frame(width: 440)
    }

    private func sliderRow(
        _ title: String,
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        label: String
    ) -> some View {
        GridRow {
            Text(title)
            Slider(value: value, in: range)
            Text(label)
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
        }
    }

    private func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded())) %"
    }
}

/// Elapsed time, a slider and the length of the video. Watches only the
/// progress, so its per-second updates redraw this row and nothing else.
struct BackgroundVideoProgressRow: View {
    @ObservedObject var progress: BackgroundVideoProgress

    /// Told when a drag of the slider starts and ends, for the control bar,
    /// which stays up while the slider is held.
    var onEditingChanged: ((Bool) -> Void)?

    /// Where the thumb is while it is being dragged. The video is seeked once,
    /// on release, not for every step of the drag.
    @State private var scrubValue: Double?

    var body: some View {
        switch progress.duration {
        case .live:
            HStack {
                Text("Live")
                    .foregroundColor(.secondary)
                Spacer()
            }
        case .finite(let duration):
            HStack(spacing: 8) {
                Text(Self.format(scrubValue ?? progress.elapsed, duration: duration))
                    .monospacedDigit()
                Slider(
                    value: Binding(
                        get: { scrubValue ?? min(progress.elapsed, duration) },
                        set: { scrubValue = $0 }),
                    in: 0...duration
                ) { isEditing in
                    onEditingChanged?(isEditing)
                    guard !isEditing, let scrubValue else { return }
                    BackgroundVideoPlayer.shared.seek(to: scrubValue)
                    self.scrubValue = nil
                }
                Text(Self.format(duration, duration: duration))
                    .monospacedDigit()
            }
        case .unavailable:
            HStack(spacing: 8) {
                Text(Self.placeholder)
                    .monospacedDigit()
                Slider(value: .constant(0), in: 0...1)
                    .disabled(true)
                Text(Self.placeholder)
                    .monospacedDigit()
            }
        }
    }

    private static let placeholder = "--:--"

    /// `m:ss`, or `h:mm:ss` when `duration` is an hour or more, so both labels
    /// of a row use the same form.
    static func format(_ seconds: TimeInterval, duration: TimeInterval) -> String {
        let total = seconds.isFinite ? Int(max(seconds, 0)) : 0
        if duration >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
