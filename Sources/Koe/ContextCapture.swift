#if os(macOS)
import AppKit
import ApplicationServices
import Foundation

/// Bounded snapshot of text around the cursor, active selection, and window context captured at dictation start.
struct DictationContext: Sendable {
    // Identity only. The AX handle is never read for content outside capture.
    struct Focus: @unchecked Sendable, Equatable {
        let element: AXUIElement
        static func == (a: Focus, b: Focus) -> Bool { CFEqual(a.element, b.element) }
    }
    var appName: String?
    var bundleID: String?
    var windowTitle: String?
    var beforeCursor: String
    var afterCursor: String
    var selectedText: String
    var screenSnippet: String
    var recentDictations: [String]
    var extractedTerms: [String]
    var isSensitiveField: Bool
    var isCodeEditor: Bool
    var captureMs: Int

    // Only a real insertion range establishes the caret position. Nearby
    // labels may help spelling but should never change spacing or case.
    var processID: pid_t?
    var focus: Focus?
    var selectionRange: NSRange?
    var selectionUnavailable = false

    var hasSelection: Bool {
        selectionUnavailable || !selectedText.isEmpty || (selectionRange?.length ?? 0) > 0
    }

    var hasCaret: Bool {
        selectionRange != nil || !beforeCursor.isEmpty || !afterCursor.isEmpty
    }

    func matchesSelection(in current: Self) -> Bool {
        guard !isSensitiveField, !current.isSensitiveField, !selectionUnavailable,
              !current.selectionUnavailable, !selectedText.isEmpty else { return false }
        return processID == current.processID && bundleID == current.bundleID && focus == current.focus
            && selectionRange == current.selectionRange && selectedText == current.selectedText
    }

    /// Only insert over a selection if it's the selection the speaker
    /// started with. A changed selection or a partial read is recoverable
    /// from History without overwriting anything in the target.
    func canInsert(in current: Self, rewriting: Bool) -> Bool {
        if let processID, processID != current.processID { return false }
        if let focus, focus != current.focus { return false }
        if isSensitiveField != current.isSensitiveField { return false }
        if rewriting || hasSelection || current.hasSelection { return matchesSelection(in: current) }
        return true
    }

    /// Strong syntax immediately at the caret matters more than the app.
    /// A comment or chat pane in a code editor still takes ordinary prose.
    var insideIdentifier: Bool {
        guard isCodeEditor, let end = beforeCursor.last, !end.isWhitespace else { return false }
        let line = beforeCursor.suffix(200).split(whereSeparator: \.isNewline).last ?? ""
        let left = line.trimmingCharacters(in: .whitespaces)
        guard !left.hasPrefix("//"), !left.hasPrefix("# "), !left.hasPrefix("* ") else { return false }
        if left.hasSuffix("::") || left.hasSuffix("->") { return true }
        guard let previous = left.dropLast().last,
              previous.isLetter || previous.isNumber || "_)]".contains(previous) else { return false }
        if end == "." {
            return !left.contains(where: \.isWhitespace) || left.contains(where: { "=():[]".contains($0) })
                || left.hasPrefix("return ")
        }
        return end == "(" || end == "["
    }

    func placed(_ text: String, preserving terms: [String]) -> String {
        guard hasCaret, !isSensitiveField else { return text }
        let inline = insideIdentifier
        var result = TextCleaner.adaptToCursorContext(
            text, beforeCursor: inline ? "(" : beforeCursor, afterCursor: afterCursor, preservedTerms: terms
        )
        if inline {
            if result.hasSuffix(".") && !result.hasSuffix("..") { result.removeLast() }
            // The speech model often title-cases the first spoken word.
            if let spelling = terms.first(where: { $0.caseInsensitiveCompare(result) == .orderedSame }) {
                return spelling
            }
        }
        return result
    }

