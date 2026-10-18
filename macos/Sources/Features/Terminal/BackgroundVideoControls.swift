import AppKit
import Combine
import SwiftUI

/// The controls for the background video in one window: a bar at the bottom
/// that appears while the mouse is near the bottom edge, and a thin progress
/// line along that edge while it does not.
///
/// It covers the whole window but only takes mouse events inside the bar while
/// the bar is up. Everywhere else, and always while the bar is hidden, the
/// events go to the terminal below.
final class BackgroundVideoControlsView: NSView {
    /// The bar is this tall and sits this far above the bottom edge.
    static let barHeight: CGFloat = 32
    static let barBottomInset: CGFloat = 8
    static let barMaxWidth: CGFloat = 560
    static let barSideMargin: CGFloat = 12

    /// Moving the mouse into this strip along the bottom edge shows the bar.
    /// It is taller than the bar and its inset, so the pointer is always
    /// inside it while over the bar.
    static let stripHeight: CGFloat = 56

    /// The progress line is this many physical pixels tall, on any display.
    static let linePixels: CGFloat = 2
    static let fadeDuration: TimeInterval = 0.15
    static let hideDelay: TimeInterval = 1.5

    /// How far into the video the line has filled, `nil` for no line.
    static func lineFraction(elapsed: TimeInterval, duration: TimeInterval) -> CGFloat? {
        guard duration.isFinite, duration > 0 else { return nil }
        guard !elapsed.isNaN else { return 0 }
        return CGFloat(min(max(elapsed / duration, 0), 1))
    }

    /// What the speaker button does: mutes and remembers the volume, or brings
    /// back the remembered one. Half volume when none was remembered, e.g.
    /// when the video has been muted since the config was written.
    static func toggledVolume(
        current: Double,
        remembered: Double
    ) -> (volume: Double, remembered: Double) {
        if current > 0 {
            return (0, current)
        }
        return (remembered > 0 ? remembered : 0.5, remembered)
    }

    static func barWidth(forContainerWidth width: CGFloat) -> CGFloat {
        max(0, min(width - barSideMargin * 2, barMaxWidth))
    }

    /// The strip along the bottom edge of a view with these bounds, which
    /// shows the bar while the pointer is in it.
    static func stripRect(in bounds: CGRect) -> CGRect {
        CGRect(x: 0, y: 0, width: bounds.width, height: min(stripHeight, bounds.height))
    }

    /// Height in points of a line `linePixels` physical pixels tall. One point
    /// when the display is not known, which is two pixels at 2x.
    static func lineHeight(backingScaleFactor: CGFloat?) -> CGFloat {
        guard let backingScaleFactor, backingScaleFactor > 0 else { return 1 }
        return linePixels / backingScaleFactor
    }

    private let state = BackgroundVideoBarState(model: BackgroundVideoPanel.shared.model)
    private let hostingView: BarHostingView
    private let lineLayer = BackgroundVideoControlsView.makeLineLayer(alpha: 0.15)
    private let playedLineLayer = BackgroundVideoControlsView.makeLineLayer(alpha: 0.6)
    private var cancellables = Set<AnyCancellable>()
    private var trackingArea: NSTrackingArea?
    private var pendingHide: DispatchWorkItem?

    /// Whether the pointer is in the strip along the bottom edge.
    private var isInStrip = false

    /// Set while `clearActivity` empties the state, whose changes must not be
    /// read as the user doing something.
    private var isClearingActivity = false

    /// Whether the bar is shown, or fading in. The hidden bar takes no mouse
    /// events.
    private(set) var isBarVisible = false

    /// `nil` when the video has no length that can be drawn.
    private var fraction: CGFloat?

