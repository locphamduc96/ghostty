import AppKit
import Testing
@testable import Ghostty

struct BackgroundVideoEditKeysTests {
    private func keyDown(
        _ characters: String,
        modifiers: NSEvent.ModifierFlags,
        type: NSEvent.EventType = .keyDown
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: 0))
    }

    @Test func commandWithAKnownKeyMapsToTheAction() throws {
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("x", modifiers: .command)) == #selector(NSText.cut(_:)))
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("c", modifiers: .command)) == #selector(NSText.copy(_:)))
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("v", modifiers: .command)) == #selector(NSText.paste(_:)))
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("a", modifiers: .command)) == #selector(NSText.selectAll(_:)))
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("z", modifiers: .command)) == Selector(("undo:")))
    }

    @Test func commandShiftZIsRedo() throws {
        let event = try keyDown("Z", modifiers: [.command, .shift])
        #expect(BackgroundVideoEditKeys.action(for: event) == Selector(("redo:")))
    }

    @Test func shiftedLettersStillMatch() throws {
        let event = try keyDown("V", modifiers: .command)
        #expect(BackgroundVideoEditKeys.action(for: event) == #selector(NSText.paste(_:)))
    }

    @Test func extraModifiersAreADifferentShortcut() throws {
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("v", modifiers: [.command, .option])) == nil)
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("v", modifiers: [.command, .shift])) == nil)
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("v", modifiers: [.command, .control])) == nil)
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("z", modifiers: [.command, .shift, .option])) == nil)
    }

    @Test func withoutCommandThereIsNoAction() throws {
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("v", modifiers: [])) == nil)
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("v", modifiers: .control)) == nil)
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("v", modifiers: .shift)) == nil)
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("z", modifiers: .shift)) == nil)
    }

    @Test func otherKeysHaveNoAction() throws {
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("b", modifiers: .command)) == nil)
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("w", modifiers: .command)) == nil)
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("", modifiers: .command)) == nil)
    }

    @Test func capsLockDoesNotChangeTheShortcut() throws {
        let event = try keyDown("v", modifiers: [.command, .capsLock])
        #expect(BackgroundVideoEditKeys.action(for: event) == #selector(NSText.paste(_:)))
    }

    @Test func keyUpHasNoAction() throws {
        #expect(BackgroundVideoEditKeys.action(for: try keyDown("v", modifiers: .command, type: .keyUp)) == nil)
    }
}

@MainActor
struct BackgroundVideoEditablePanelTests {
    private final class PasteView: NSView {
        var pasteCount = 0

        override var acceptsFirstResponder: Bool { true }

        @objc func paste(_ sender: Any?) {
            pasteCount += 1
        }
    }

    private func makeEvent(_ characters: String, modifiers: NSEvent.ModifierFlags, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: 0))
    }

    /// The panel is never shown or closed: closing the last window of the test
    /// host app makes it quit.
    private func makePanel() -> (BackgroundVideoEditablePanel, PasteView) {
        let panel = BackgroundVideoEditablePanel(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: true)
        let view = PasteView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        panel.contentView = view
        panel.makeFirstResponder(view)
        return (panel, view)
    }

    @Test func commandVReachesTheFirstResponder() throws {
        let (panel, view) = makePanel()
        defer { withExtendedLifetime(panel) {} }
        #expect(panel.performKeyEquivalent(with: try makeEvent("v", modifiers: .command, in: panel)))
        #expect(view.pasteCount == 1)
    }

    @Test func otherShortcutsAreLeftAlone() throws {
        let (panel, view) = makePanel()
        defer { withExtendedLifetime(panel) {} }

        // The first responder does not take copy:, so nothing handles it here.
        #expect(!BackgroundVideoEditKeys.perform(try makeEvent("c", modifiers: .command, in: panel), in: panel))
        #expect(!BackgroundVideoEditKeys.perform(try makeEvent("v", modifiers: [.command, .option], in: panel), in: panel))
        #expect(view.pasteCount == 0)
    }
}