    /// Use the continuous recognizer's draft to retrieve likely names.
    /// Reserve a few slots for unseen terms near the caret, since the
    /// primary recognizer may still be several words behind the speaker.
    func recognitionPrompt(mode: ContextPromptMode, draft: String) -> String {
        guard mode != .off, !isSensitiveField else { return "" }
        var context = self
        let matches = Vocabulary.relevant(to: [draft], personal: [], context: extractedTerms,
                                          builtIn: [], limit: 6, minimumSimilarity: 0.66)
        let distinctive = extractedTerms.filter {
            ContextTermExtractor.isNonEnglishDomainTerm($0) || $0.dropFirst().contains(where: \.isUppercase)
        }
        context.extractedTerms = matches + distinctive.prefix(isCodeEditor ? 5 : 3)
        return context.qwenContextPrompt(mode: mode, maxLength: mode == .termsOnly ? 150 : 300)
    }

    static let empty = DictationContext(
        appName: nil,
        bundleID: nil,
        windowTitle: nil,
        beforeCursor: "",
        afterCursor: "",
        selectedText: "",
        screenSnippet: "",
        recentDictations: [],
        extractedTerms: [],
        isSensitiveField: false,
        isCodeEditor: false,
        captureMs: 0
    )

    static func sensitive(appName: String?, bundleID: String?, captureMs: Int) -> DictationContext {
        DictationContext(
            appName: appName,
            bundleID: bundleID,
            windowTitle: nil,
            beforeCursor: "",
            afterCursor: "",
            selectedText: "",
            screenSnippet: "",
            recentDictations: [],
            extractedTerms: [],
            isSensitiveField: true,
            isCodeEditor: false,
            captureMs: captureMs
        )
    }

    var hasAnyTextContext: Bool {
        guard !isSensitiveField else { return false }
        return !beforeCursor.isEmpty
            || !afterCursor.isEmpty
            || !selectedText.isEmpty
            || !screenSnippet.isEmpty
            || !(windowTitle?.isEmpty ?? true)
            || !extractedTerms.isEmpty
    }

    var qwenContextPrompt: String {
        qwenContextPrompt(mode: .full, including: [])
    }

    func qwenContextPrompt(
        mode: ContextPromptMode = .full,
        including extraTerms: [String] = [],
        maxLength: Int = 340
    ) -> String {
        guard !isSensitiveField, mode != .off else { return "" }
        var seen = Set<String>()
        var combined: [String] = []
        for term in extractedTerms + extraTerms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !ContextTermExtractor.looksLikeSecret(trimmed) else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                combined.append(trimmed)
            }
        }

        var parts: [String] = []
        if mode == .full {
            let rawProse: String = {
                if !beforeCursor.isEmpty {
                    return String(beforeCursor.suffix(160))
                }
                return ""
            }()
            let prose = rawProse
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if prose.count >= 8 && !ContextTermExtractor.looksLikeSecret(prose) {
                parts.append("Context: \(prose)")
            }
        }

        if !combined.isEmpty {
            let prefix = "Technical terms: "
            let remaining = max(48, maxLength - parts.joined(separator: "\n").count - (parts.isEmpty ? 0 : 1))
            var termLine = prefix
            for term in combined {
                let addition = termLine.count == prefix.count ? term : ", \(term)"
                if termLine.count + addition.count > remaining {
                    break
                }
                termLine += addition
            }
            if termLine.count > prefix.count {
                parts.append(termLine)
            }
        }

        let joined = parts.joined(separator: "\n")
        return joined.count <= maxLength ? joined : String(joined.prefix(maxLength))
    }

    var summaryLabel: String {
        if isSensitiveField {
            let app = appName ?? "Focused app"
            return "\(app) · Sensitive field protected"
        }
        guard hasAnyTextContext else {
            return appName.map { "\($0) · No readable AX text" } ?? "No active context"
        }
        var parts: [String] = []
        if let appName, !appName.isEmpty { parts.append(appName) }
        if selectionUnavailable { parts.append("Selection unavailable") }
        else if !selectedText.isEmpty { parts.append("\(selectedText.count) selected characters") }
        else if !hasCaret { parts.append("No caret position") }
        parts.append("\(extractedTerms.count) term\(extractedTerms.count == 1 ? "" : "s")")
        if captureMs > 0 { parts.append("\(captureMs) ms") }
        return parts.joined(separator: " · ")
    }
}

