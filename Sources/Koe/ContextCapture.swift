#if os(macOS)
import AppKit
import ApplicationServices
import Foundation

/// Bounded snapshot of text around the cursor, active selection, and window context captured at dictation start.
struct DictationContext: Sendable, Codable, Equatable, Hashable {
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
                if !screenSnippet.isEmpty {
                    return String(screenSnippet.prefix(160))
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
        if !selectedText.isEmpty { parts.append("\(selectedText.count) sel chars") }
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
            return p.hasSuffix(".") ? lower.hasPrefix(p) : lower == p || lower.hasPrefix(p + ".")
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
            let exts = [".swift", ".py", ".ts", ".tsx", ".js", ".jsx", ".rs", ".go", ".c", ".cpp", ".h", ".yaml", ".yml", ".json", ".toml", ".sql"]
            if exts.contains(where: { title.contains($0) }) { return true }
        }
        let sample = beforeCursor + "\n" + selectedText
        return sample.contains("func ") || sample.contains("def ") || sample.contains("const ")
            || sample.contains("import ") || (sample.contains("{") && sample.contains("}"))
    }

    /// Captures cursor/selection/window context safely off the main thread. Fail-open on any AX error.
    static func capture(
        recentDictations: [String] = [],
        includeScreenContext: Bool = true
    ) -> DictationContext {
        let start = Date()
        func elapsedMs() -> Int { max(0, Int(Date().timeIntervalSince(start) * 1000)) }

        guard AXIsProcessTrusted() else {
            let cleanRecent = recentDictations.prefix(3).map { String($0.prefix(300)) }
            let terms = ContextTermExtractor.extract(
                beforeCursor: "",
                afterCursor: "",
                selectedText: "",
                windowTitle: nil,
                screenSnippet: "",
                recentDictations: Array(cleanRecent)
            )
            return DictationContext(
                appName: nil,
                bundleID: nil,
                windowTitle: nil,
                beforeCursor: "",
                afterCursor: "",
                selectedText: "",
                screenSnippet: "",
                recentDictations: Array(cleanRecent),
                extractedTerms: terms,
                isSensitiveField: false,
                isCodeEditor: false,
                captureMs: elapsedMs()
            )
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName
        let bundleID = frontApp?.bundleIdentifier
        let pid = frontApp?.processIdentifier ?? 0

        if isSensitiveBundleID(bundleID) {
            return .sensitive(appName: appName, bundleID: bundleID, captureMs: elapsedMs())
        }

        let appElement: AXUIElement? = pid > 0 ? AXUIElementCreateApplication(pid) : nil
        if let appElement {
            AXUIElementSetMessagingTimeout(appElement, axTimeoutSeconds)
        }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, axTimeoutSeconds)

        var focused = copyElementAttribute(appElement ?? systemWide, attribute: kAXFocusedUIElementAttribute as String)
            ?? copyElementAttribute(systemWide, attribute: kAXFocusedUIElementAttribute as String)

        if let el = focused {
            AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
        }

        // Enable Chromium/Electron manual & enhanced accessibility lazily only when text attributes are missing.
        if let appElement, let bundleID, shouldEnableManualAX(bundleID: bundleID, pid: pid, focused: focused) {
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.025)
            focused = copyElementAttribute(appElement, attribute: kAXFocusedUIElementAttribute as String) ?? focused
            if let el = focused {
                AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
            }
        }

        if let focused {
            let role = copyStringAttribute(focused, attribute: kAXRoleAttribute as String)
            let subrole = copyStringAttribute(focused, attribute: kAXSubroleAttribute as String)
            let metaParts = [
                copyStringAttribute(focused, attribute: kAXTitleAttribute as String),
                copyStringAttribute(focused, attribute: kAXDescriptionAttribute as String),
                copyStringAttribute(focused, attribute: kAXPlaceholderValueAttribute as String),
                copyStringAttribute(focused, attribute: kAXIdentifierAttribute as String),
            ].compactMap { $0 }.joined(separator: " ")

            if isSensitiveFieldMetadata(role: role, subrole: subrole, label: metaParts) {
                return .sensitive(appName: appName, bundleID: bundleID, captureMs: elapsedMs())
            }
        }

        let windowEl = (appElement.flatMap { copyElementAttribute($0, attribute: kAXFocusedWindowAttribute as String) })
            ?? (focused.flatMap { copyElementAttribute($0, attribute: kAXWindowAttribute as String) })
        if let windowEl {
            AXUIElementSetMessagingTimeout(windowEl, axTimeoutSeconds)
        }
        let windowTitle = windowEl.flatMap { copyStringAttribute($0, attribute: kAXTitleAttribute as String) }

        var selectedText = focused.flatMap { copyStringAttribute($0, attribute: kAXSelectedTextAttribute as String) } ?? ""
        if selectedText.count > maxSelectedChars {
            selectedText = String(selectedText.prefix(maxSelectedChars))
        }

        let (beforeCursor, afterCursor) = focused.map(readCursorWindow) ?? ("", "")

        var screenSnippet = ""
        if includeScreenContext,
           beforeCursor.count + afterCursor.count < 200
        {
            let deadline = Date().addingTimeInterval(Double(screenDeadlineMs) / 1000.0)
            screenSnippet = collectNearbyContext(focused: focused, window: windowEl, deadline: deadline)
        }

        let cleanRecent = recentDictations.prefix(3).map { String($0.prefix(300)) }
        let terms = ContextTermExtractor.extract(
            beforeCursor: beforeCursor,
            afterCursor: afterCursor,
            selectedText: selectedText,
            windowTitle: windowTitle,
            screenSnippet: screenSnippet,
            recentDictations: Array(cleanRecent)
        )
        let isCode = isCodeEditorApp(
            bundleID: bundleID,
            beforeCursor: beforeCursor,
            selectedText: selectedText,
            windowTitle: windowTitle
        )

        return DictationContext(
            appName: appName,
            bundleID: bundleID,
            windowTitle: windowTitle,
            beforeCursor: beforeCursor,
            afterCursor: afterCursor,
            selectedText: selectedText,
            screenSnippet: screenSnippet,
            recentDictations: Array(cleanRecent),
            extractedTerms: terms,
            isSensitiveField: false,
            isCodeEditor: isCode,
            captureMs: elapsedMs()
        )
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

    private static func readCursorWindow(_ focused: AXUIElement) -> (before: String, after: String) {
        guard let range = copyRangeAttribute(focused, attribute: kAXSelectedTextRangeAttribute as String) else {
            if let value = copyStringAttribute(focused, attribute: kAXValueAttribute as String),
               !value.isEmpty,
               value.utf16.count <= 2_000,
               !ContextTermExtractor.looksLikeSecret(value)
            {
                return (String(value.suffix(maxBeforeChars)), "")
            }
            // Fallback for contenteditable/rich web containers where text lives in direct static-text children.
            let childText = directChildText(from: focused, limit: 8)
            if !childText.isEmpty && !ContextTermExtractor.looksLikeSecret(childText) {
                return (String(childText.suffix(maxBeforeChars)), "")
            }
            return ("", "")
        }

        let beforeStart = max(0, range.location - maxBeforeChars)
        let beforeLen = max(0, range.location - beforeStart)
        var before = beforeLen > 0 ? (copyStringForRange(focused, location: beforeStart, length: beforeLen) ?? "") : ""

        let afterStart = max(0, range.location + range.length)
        var after = copyStringForRange(focused, location: afterStart, length: maxAfterChars) ?? ""
        if after.isEmpty, let charCount = copyIntAttribute(focused, attribute: kAXNumberOfCharactersAttribute as String), charCount > afterStart {
            let clampedLen = min(maxAfterChars, charCount - afterStart)
            if clampedLen > 0 {
                after = copyStringForRange(focused, location: afterStart, length: clampedLen) ?? ""
            }
        }

        // Parameterized AXStringForRange can fail in some AppKit/Electron controls; bounded AXValue fallback.
        if (before.isEmpty && range.location > 0) || after.isEmpty {
            if let full = copyStringAttribute(focused, attribute: kAXValueAttribute as String) {
                let ns = full as NSString
                if ns.length <= 20_000 {
                    if before.isEmpty && range.location > 0 && range.location <= ns.length {
                        let start = max(0, range.location - maxBeforeChars)
                        before = ns.substring(with: NSRange(location: start, length: range.location - start))
                    }
                    if after.isEmpty && afterStart < ns.length {
                        let len = min(maxAfterChars, ns.length - afterStart)
                        after = ns.substring(with: NSRange(location: afterStart, length: len))
                    }
                }
            }
        }

        if ContextTermExtractor.looksLikeSecret(before) { before = "" }
        if ContextTermExtractor.looksLikeSecret(after) { after = "" }
        if before.isEmpty && after.isEmpty {
            let childText = directChildText(from: focused, limit: 8)
            if !childText.isEmpty && !ContextTermExtractor.looksLikeSecret(childText) {
                before = String(childText.suffix(maxBeforeChars))
            }
        }
        return (String(before.suffix(maxBeforeChars)), String(after.prefix(maxAfterChars)))
    }

    private static func directChildText(from element: AXUIElement, limit: Int) -> String {
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement]
        else { return "" }
        var pieces: [String] = []
        for child in children.prefix(limit) {
            let role = copyStringAttribute(child, attribute: kAXRoleAttribute as String) ?? ""
            if role == (kAXStaticTextRole as String) || role == (kAXTextAreaRole as String) || role == (kAXTextFieldRole as String) {
                if let val = copyStringAttribute(child, attribute: kAXValueAttribute as String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !val.isEmpty
                {
                    pieces.append(val)
                }
            }
        }
        return pieces.joined(separator: "\n")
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
                guard let parent = copyElementAttribute(anchor, attribute: kAXParentAttribute as String) else { break }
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

            let role = copyStringAttribute(node, attribute: kAXRoleAttribute as String) ?? ""
            let subrole = copyStringAttribute(node, attribute: kAXSubroleAttribute as String)
            let label = copyStringAttribute(node, attribute: kAXDescriptionAttribute as String)
                ?? copyStringAttribute(node, attribute: kAXTitleAttribute as String)
            if isSensitiveFieldMetadata(role: role, subrole: subrole, label: label) {
                continue
            }

            if role == (kAXStaticTextRole as String)
                || role == (kAXTextAreaRole as String)
                || role == "AXHeading"
                || role == (kAXTextFieldRole as String)
            {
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
        let axVal = ref as! AXValue
        guard AXValueGetType(axVal) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(axVal, .cfRange, &range) ? range : nil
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

    static func looksLikeSecret(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let secretPrefixes = ["sk-", "pk_live_", "sk_live_", "ghp_", "gho_", "ghs_", "github_pat_", "akia", "xoxb-", "xoxp-", "eyj"]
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
                let isHex = token.allSatisfy { $0.isNumber || ("a"..."f").contains(Character($0.lowercased())) }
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
