import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Leaves the transcript on the clipboard and presses ⌘V in the frontmost app when possible.
///
/// Writing the focused field's selected text through Accessibility is deliberately not used: Chrome, Electron and most
/// web fields answer "success" without inserting anything, so that reply can't be trusted. ⌘V behaves the same everywhere.
@MainActor
enum DictationTextInserter {
    enum Result: Equatable {
        case pasted
        case cancelled
        /// Left on the clipboard only, for the stated reason.
        case copied(Reason)
    }

    enum Reason: Equatable {
        /// Pressing ⌘V for you needs the Accessibility permission.
        case needsAccessibility
        /// No other app is in front, so there is nothing to paste into.
        case noTargetApp
        /// Recording was interrupted; don't send keystrokes to whatever app is now in front.
        case copyOnly
    }

    /// What the insertion depends on, so tests can run it without sending real key presses.
    struct Environment {
        /// Why ⌘V can't be pressed right now, or nil when it can.
        var blocker: @MainActor () -> Reason?
        /// Presses ⌘V. False when the key events couldn't be created.
        var pressPaste: @MainActor () -> Bool
        /// Waits for the keys of the shortcut that ended the dictation (⌥D) to come up, so ⌥ isn't held during the paste.
        var settle: @MainActor () async -> Void

        static let live = Environment(
            blocker: DictationTextInserter.liveBlocker,
            pressPaste: DictationTextInserter.pressCommandV,
            settle: DictationTextInserter.waitForModifierRelease
        )
    }

    static func deliver(_ text: String, paste: Bool = true, pasteboard: NSPasteboard = .general,
                        environment: Environment = .live) async -> Result {
        guard !Task.isCancelled else { return .cancelled }
        guard paste else {
            copy(text, to: pasteboard)
            return .copied(.copyOnly)
        }
        if let blocker = environment.blocker() {
            copy(text, to: pasteboard)
            return .copied(blocker)
        }

        let changeCount = pasteboard.changeCount
        await environment.settle()
        // Don't overwrite a copy made while the modifiers settle.
        guard !Task.isCancelled, pasteboard.changeCount == changeCount else { return .cancelled }
        copy(text, to: pasteboard)
        // The frontmost app can change while we wait.
        if let blocker = environment.blocker() { return .copied(blocker) }
        guard environment.pressPaste() else { return .copied(.needsAccessibility) }
        return .pasted
    }

    // MARK: Live environment

    private static func liveBlocker() -> Reason? {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return .noTargetApp }
        return nil
    }

    private static func pressCommandV() -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    /// The transcript is ready a few hundred milliseconds after ⌥D, so ⌥ is often still down. Give it up to 0.6 s.
    private static func waitForModifierRelease() async {
        let held: CGEventFlags = [.maskAlternate, .maskShift, .maskControl, .maskCommand, .maskSecondaryFn]
        for _ in 0..<12 {
            if CGEventSource.flagsState(.combinedSessionState).intersection(held).isEmpty { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: Clipboard

    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Keep dictated text out of clipboard history (this app's and other compliant managers').
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }
}