/// Captures cursor, selection, and bounded window context via macOS Accessibility with strict latency and privacy guards.
enum ContextCapture {
    private static let maxBeforeChars = 600
    private static let maxAfterChars = 250
    private static let maxSelectedChars = 2_000
    private static let maxScreenChars = 800
    private static let maxScreenNodes = 40
    private static let maxScreenDepth = 6
    private static let axTimeoutSeconds: Float = 0.03
    private static let screenDeadlineMs = 22

    private static let manualAXLock = NSLock()
    private static var manualAXEnabledPIDs = Set<pid_t>()

    private static let sensitiveBundlePrefixes: [String] = [
        "com.1password.",
        "com.agilebits.",
        "com.bitwarden.",
        "com.lastpass.",
        "com.dashlane.",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.apple.SecurityAgent",
        "org.keepassxc.keepassxc",
        "com.keepersecurity.",
        "com.nordpass.",
        "com.protonpass.",
    ]

    private static let chromiumOrElectronBundleHints: [String] = [
        "com.google.antigravity",
        "com.openai.codex",
        "com.openai.chat",
        "com.microsoft.VSCode",
        "com.todesktop.",
        "com.exafunction.windsurf",
        "dev.zed.Zed",
        "com.google.Chrome",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "company.thebrowser.Browser",
        "org.mozilla.firefox",
        "com.vivaldi.Vivaldi",
        "com.figma.Desktop",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "com.linear",
        "notion.id",
        "md.obsidian",
        "com.electron.",
    ]

    private static let codeEditorBundles: [String] = [
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "dev.zed.Zed",
        "com.exafunction.windsurf",
        "com.google.antigravity",
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "dev.warp.Warp-Stable",
        "com.jetbrains.",
    ]

    static func isSensitiveBundleID(_ bundleID: String?) -> Bool {
        guard let lower = bundleID?.lowercased(), !lower.isEmpty else { return false }
        return sensitiveBundlePrefixes.contains { prefix in
            let p = prefix.lowercased()
            let exact = p.hasSuffix(".") ? String(p.dropLast()) : p
            return lower == exact || lower.hasPrefix(exact + ".")
        }
    }

    static func isSensitiveFieldMetadata(role: String?, subrole: String?, label: String?) -> Bool {
        if let role, role == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField" || role == "AXPasswordField" {
            return true
        }
        if let subrole, subrole == (kAXSecureTextFieldSubrole as String) || subrole == "AXSecureTextField" || subrole == "AXPasswordField" {
            return true
        }
        guard let label = label?.lowercased(), !label.isEmpty else { return false }
        let phraseKeywords = [
            "password", "passcode", "secret", "cvv", "ssn", "credit card",
            "one-time", "recovery key", "seed phrase", "api key", "access token",
        ]
        if phraseKeywords.contains(where: { label.contains($0) }) { return true }
        let labelTokens = Set(label.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        return !labelTokens.isDisjoint(with: ["pin", "otp", "2fa"])
    }

    static func isCodeEditorApp(bundleID: String?, beforeCursor: String, selectedText: String, windowTitle: String?) -> Bool {
        if let bundleID {
            if codeEditorBundles.contains(where: { prefix in
                prefix.hasSuffix(".") ? bundleID.hasPrefix(prefix) : bundleID == prefix
            }) {
                return true
            }
        }
        if let title = windowTitle?.lowercased() {
            if title.range(of: #"\.(swift|py|tsx?|jsx?|rs|go|c|cpp|h|ya?ml|json|toml|sql)(?=$|[\s:)\]·—–])"#,
                           options: .regularExpression) != nil { return true }
        }
        let sample = beforeCursor + "\n" + selectedText
        return sample.contains("func ") || sample.contains("def ") || sample.contains("const ")
            || sample.contains("import ") || (sample.contains("{") && sample.contains("}"))
    }