    override init(frame frameRect: NSRect) {
        hostingView = BarHostingView(rootView: BackgroundVideoBar(
            model: BackgroundVideoPanel.shared.model,
            state: state))
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.addSublayer(lineLayer)
        layer?.addSublayer(playedLineLayer)

        hostingView.alphaValue = 0
        hostingView.isHidden = true
        addSubview(hostingView)

        state.onActivityChange = { [weak self] in self?.stateDidChange() }

        let progress = BackgroundVideoPlayer.shared.progress
        progress.$elapsed
            .combineLatest(progress.$duration)
            .sink { [weak self] elapsed, duration in
                self?.progressDidChange(elapsed: elapsed, duration: duration)
            }
            .store(in: &cancellables)

        // The exit of the pointer may never be reported when the app is
        // switched away from while the pointer is in the strip or over the bar.
        NotificationCenter.default
            .publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                self?.clearActivity()
                self?.activityDidChange()
            }
            .store(in: &cancellables)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window == nil else { return }
        pendingHide?.cancel()
        pendingHide = nil
        isBarVisible = false
        hostingView.alphaValue = 0
        hostingView.isHidden = true
        clearActivity()
        updateLine()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLine()
    }

    override func layout() {
        super.layout()
        let width = Self.barWidth(forContainerWidth: bounds.width)
        hostingView.frame = CGRect(
            // At the right, so it leaves the start of the last lines, where
            // Claude Code and shells print their status, readable.
            x: (bounds.width - width - Self.barSideMargin).rounded(),
            y: Self.barBottomInset,
            width: width,
            height: Self.barHeight)
        updateLine()
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: Self.stripRect(in: bounds),
            options: [.mouseEnteredAndExited, .enabledDuringMouseDrag, .activeInActiveApp],
            owner: self,
            userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isInStrip = true
        activityDidChange()
    }

    override func mouseExited(with event: NSEvent) {
        isInStrip = false
        activityDidChange()
    }

    /// Only the bar takes the mouse, and only while it is shown. `point` is in
    /// the coordinates of the superview.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isBarVisible, hostingView.frame.contains(convert(point, from: superview)) else { return nil }
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    // MARK: Showing and hiding

    /// Forgets that the pointer is in the strip or over the bar, and that a
    /// slider is held. For when the events that would say otherwise may never
    /// arrive: the app was switched away from, or the view left its window.
    private func clearActivity() {
        isInStrip = false
        isClearingActivity = true
        state.clear()
        isClearingActivity = false
    }

    private func isPointerInStrip() -> Bool {
        guard let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return Self.stripRect(in: bounds).contains(point)
    }

    private func isPointerOverBar() -> Bool {
        guard let window, isBarVisible else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return hostingView.frame.contains(point)
    }

    /// The bar side of the activity changed: the pointer went on or off the
    /// bar, or a slider was grabbed or let go.
    private func stateDidChange() {
        guard !isClearingActivity else { return }

        // The tracking area reports the pointer leaving the strip, but a
        // slider drag can end somewhere else than it began, and SwiftUI can
        // miss the hover ending then. Once no slider is held, the pointer
        // itself says whether it is still in the strip and over the bar.
        // Setting `isOverBar` comes back here, and the second pass changes
        // nothing.
        if !state.isScrubbing, !state.isAdjustingVolume {
            isInStrip = isPointerInStrip()
            state.isOverBar = isPointerOverBar()
        }
        activityDidChange()
    }

    /// The bar stays up while the pointer is in the strip or over the bar, or
    /// a slider in it is held, and goes away a moment after that ends.
    private func activityDidChange() {
        if isInStrip || state.isBusy {
            pendingHide?.cancel()
            pendingHide = nil
            showBar()
            return
        }
        guard isBarVisible, pendingHide == nil else { return }
        let hide = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingHide = nil
            guard !isInStrip, !state.isBusy else { return }
            hideBar()
        }
        pendingHide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideDelay, execute: hide)
    }

    private func showBar() {
        guard !isBarVisible, window != nil else { return }

        // The bar writes the panel's model, so the model needs the user's
        // settings first, see `loadModelIfIdle`.
        BackgroundVideoPanel.shared.loadModelIfIdle()

        isBarVisible = true
        hostingView.isHidden = false
        updateLine()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            hostingView.animator().alphaValue = 1
        }
    }

    private func hideBar() {
        guard isBarVisible else { return }
        isBarVisible = false
        updateLine()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            hostingView.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            // The pointer may have come back during the fade.
            guard let self, !isBarVisible else { return }
            hostingView.isHidden = true
        }
    }

    // MARK: Progress line

    private static func makeLineLayer(alpha: CGFloat) -> CALayer {
        let layer = CALayer()
        layer.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
        layer.isHidden = true
        layer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "hidden": NSNull(),
            "backgroundColor": NSNull(),
        ]
        return layer
    }

    private func progressDidChange(elapsed: TimeInterval, duration: BackgroundVideoProgress.Duration) {
        if case .finite(let length) = duration {
            fraction = Self.lineFraction(elapsed: elapsed, duration: length)
        } else {
            fraction = nil

            // The slider is gone, and with it the end of a drag in progress.
            state.isScrubbing = false
        }
        updateLine()
    }

    private func updateLine() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let fraction, !isBarVisible else {
            lineLayer.isHidden = true
            playedLineLayer.isHidden = true
            return
        }
        let height = Self.lineHeight(backingScaleFactor: window?.backingScaleFactor)
        lineLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        playedLineLayer.frame = CGRect(x: 0, y: 0, width: bounds.width * fraction, height: height)
        lineLayer.isHidden = false
        playedLineLayer.isHidden = false
    }
}

