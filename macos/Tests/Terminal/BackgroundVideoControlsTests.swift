import AppKit
import Foundation
import Testing
@testable import Ghostty

struct BackgroundVideoControlsLineTests {
    @Test func fractionOfAFiniteVideo() {
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: 0, duration: 200) == 0)
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: 50, duration: 200) == 0.25)
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: 200, duration: 200) == 1)
    }

    @Test func fractionIsClamped() {
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: -5, duration: 200) == 0)
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: 250, duration: 200) == 1)
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: .nan, duration: 200) == 0)
    }

    @Test func noLineWithoutAFiniteLength() {
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: 10, duration: 0) == nil)
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: 10, duration: -1) == nil)
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: 10, duration: .nan) == nil)
        #expect(BackgroundVideoControlsView.lineFraction(elapsed: 10, duration: .infinity) == nil)
    }
}

struct BackgroundVideoControlsVolumeTests {
    @Test func muteRemembersTheVolume() {
        let toggled = BackgroundVideoControlsView.toggledVolume(current: 0.7, remembered: 0.2)
        #expect(toggled.volume == 0)
        #expect(toggled.remembered == 0.7)
    }

    @Test func unmuteRestoresTheRememberedVolume() {
        let toggled = BackgroundVideoControlsView.toggledVolume(current: 0, remembered: 0.7)
        #expect(toggled.volume == 0.7)
        #expect(toggled.remembered == 0.7)
    }

    @Test func unmuteWithNothingRememberedGoesToHalf() {
        let toggled = BackgroundVideoControlsView.toggledVolume(current: 0, remembered: 0)
        #expect(toggled.volume == 0.5)
        #expect(toggled.remembered == 0)
    }

    @Test func muteAndUnmuteRoundTrip() {
        var state = (volume: 0.3, remembered: 0.0)
        state = BackgroundVideoControlsView.toggledVolume(current: state.volume, remembered: state.remembered)
        #expect(state.volume == 0)
        state = BackgroundVideoControlsView.toggledVolume(current: state.volume, remembered: state.remembered)
        #expect(state.volume == 0.3)
    }
}

struct BackgroundVideoControlsLayoutTests {
    @Test func barFillsNarrowWindowsMinusTheMargins() {
        #expect(BackgroundVideoControlsView.barWidth(forContainerWidth: 400) == 376)
    }

    @Test func barStopsGrowingAtTheMaximum() {
        #expect(BackgroundVideoControlsView.barWidth(forContainerWidth: 584) == 560)
        #expect(BackgroundVideoControlsView.barWidth(forContainerWidth: 1600) == 560)
    }

    @Test func barWidthIsNeverNegative() {
        #expect(BackgroundVideoControlsView.barWidth(forContainerWidth: 10) == 0)
        #expect(BackgroundVideoControlsView.barWidth(forContainerWidth: 0) == 0)
    }
}

struct BackgroundVideoControlsStripTests {
    @Test func stripIsTheBottomEdgeAcrossTheWidth() {
        let strip = BackgroundVideoControlsView.stripRect(in: CGRect(x: 0, y: 0, width: 800, height: 600))
        #expect(strip == CGRect(x: 0, y: 0, width: 800, height: 56))
    }

    @Test func stripNeverExceedsAShortView() {
        let strip = BackgroundVideoControlsView.stripRect(in: CGRect(x: 0, y: 0, width: 300, height: 30))
        #expect(strip == CGRect(x: 0, y: 0, width: 300, height: 30))
    }