    /// Read the focused field first. Surrounding material is optional and
    /// never used for placement. Keep a cheap path for checking focus again.
    static func capture(
        recentDictations: [String] = [],
        includeScreenContext: Bool = true,
        placementOnly: Bool = false,
        expectedPID: pid_t? = nil,
        metadataOnly: Bool = false,
        onFocused: (@Sendable (DictationContext) -> Void)? = nil
    ) -> DictationContext {
        let start = Date()
        func elapsedMs() -> Int { max(0, Int(Date().timeIntervalSince(start) * 1000)) }
        let front = NSWorkspace.shared.frontmostApplication
        let appName = front?.localizedName
        let bundleID = front?.bundleIdentifier
        guard let pid = front?.processIdentifier, pid > 0, expectedPID == nil || pid == expectedPID else {
            return .empty
        }
        var snapshot = DictationContext.empty
        snapshot.appName = appName
        snapshot.bundleID = bundleID
        snapshot.processID = pid
        func sensitive() -> DictationContext {
            var result = DictationContext.sensitive(appName: appName, bundleID: bundleID, captureMs: elapsedMs())
            result.processID = pid
            result.focus = snapshot.focus
            return result
        }
        if isSensitiveBundleID(bundleID) { return sensitive() }
        guard AXIsProcessTrusted() else { return snapshot }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeoutSeconds)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, axTimeoutSeconds)
        var target = copyElementAttribute(app, attribute: kAXFocusedUIElementAttribute as String)
            ?? copyElementAttribute(system, attribute: kAXFocusedUIElementAttribute as String)
        if let target { AXUIElementSetMessagingTimeout(target, axTimeoutSeconds) }
        if !placementOnly, !metadataOnly, let bundleID, shouldEnableManualAX(bundleID: bundleID, pid: pid, focused: target) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            target = copyElementAttribute(app, attribute: kAXFocusedUIElementAttribute as String) ?? target
        }
        var actualPID: pid_t = 0
        guard let focused = target, AXUIElementGetPid(focused, &actualPID) == .success, actualPID == pid else {
            return snapshot
        }
        AXUIElementSetMessagingTimeout(focused, axTimeoutSeconds)
        snapshot.focus = DictationContext.Focus(element: focused)
        guard let metadata = fieldMetadata(focused) else { return snapshot }
        if metadata.sensitive { return sensitive() }
        // With context disabled, identify the target and secure fields only.
        guard !metadataOnly else { return snapshot }
        let range = copyRangeAttribute(focused, attribute: kAXSelectedTextRangeAttribute as String)
        if let range {
            snapshot.selectionRange = NSRange(location: range.location, length: range.length)
        }
        if range?.length != 0 {
            if let range, range.length > maxSelectedChars {
                snapshot.selectionUnavailable = true
            } else {
                let selection = copyStringAttribute(focused, attribute: kAXSelectedTextAttribute as String)
                    ?? range.flatMap { copyStringForRange(focused, location: $0.location, length: $0.length) } ?? ""
                if ContextTermExtractor.looksLikeSecret(selection) { return sensitive() }
                if selection.utf16.count <= maxSelectedChars,
                   range == nil || selection.utf16.count == range?.length {
                    snapshot.selectedText = selection
                } else {
                    snapshot.selectionUnavailable = true
                }
            }
        }
        // Read the target and selection before making optional range and
        // window queries. They may stall in a browser or a large document.
        if let range {
            onFocused?(snapshot)
            let (before, after) = readCursorWindow(focused, range: range)
            snapshot.beforeCursor = before
            snapshot.afterCursor = after
        }
        if !placementOnly {
            snapshot.isCodeEditor = isCodeEditorApp(
                bundleID: bundleID, beforeCursor: snapshot.beforeCursor, selectedText: snapshot.selectedText,
                windowTitle: nil
            )
            onFocused?(snapshot)
            let window = copyElementAttribute(app, attribute: kAXFocusedWindowAttribute as String)
                ?? copyElementAttribute(focused, attribute: kAXWindowAttribute as String)
            if let window {
                AXUIElementSetMessagingTimeout(window, axTimeoutSeconds)
                if let title = copyStringAttribute(window, attribute: kAXTitleAttribute as String),
                   !ContextTermExtractor.looksLikeSecret(title) {
                    snapshot.windowTitle = String(title.prefix(200))
                }
            }
            if includeScreenContext && snapshot.beforeCursor.count + snapshot.afterCursor.count < 200 {
                let deadline = min(start.addingTimeInterval(0.045),
                                   Date().addingTimeInterval(Double(screenDeadlineMs) / 1000.0))
                if Date() < deadline {
                    snapshot.screenSnippet = collectNearbyContext(focused: focused, window: window, deadline: deadline)
                }
            }
            snapshot.recentDictations = recentDictations.prefix(3).compactMap {
                ContextTermExtractor.looksLikeSecret($0) ? nil : String($0.suffix(300))
            }
            snapshot.extractedTerms = ContextTermExtractor.extract(
                beforeCursor: snapshot.beforeCursor, afterCursor: snapshot.afterCursor,
                selectedText: snapshot.selectedText, windowTitle: snapshot.windowTitle,
                screenSnippet: snapshot.screenSnippet, recentDictations: snapshot.recentDictations
            )
        }
        snapshot.isCodeEditor = isCodeEditorApp(
            bundleID: bundleID, beforeCursor: snapshot.beforeCursor, selectedText: snapshot.selectedText,
            windowTitle: snapshot.windowTitle
        )
        snapshot.captureMs = elapsedMs()
        return snapshot
    }

    /// Get metadata in a single IPC call before requesting any content.
    private static func fieldMetadata(_ element: AXUIElement) -> (role: String, sensitive: Bool)? {
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                          kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXIdentifierAttribute]
        var values: CFArray?
        if AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) == .success,
           let fields = values as? [Any], fields.count == 6, let role = fields.first as? String {
            let label = fields.dropFirst(2).compactMap { $0 as? String }.joined(separator: " ")
            return (role, isSensitiveFieldMetadata(role: role, subrole: fields[1] as? String, label: label))
        }
        guard let role = copyStringAttribute(element, attribute: kAXRoleAttribute as String) else { return nil }
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute as String)
        let label = attributes.dropFirst(2).compactMap { copyStringAttribute(element, attribute: $0 as String) }
            .joined(separator: " ")
        return (role, isSensitiveFieldMetadata(role: role, subrole: subrole, label: label))
    }

    private static func shouldEnableManualAX(bundleID: String, pid: pid_t, focused: AXUIElement?) -> Bool {
        guard pid > 0 else { return false }
        let matchesHint = chromiumOrElectronBundleHints.contains { bundleID.hasPrefix($0) || bundleID == $0 }
        guard matchesHint else { return false }
        if let focused {
            var rangeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success {
                return false
            }
        }
        return manualAXLock.withLock {
            manualAXEnabledPIDs.insert(pid).inserted
        }
    }

    private static func readCursorWindow(_ focused: AXUIElement, range: CFRange) -> (String, String) {
        let start = max(0, range.location - maxBeforeChars)
        let afterStart = range.location + range.length
        let total = copyIntAttribute(focused, attribute: kAXNumberOfCharactersAttribute as String)
        if let total, afterStart > total { return ("", "") }
        let afterLength = total.map { min(maxAfterChars, $0 - afterStart) } ?? maxAfterChars
        var before = range.location == 0 ? "" : copyStringForRange(focused, location: start, length: range.location - start)
        var after = afterLength == 0 ? "" : copyStringForRange(focused, location: afterStart, length: afterLength)
        // Read AXValue only if the field size is bounded and the caret is known.
        if before == nil || after == nil, let total, total <= 20_000,
           let full = copyStringAttribute(focused, attribute: kAXValueAttribute as String),
           full.utf16.count == total {
            let ns = full as NSString
            before = before ?? ns.substring(with: NSRange(location: start, length: range.location - start))
            after = after ?? ns.substring(with: NSRange(location: afterStart, length: afterLength))
        }
        func safe(_ text: String?) -> String {
            guard let text, !ContextTermExtractor.looksLikeSecret(text) else { return "" }
            return text
        }
        return (String(safe(before).suffix(maxBeforeChars)), String(safe(after).prefix(maxAfterChars)))
    }

    /// Walks up 1–4 ancestor levels from `focused` so we inspect nearby editor/chat/web nodes instead
    /// of getting trapped in shallow titlebar/tab-strip chrome at `AXWindow`. Falls back to `window`.
    private static func collectNearbyContext(focused: AXUIElement?, window: AXUIElement?, deadline: Date) -> String {
        var chunks: [String] = []
        var totalChars = 0
        var seen = Set<String>()

        if let focused {
            var anchor = focused
            for _ in 0..<4 {
                guard Date() < deadline, let parent = copyElementAttribute(anchor, attribute: kAXParentAttribute as String) else { break }
                AXUIElementSetMessagingTimeout(parent, 0.015)
                let pRole = copyStringAttribute(parent, attribute: kAXRoleAttribute as String) ?? ""
                anchor = parent
                if pRole == "AXWebArea" || pRole == (kAXScrollAreaRole as String) || pRole == "AXSplitGroup" || pRole == (kAXWindowRole as String) {
                    break
                }
            }
            collectScreenSnippet(from: anchor, deadline: deadline, chunks: &chunks, totalChars: &totalChars, seen: &seen)
        }

        if totalChars < 80, let window, Date() < deadline {
            collectScreenSnippet(from: window, deadline: deadline, chunks: &chunks, totalChars: &totalChars, seen: &seen)
        }
        return String(chunks.joined(separator: "\n").prefix(maxScreenChars))
    }

    private static func collectScreenSnippet(
        from root: AXUIElement,
        deadline: Date,
        chunks: inout [String],
        totalChars: inout Int,
        seen: inout Set<String>
    ) {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0

        while !queue.isEmpty && visited < maxScreenNodes && totalChars < maxScreenChars && Date() < deadline {
            let (node, depth) = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(node, 0.015)

            guard let metadata = fieldMetadata(node), !metadata.sensitive else { continue }
            let role = metadata.role
            // The focused field was already read by range. Don't use other
            // editable fields as a source of nearby spelling suggestions.
            if role == kAXTextFieldRole as String || role == kAXTextAreaRole as String || role == "AXComboBox" { continue }
            if role == kAXStaticTextRole as String || role == "AXHeading" {
                let text = (copyStringAttribute(node, attribute: kAXValueAttribute as String)
                    ?? copyStringAttribute(node, attribute: kAXTitleAttribute as String)
                    ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text.count >= 4 && text.count <= 400 && !ContextTermExtractor.looksLikeSecret(text) {
                    let prefix = String(text.prefix(240))
                    if seen.insert(prefix).inserted {
                        chunks.append(prefix)
                        totalChars += prefix.count
                    }
                }
            }

            guard depth < maxScreenDepth else { continue }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement]
            {
                for child in children.prefix(16) {
                    queue.append((child, depth + 1))
                }
            }
        }
    }

    private static func copyElementAttribute(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success, let ref else { return nil }
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func copyStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func copyIntAttribute(_ element: AXUIElement, attribute: String) -> Int? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return (ref as? NSNumber)?.intValue
    }

    private static func copyRangeAttribute(_ element: AXUIElement, attribute: String) -> CFRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success, let ref else { return nil }
        guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let axVal = ref as! AXValue
        guard AXValueGetType(axVal) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axVal, .cfRange, &range), range.location >= 0,
              range.length >= 0, range.length <= Int.max - maxAfterChars,
              range.location <= Int.max - range.length - maxAfterChars else { return nil }
        return range
    }

    private static func copyStringForRange(_ element: AXUIElement, location: Int, length: Int) -> String? {
        var range = CFRange(location: location, length: length)
        guard let axRange = AXValueCreate(.cfRange, &range) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            axRange,
            &ref
        ) == .success else { return nil }
        return ref as? String
    }
}

