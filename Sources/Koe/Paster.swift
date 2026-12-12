import AppKit
import ApplicationServices

/// Types text into the focused app by pasting it, then puts the user's clipboard back.
enum Paster {
    // A paste can arrive while the next shortcut is already held.
    static let eventTag: Int64 = 0x4b6f655061737465

    @MainActor private static var pendingRestore: (change: Int, items: [NSPasteboardItem])?

    @MainActor
    static func paste(_ text: String, spacing: SpacingMode, context: DictationContext) {
        let prepared = prepareText(text, spacing: spacing, context: context)
        guard !prepared.isEmpty else { return }

        let pasteboard = NSPasteboard.general
        let saved: [NSPasteboardItem]
        if let pendingRestore, pendingRestore.change == pasteboard.changeCount {
            // Another paste is still in flight. Keep the user's original
            // clipboard, not the short-lived preceding dictation.
            saved = pendingRestore.items
        } else {
            saved = snapshot(pasteboard)
        }

        pasteboard.clearContents()
        pasteboard.setString(prepared, forType: .string)
        // Tells clipboard managers not to record this temporary entry.
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let ourChange = pasteboard.changeCount
        pendingRestore = (ourChange, saved)

        let source = CGEventSource(stateID: .combinedSessionState)
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: keyDown)  // V
            event?.flags = .maskCommand
            event?.setIntegerValueField(.eventSourceUserData, value: eventTag)
            event?.post(tap: .cghidEventTap)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard pendingRestore?.change == ourChange else { return }
            pendingRestore = nil
            guard pasteboard.changeCount == ourChange else { return }
            pasteboard.clearContents()
            if !saved.isEmpty { pasteboard.writeObjects(saved) }
        }
    }

    private static func snapshot(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }

    static func prepareText(_ text: String, spacing: SpacingMode, context: DictationContext? = nil) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        switch spacing {
        case .none:
            return context?.hasSelection == true ? text : trimmed
        case .trailingSpace:
            return trimmed + " "
        case .smart:
            if context?.isSensitiveField == true { return trimmed }
            if let context, context.hasCaret {
                if context.insideIdentifier { return trimmed }
                let charBefore = context.beforeCursor.last
                let charAfter = context.afterCursor.first
                var result = trimmed
                if let c = charBefore, !c.isWhitespace, !"([{\"'/`“‘\n\r".contains(c),
                   let first = result.first, !".,?!;:)]}".contains(first)
                {
                    result = " " + result
                }
                if let after = charAfter, !after.isWhitespace, !")]}\"'”’.,?!;:".contains(after),
                   let last = result.last, !"-/".contains(last)
                {
                    result += " "
                }
                return result
            }
            // Target app doesn't expose AX text range (e.g. some terminals/Electron views):
            // fall back to trailing space so consecutive dictations don't run together.
            return trimmed + " "
        }
    }
}
