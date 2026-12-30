import ApplicationServices
import PolkaCore

/// Reads the text selected in the frontmost app through the Accessibility API,
/// for ⌥⇧T. Needs the Accessibility permission; without it Polka falls back to
/// an empty translator and the Services menu.
@MainActor
enum SelectedText {
    static var isAllowed: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that leads to Privacy & Security › Accessibility.
    static func requestAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// An unresponsive browser can block an Accessibility call. Query the
    /// original application off the main thread, with a per-element timeout.
    nonisolated static func read(from pid: pid_t) -> String? {
        guard pid > 0, AXIsProcessTrusted() else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.5)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
            let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.5)
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selected) == .success,
            let text = selected as? String
        else { return nil }
        return TranslationRoute.prepare(text)
    }
}
