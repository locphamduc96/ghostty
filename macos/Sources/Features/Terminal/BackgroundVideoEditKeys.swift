import AppKit

/// The standard editing shortcuts, for the windows of the background video
/// feature that have text fields: the Background Video panel and the YouTube
/// sign-in window.
///
/// Ghostty binds `super+c` and `super+v` as performable bindings, which the
/// menu sync leaves out on purpose, so the Edit > Copy and Paste menu items
/// have no key equivalent. A terminal surface handles Command+V itself, but a
/// text field in one of our own windows would get nothing. These windows map
/// the keys to the responder chain directly instead.
enum BackgroundVideoEditKeys {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]

    /// The editing action a key press stands for, if any: Command with X, C,
    /// V, A or Z, and Command-Shift with Z for redo. Other modifiers, even on
    /// top of those, make it a different shortcut. Caps lock does not count.
    static func action(for event: NSEvent) -> Selector? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection(relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()

        if modifiers == .command {
            switch key {
            case "x": return #selector(NSText.cut(_:))
            case "c": return #selector(NSText.copy(_:))
            case "v": return #selector(NSText.paste(_:))
            case "a": return #selector(NSText.selectAll(_:))
            case "z": return Selector(("undo:"))
            default: return nil
            }
        }
        if modifiers == [.command, .shift], key == "z" {
            return Selector(("redo:"))
        }
        return nil
    }

    /// Sends the action for `event` down the responder chain of `window` only.
    /// A search through the whole app would reach the terminal window behind
    /// and paste into it when nothing in `window` takes the action.
    static func perform(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let action = action(for: event), let responder = window.firstResponder else { return false }
        return responder.tryToPerform(action, with: window)
    }
}

/// A panel whose text fields respond to the standard editing shortcuts, see
/// `BackgroundVideoEditKeys`.
final class BackgroundVideoEditablePanel: NSPanel {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        BackgroundVideoEditKeys.perform(event, in: self) || super.performKeyEquivalent(with: event)
    }
}

/// A window whose web view or text fields respond to the standard editing
/// shortcuts, see `BackgroundVideoEditKeys`.
final class BackgroundVideoEditableWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        BackgroundVideoEditKeys.perform(event, in: self) || super.performKeyEquivalent(with: event)
    }
}