/// Extracts ranked domain jargon, identifiers, acronyms, and proper nouns from captured context while scrubbing secrets.
enum ContextTermExtractor {
    private static let shortTechAcronyms: Set<String> = [
        "AI", "ML", "UI", "UX", "PR", "CI", "CD", "OS", "DB", "IO", "IP", "ID", "VM", "QA", "GO",
    ]

    private static let uiChromeStopwords: Set<String> = [
        "file", "edit", "view", "window", "help", "settings", "preferences", "search",
        "cancel", "save", "close", "open", "new", "untitled", "document", "tab",
        "menu", "back", "next", "done", "ok", "yes", "no", "copy", "paste", "cut",
        "undo", "redo", "select", "all", "loading", "ready", "history", "general",
        "chrome", "google", "safari", "firefox", "antigravity",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "please", "however", "therefore", "meanwhile", "today", "tomorrow", "yesterday",
        "notes", "note", "message", "messages", "chat", "terminal", "browser",
    ]

    private static let secretAssignment = try! NSRegularExpression(pattern: #"(?i)\b(?:password|passcode|api[_ -]?key|access[_ -]?token|authorization|secret)\s*[:=]\s*\S+|\bbearer\s+\S{8,}"#)

    private static func containsSecretAssignment(_ text: String) -> Bool {
        secretAssignment.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func looksLikeSecret(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let secretPrefixes = ["sk-", "pk_live_", "sk_live_", "ghp_", "gho_", "ghs_", "github_pat_", "akia", "xoxb-", "xoxp-", "eyj"]
        if containsSecretAssignment(trimmed) { return true }
        for tok in trimmed.split(whereSeparator: \.isWhitespace) {
            let token = String(tok).trimmingCharacters(in: CharacterSet(charactersIn: "\"'(),;"))
            let lower = token.lowercased()
            if secretPrefixes.contains(where: { lower.hasPrefix($0) }) && token.count >= 14 {
                return true
            }
            if token.count >= 24 && !token.contains("/") && !token.contains(".") && !token.contains("_") && !token.contains("-") {
                let hasDigit = token.contains(where: \.isNumber)
                let hasUpper = token.contains(where: \.isUppercase)
                let hasLower = token.contains(where: \.isLowercase)
                let isHex = token.allSatisfy(\.isHexDigit)
                if isHex || (hasDigit && (hasUpper || hasLower)) {
                    return true
                }
            }
        }

        // SSN or payment-card digit sequences
        let digitsOnly = trimmed.filter(\.isNumber)
        if digitsOnly.count >= 13 && digitsOnly.count <= 19 {
            let compact = trimmed.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "")
            if compact == digitsOnly { return true }
        }
        return false
    }

    static func isCommonEnglishWord(_ word: String) -> Bool {
        let lower = word.lowercased().trimmingCharacters(in: .punctuationCharacters)
        guard !lower.isEmpty else { return false }
        return uiChromeStopwords.contains(lower) || Vocabulary.isDictionaryWord(lower)
    }

    static func isNonEnglishDomainTerm(_ term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, !looksLikeSecret(trimmed) else { return false }
        if trimmed.contains(where: { $0 == "_" || $0 == "." || $0 == "/" || $0 == "-" }) {
            return true
        }
        let hasInternalUpper = trimmed.dropFirst().contains(where: \.isUppercase)
        if hasInternalUpper { return true }
        return !isCommonEnglishWord(trimmed)
    }

    static func extract(
        beforeCursor: String,
        afterCursor: String,
        selectedText: String,
        windowTitle: String?,
        screenSnippet: String,
        recentDictations: [String],
        limit: Int = 24
    ) -> [String] {
        var scores: [String: (canonical: String, score: Int, order: Int)] = [:]
        var nextOrder = 0

        func addCandidate(_ rawToken: String, sourceWeight: Int, atSentenceStart: Bool) {
            guard let clean = normalizeCandidate(rawToken) else { return }
            guard !looksLikeSecret(clean) else { return }
            let lower = clean.lowercased()
            guard !uiChromeStopwords.contains(lower) else { return }

            let bonus = specificityScore(clean, atSentenceStart: atSentenceStart)
            guard bonus > 0 else { return }

            let total = sourceWeight + bonus
            if let existing = scores[lower] {
                let bestCanonical = isMoreDistinctive(clean, than: existing.canonical) ? clean : existing.canonical
                scores[lower] = (bestCanonical, max(existing.score, total) + 1, existing.order)
            } else {
                scores[lower] = (clean, total, nextOrder)
                nextOrder += 1
            }
        }

        let sources: [(text: String, weight: Int)] = [
            (selectedText, 6),
            (beforeCursor, 6),
            (afterCursor, 5),
            (windowTitle ?? "", 4),
            (screenSnippet, 3),
            (recentDictations.joined(separator: "\n"), 2),
        ]

        let delimiterChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()[]{}<>,;:"))
        for (text, weight) in sources where !text.isEmpty {
            if containsSecretAssignment(text) { continue }
            let tokens = text.components(separatedBy: delimiterChars).filter { !$0.isEmpty }
            var prevEndedSentence = true
            for i in tokens.indices {
                let raw = tokens[i]
                addCandidate(raw, sourceWeight: weight, atSentenceStart: prevEndedSentence)

                // Check 2-word capitalized phrases (e.g. "Wispr Flow", "Core ML").
                if i + 1 < tokens.count {
                    let first = normalizeCandidate(raw)
                    let second = normalizeCandidate(tokens[i + 1])
                    if let f = first, let s = second,
                       f.first?.isUppercase == true, s.first?.isUppercase == true,
                       !(f == f.uppercased() && isCommonEnglishWord(f) && !shortTechAcronyms.contains(f)),
                       !(s == s.uppercased() && isCommonEnglishWord(s) && !shortTechAcronyms.contains(s)),
                       !prevEndedSentence || !isCommonEnglishWord(f) || !isCommonEnglishWord(s),
                       !uiChromeStopwords.contains(f.lowercased()),
                       !uiChromeStopwords.contains(s.lowercased()),
                       !looksLikeSecret(f), !looksLikeSecret(s)
                    {
                        let phrase = "\(f) \(s)"
                        let key = phrase.lowercased()
                        if let existing = scores[key] {
                            scores[key] = (existing.canonical, existing.score + 1, existing.order)
                        } else {
                            scores[key] = (phrase, weight + 3, nextOrder)
                            nextOrder += 1
                        }
                    }
                }

                prevEndedSentence = raw.last.map { ".?!:\n".contains($0) } ?? false
            }
        }

        return scores.values
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.order < $1.order
            }
            .prefix(limit)
            .map(\.canonical)
    }