/// Lets the first click on the bar press its button even when the window was
/// not the key window, and keeps the keyboard with the terminal: clicking the
/// bar must not make typing stop.
private final class BarHostingView: NSHostingView<BackgroundVideoBar> {
    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// What the bar is doing, as far as the view around it needs to know to keep
/// it up.
final class BackgroundVideoBarState {
    /// Called when `isBusy` may have changed.
    var onActivityChange: (() -> Void)?

    var isOverBar = false {
        didSet { if isOverBar != oldValue { onActivityChange?() } }
    }

    var isScrubbing = false {
        didSet { if isScrubbing != oldValue { onActivityChange?() } }
    }

    var isAdjustingVolume = false {
        didSet {
            guard isAdjustingVolume != oldValue else { return }
            model.isVolumeSliderHeld = isAdjustingVolume
            onActivityChange?()
        }
    }

    var isBusy: Bool { isOverBar || isScrubbing || isAdjustingVolume }

    private let model: BackgroundVideoPanelModel

    init(model: BackgroundVideoPanelModel) {
        self.model = model
    }

    func clear() {
        isOverBar = false
        isScrubbing = false
        isAdjustingVolume = false
    }
}

struct BackgroundVideoBar: View {
    @ObservedObject var model: BackgroundVideoPanelModel
    let state: BackgroundVideoBarState

    @ObservedObject private var player = BackgroundVideoPlayer.shared

    private static let cornerRadius: CGFloat = 10

    var body: some View {
        HStack(spacing: 10) {
            Button {
                model.togglePause()
            } label: {
                Image(systemName: player.isPaused ? "play.fill" : "pause.fill")
                    .frame(width: 16, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(player.isPaused ? "Resume" : "Pause")
            .accessibilityLabel(player.isPaused ? "Resume background video" : "Pause background video")

            BackgroundVideoProgressRow(progress: player.progress) { state.isScrubbing = $0 }
                .font(.caption)

            Button {
                toggleMute()
            } label: {
                Image(systemName: model.volume > 0 ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(model.volume > 0 ? "Mute" : "Unmute")
            .accessibilityLabel(model.volume > 0 ? "Mute background video" : "Unmute background video")

            Slider(value: $model.volume, in: 0...1) { state.isAdjustingVolume = $0 }
                .frame(width: 90)
                .accessibilityLabel("Background video volume")

            Button {
                BackgroundVideoPanel.shared.show(nil)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Background Video…")
            .accessibilityLabel("Background video settings")
        }
        .controlSize(.small)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(height: BackgroundVideoControlsView.barHeight)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Self.cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        .onHover { state.isOverBar = $0 }
    }

    private func toggleMute() {
        let toggled = BackgroundVideoControlsView.toggledVolume(
            current: model.volume,
            remembered: model.rememberedVolume)
        model.rememberedVolume = toggled.remembered
        model.volume = toggled.volume
    }
}