    @Test func barLiesInsideTheStrip() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let strip = BackgroundVideoControlsView.stripRect(in: bounds)
        let bar = CGRect(
            x: 0,
            y: BackgroundVideoControlsView.barBottomInset,
            width: BackgroundVideoControlsView.barWidth(forContainerWidth: bounds.width),
            height: BackgroundVideoControlsView.barHeight)
        #expect(bar.maxY <= strip.maxY)
    }

    @Test func linePixelsStayTwoOnEveryDisplay() {
        #expect(BackgroundVideoControlsView.lineHeight(backingScaleFactor: 1) == 2)
        #expect(BackgroundVideoControlsView.lineHeight(backingScaleFactor: 2) == 1)
        #expect(abs(BackgroundVideoControlsView.lineHeight(backingScaleFactor: 3) - 2.0 / 3.0) < 1e-9)
    }

    @Test func lineIsOnePointWithoutADisplay() {
        #expect(BackgroundVideoControlsView.lineHeight(backingScaleFactor: nil) == 1)
        #expect(BackgroundVideoControlsView.lineHeight(backingScaleFactor: 0) == 1)
    }
}

@MainActor
struct BackgroundVideoControlsViewTests {
    private static let size = CGSize(width: 800, height: 600)

    /// A controls view laid out inside a window, as in a terminal window. The
    /// window is never shown or closed: closing the last window of the test
    /// host app makes it quit.
    private func makeControls() -> (BackgroundVideoControlsView, NSWindow) {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: Self.size),
            styleMask: [.titled],
            backing: .buffered,
            defer: true)
        let container = NSView(frame: CGRect(origin: .zero, size: Self.size))
        window.contentView = container
        let controls = BackgroundVideoControlsView(frame: container.bounds)
        container.addSubview(controls)
        controls.layoutSubtreeIfNeeded()
        return (controls, window)
    }

    private func event(_ type: NSEvent.EventType, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.enterExitEvent(
            with: type,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            trackingNumber: 0,
            userData: nil))
    }

    @Test func hiddenBarTakesNoMouseEvents() {
        let (controls, window) = makeControls()
        defer { withExtendedLifetime(window) {} }
        #expect(!controls.isBarVisible)
        #expect(controls.hitTest(CGPoint(x: 400, y: 24)) == nil)
        #expect(controls.hitTest(CGPoint(x: 400, y: 300)) == nil)
    }

    @Test func shownBarTakesTheMouseOnlyInsideItself() throws {
        let (controls, window) = makeControls()
        defer { withExtendedLifetime(window) {} }
        controls.mouseEntered(with: try event(.mouseEntered, in: window))
        #expect(controls.isBarVisible)

        // The bar is 12 points from the right edge, 8 points above the bottom,
        // 560 wide, 32 tall.
        #expect(controls.hitTest(CGPoint(x: 780, y: 24)) != nil)
        #expect(controls.hitTest(CGPoint(x: 400, y: 24)) != nil)
        #expect(controls.hitTest(CGPoint(x: 400, y: 4)) == nil)
        #expect(controls.hitTest(CGPoint(x: 400, y: 50)) == nil)
        // Inside a centered bar, but left of this one.
        #expect(controls.hitTest(CGPoint(x: 150, y: 24)) == nil)
        #expect(controls.hitTest(CGPoint(x: 400, y: 300)) == nil)
    }

    @Test func barHidesAfterTheDelayAndReenteringKeepsIt() async throws {
        let (controls, window) = makeControls()
        defer { withExtendedLifetime(window) {} }
        controls.mouseEntered(with: try event(.mouseEntered, in: window))
        controls.mouseExited(with: try event(.mouseExited, in: window))
        #expect(controls.isBarVisible)

        try await Task.sleep(for: .seconds(BackgroundVideoControlsView.hideDelay / 2))
        controls.mouseEntered(with: try event(.mouseEntered, in: window))
        try await Task.sleep(for: .seconds(BackgroundVideoControlsView.hideDelay))
        #expect(controls.isBarVisible)

        controls.mouseExited(with: try event(.mouseExited, in: window))
        try await Task.sleep(for: .seconds(BackgroundVideoControlsView.hideDelay + 0.3))
        #expect(!controls.isBarVisible)
        #expect(controls.hitTest(CGPoint(x: 400, y: 24)) == nil)
    }
}