    private static func normalizeCandidate(_ raw: String) -> String? {
        var token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`,?!;:()[]{}<>"))
        guard !token.hasSuffix("..."), !token.hasSuffix("…") else { return nil }
        while token.hasSuffix(".") && !token.hasSuffix("..") {
            token.removeLast()
        }
        guard token.count >= 2, token.count <= 48 else { return nil }
        guard !token.contains("://"), !token.contains("@") else { return nil }
        guard token.contains(where: \.isLetter) else { return nil }
        guard !token.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," || $0 == "-" }) else { return nil }
        return token
    }

    private static func specificityScore(_ token: String, atSentenceStart: Bool) -> Int {
        let hasCodePunct = token.contains("_") || token.contains("/") || token.contains(".") || token.contains("-")
        let hasDigit = token.contains(where: \.isNumber)
        let upperCount = token.filter(\.isUppercase).count
        let isPureAllCaps = upperCount >= 2 && token.allSatisfy { $0.isUppercase || $0.isNumber }
        if isPureAllCaps && isCommonEnglishWord(token) && !shortTechAcronyms.contains(token) {
            return 0
        }
        let isAllCapsAcronym = isPureAllCaps && token.count >= 2 && token.count <= 8
        let hasMixedInternalCase = token.contains(where: \.isLowercase) && token.dropFirst().contains(where: \.isUppercase)

        if hasCodePunct || hasMixedInternalCase || isAllCapsAcronym {
            return 5
        }
        if hasDigit && token.contains(where: \.isLetter) {
            return 4
        }
        if !isCommonEnglishWord(token) && token.count >= 3 {
            return token.first?.isUppercase == true ? 5 : 4
        }
        if token.first?.isUppercase == true && !atSentenceStart && token.count >= 3 {
            return 3
        }
        return 0
    }

    private static func isMoreDistinctive(_ a: String, than b: String) -> Bool {
        let aUpper = a.filter(\.isUppercase).count
        let bUpper = b.filter(\.isUppercase).count
        if aUpper != bUpper { return aUpper > bUpper }
        return a.contains(".") || a.contains("_")
    }
}
#endif
