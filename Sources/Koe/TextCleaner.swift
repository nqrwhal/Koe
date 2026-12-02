import Foundation

struct WordReplacement: Codable, Identifiable, Equatable, Hashable {
    var id: UUID
    var spoken: String
    var written: String
    var enabled: Bool

    init(id: UUID = UUID(), spoken: String, written: String, enabled: Bool = true) {
        self.id = id
        self.spoken = spoken
        self.written = written
        self.enabled = enabled
    }
}

enum ReplacementStore {
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Koe/replacements.json")

    static let defaultsTemplate: [WordReplacement] = [
        WordReplacement(spoken: "dot env", written: ".env"),
        WordReplacement(spoken: "whisper flow", written: "Wispr Flow"),
    ]

    static func load() -> [WordReplacement] {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            save(defaultsTemplate)
            return defaultsTemplate
        }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([WordReplacement].self, from: data)
        else {
            return defaultsTemplate
        }
        return decoded
    }

    static func save(_ items: [WordReplacement]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(items) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

enum TextCleaner {
    private static let fillers: Set<String> = ["um", "uh", "uhm", "uhh", "umm", "ah", "eh", "er", "erm", "hmm", "mm", "mhm"]
    private static let inflections: Set<String> = ["s", "es", "d", "ed", "ing", "er", "ers", "ly", "n", "re", "ve", "ll", "t", "m"]
    private static let abbreviations: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "vs.", "etc.", "e.g.", "i.e.", "fig.", "no."]
    private static let tightPhraseFollowers: Set<String> = [
        "for", "of", "to", "in", "on", "at", "with", "from", "by",
        "about", "into", "onto", "over", "under", "through", "between", "and", "or",
    ]
    private static let danglingBeforePeriodWords: Set<String> = [
        "a", "an", "the", "to", "of", "for", "with", "from", "into", "onto", "upon",
        "about", "between", "through", "during", "without", "within",
        "my", "your", "our", "their", "his", "its",
        "and", "or", "but", "nor", "if", "whether", "because", "while", "although", "since",
        "that", "which", "who",
    ]
    private static let directMergeWords: Set<String> = [
        "and", "or", "nor", "for", "with", "to", "of", "in", "on", "at", "from", "by",
        "about", "into", "onto", "through", "over", "between", "that", "than", "as",
        "because", "since", "until", "unless", "before", "after",
    ]
    private static let commaMergeWords: Set<String> = [
        "but", "yet", "so", "which", "while", "whereas", "although", "though",
    ]
    private static let fragmentConjunctions: Set<String> = ["and", "or", "nor", "but", "yet", "which"]
    private static let fragmentPrepositions: Set<String> = ["for", "with", "to", "of", "in", "on", "at", "from", "into", "about", "because"]
    private static let finiteVerbIndicators: Set<String> = [
        "is", "are", "was", "were", "am", "be", "have", "has", "had",
        "do", "does", "did", "will", "would", "can", "could", "should", "shall", "may", "might", "must",
    ]

    /// Repairs intra-word ASR punctuation glitches like `"tuning,s"` → `"tunings,"`
    /// while preserving numbers (`30,000`, `3:30`, `2.1`) and dotted identifiers (`Next.js`, `.env`).
    static func repairMidWordPunctuation(_ text: String) -> String {
        let rawTokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawTokens.isEmpty else { return "" }

        var repaired: [String] = []
        repaired.reserveCapacity(rawTokens.count)

        for (index, token) in rawTokens.enumerated() {
            let nextToken = index + 1 < rawTokens.count ? rawTokens[index + 1] : nil
            let isLast = index == rawTokens.count - 1
            repaired.append(repairToken(token, nextToken: nextToken, isLast: isLast))
        }
        return repaired.joined(separator: " ")
    }

    static func hasMidWordPunctuation(_ token: String) -> Bool {
        if token.contains(where: \.isNumber) { return false }
        let chars = Array(token)
        for i in 1..<max(1, chars.count - 1) {
            let c = chars[i]
            if (c == "," || c == ";" || c == ":") && chars[i - 1].isLetter && chars[i + 1].isLetter {
                return true
            }
        }
        return false
    }

    private static func repairToken(_ token: String, nextToken: String?, isLast: Bool) -> String {
        if token.contains(where: \.isNumber) || token.contains("://") || token.contains("@") || token.contains("/") {
            return token
        }

        // Handle quote-adjacent inflection glitches like `"tuning"s` → `"tunings"`
        let chars = Array(token)
        if let firstQuote = chars.first, (firstQuote == "\"" || firstQuote == "'"),
           let closeIdx = chars.dropFirst().firstIndex(of: firstQuote),
           closeIdx + 1 < chars.count
        {
            let suffix = String(chars[(closeIdx + 1)...]).trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:"))
            if inflections.contains(suffix.lowercased()) {
                let inner = String(chars[1..<closeIdx])
                let afterSuffix = String(chars[(closeIdx + 1)...].dropFirst(suffix.count))
                return "\(firstQuote)\(inner)\(suffix)\(firstQuote)\(afterSuffix)"
            }
        }

        for i in 1..<max(1, chars.count - 1) {
            let c = chars[i]
            guard (c == "," || c == ";" || c == ":") && chars[i - 1].isLetter && chars[i + 1].isLetter else {
                continue
            }
            let left = String(chars[..<i])
            let rightRaw = String(chars[(i + 1)...])
            let rightCore = rightRaw.prefix(while: \.isLetter)
            let rightTrailing = String(rightRaw.dropFirst(rightCore.count))
            let rightLower = rightCore.lowercased()

            if inflections.contains(rightLower) {
                let nextBare = nextToken?.trimmingCharacters(in: .punctuationCharacters).lowercased() ?? ""
                // "tuning,s for" → "tunings for" (no comma before tight prepositional/conjunction follower)
                // while "tuning,s maybe" → "tunings, maybe"
                let omitComma = !rightTrailing.isEmpty || isLast || (c == "," && tightPhraseFollowers.contains(nextBare))
                let mark = omitComma ? "" : String(c)
                return left + String(rightCore) + mark + rightTrailing
            } else {
                // Separate accidentally glued words like "hello,world" → "hello, world"
                return "\(left)\(c) \(rightRaw)"
            }
        }
        return token
    }

    /// Full cleanup pipeline applied after ASR/Fuser output.
    static func clean(
        _ text: String,
        options: TuningOptions,
        lowercasePreservingTerms: [String] = [],
        replacements: [WordReplacement] = []
    ) -> String {
        var working = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return "" }

        // Strip any leaked model reasoning tags if an LLM ever slipped.
        working = stripReasoningArtifacts(working)

        if options.smartPunctuationCleanup {
            working = repairMidWordPunctuation(working)
            // Fix space before punctuation: "word ," → "word," and "word ." → "word."
            working = collapseSpaceBeforePunctuation(working)
        }

        if !replacements.isEmpty {
            working = applyReplacements(working, replacements: replacements)
        }

        var tokens = working.split(whereSeparator: \.isWhitespace).map(String.init)

        if options.removeFillers {
            tokens = stripDiscourseFillers(stripFillers(tokens))
        }

        if options.collapseStutters {
            tokens = stripStutters(tokens)
        }

        if options.smartPunctuationCleanup {
            tokens = healPauseSentenceBreaks(tokens, preservedTerms: lowercasePreservingTerms)
            tokens = fixSentenceCapitalization(tokens, preservedTerms: lowercasePreservingTerms)
        }

        var result = tokens.joined(separator: " ")
        if options.smartPunctuationCleanup {
            result = collapseSpaceBeforePunctuation(result)
            // Drop trailing standalone comma at the very end of an utterance.
            if result.hasSuffix(",") {
                result.removeLast()
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripReasoningArtifacts(_ text: String) -> String {
        var out = text
        let patterns = [
            #"(?s)<think>.*?</think>"#,
            #"(?s)<\|channel>thought.*?<channel\|>"#,
            #"<channel\|>"#,
            #"<turn\|>"#,
            #"<\|im_end\|>"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "")
            }
        }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leaked prompt labels such as "A: " or "Transcript 1: " if the Fuser echoes them.
        out = regexReplace(
            out,
            pattern: #"^(?:A|B|Transcript\s*[12]?|Recognizer\s*[12]?|Output)\s*:\s*"#,
            with: ""
        )
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collapseSpaceBeforePunctuation(_ text: String) -> String {
        var out = text
        // Only remove spaces before punctuation when followed by whitespace, end-of-string,
        // or another punctuation/closing char — never before letters/digits like ".env".
        out = regexReplace(out, pattern: #"\s+([.,?!;:])(?=\s|$|[.,?!;:\"'\)\]])"#, with: "$1")
        out = regexReplace(out, pattern: #",,+"#, with: ",")
        out = regexReplace(out, pattern: #",\.(?![A-Za-z0-9_])"#, with: ".")
        out = regexReplace(out, pattern: #"\.,(?![A-Za-z0-9_])"#, with: ".")
        return out
    }


    private static func regexReplace(_ text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func stripFillers(_ tokens: [String]) -> [String] {
        var out: [String] = []
        var capitalizeNext = false

        for token in tokens {
            let core = String(token.lowercased().filter { $0.isLetter || $0.isNumber })
            let leading = String(token.prefix(while: { !$0.isLetter && !$0.isNumber }))
            let trailing = String(token.reversed().prefix(while: { !$0.isLetter && !$0.isNumber }).reversed())

            if fillers.contains(core) && leading.isEmpty && trailing.allSatisfy({ ".,?!;:".contains($0) }) {
                if out.isEmpty || (out.last?.last.map { ".?!".contains($0) } ?? false) {
                    capitalizeNext = true
                }
                // Preserve terminal sentence punctuation if the filler ended the sentence.
                if let terminal = trailing.first(where: { ".?!".contains($0) }),
                   let prev = out.last,
                   !(prev.last.map { ".?!".contains($0) } ?? false)
                {
                    out[out.count - 1] = prev.trimmingCharacters(in: CharacterSet(charactersIn: ",;:")) + String(terminal)
                    capitalizeNext = true
                }
                continue
            }

            var adjusted = token
            if capitalizeNext {
                adjusted = capitalizeFirstLetter(adjusted)
                capitalizeNext = false
            }
            out.append(adjusted)
        }
        return out
    }


    private static func stripStutters(_ tokens: [String]) -> [String] {
        var out: [String] = []
        for token in tokens {
            if let prev = out.last {
                let prevTail = prev.last
                let prevHasPunct = prevTail.map { ".,?!;:".contains($0) } ?? false
                let prevKey = String(prev.lowercased().filter { $0.isLetter || $0.isNumber })
                let currKey = String(token.lowercased().filter { $0.isLetter || $0.isNumber })
                if !prevHasPunct && !prevKey.isEmpty && prevKey == currKey {
                    // Replace the previous bare token with the current one (preserving any trailing punct on current).
                    out[out.count - 1] = prev.first?.isUppercase == true ? capitalizeFirstLetter(token) : token
                    continue
                }
            }
            out.append(token)
        }
        return out
    }


    private static func stripDiscourseFillers(_ tokens: [String]) -> [String] {
        var joined = tokens.joined(separator: " ")
        guard !joined.isEmpty else { return tokens }
        // Remove unambiguous parenthetical fillers ("... , you know, ...") and clause-initial ("Like, ", "Basically, ")
        joined = regexReplace(joined, pattern: #"(?i)(?:,\s*|\b)you know,\s*"#, with: " ")
        let sentenceStartsAfterFiller = joined.split(whereSeparator: \.isWhitespace).map(String.init)
        var cleaned: [String] = []
        var capNext = false
        for tok in sentenceStartsAfterFiller {
            let lower = tok.lowercased()
            let prevEndedSentence = cleaned.isEmpty || (cleaned.last?.last.map { ".?!".contains($0) } ?? false)
            if (lower == "like," || lower == "basically,") && (cleaned.isEmpty || prevEndedSentence) {
                if prevEndedSentence { capNext = true }
                continue
            }
            var adjusted = tok
            if capNext {
                let startsPath = adjusted.hasPrefix(".") || adjusted.hasPrefix("/") || adjusted.hasPrefix("~")
                if !startsPath {
                    adjusted = capitalizeFirstLetter(adjusted)
                }
                capNext = false
            }
            cleaned.append(adjusted)
        }
        joined = cleaned.joined(separator: " ")
        joined = regexReplace(joined, pattern: #"\s{2,}"#, with: " ")
        joined = regexReplace(joined, pattern: #"\s+([.,?!;:])(?=\s|$|[.,?!;:\"'\)\]])"#, with: "$1")
        return joined.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Merges choppy pause-induced mid-sentence periods back into fluent sentences
    /// (e.g. `"for Wispr Flow. and .env"` → `"for Wispr Flow and .env"`, `"I want to. Be"` → `"I want to be"`).
    private static func healPauseSentenceBreaks(_ tokens: [String], preservedTerms: [String]) -> [String] {
        guard tokens.count >= 2 else { return tokens }

        let properTermKeys = Set(preservedTerms.filter { $0.first?.isUppercase == true }.map { $0.lowercased() })
        var out = tokens

        func shouldKeepCapital(_ token: String) -> Bool {
            let bare = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()"))
            guard !bare.isEmpty else { return true }
            let upperCount = bare.filter(\.isUppercase).count
            let hasInternalUpper = bare.contains(where: \.isLowercase) && bare.dropFirst().contains(where: \.isUppercase)
            if upperCount >= 2 || hasInternalUpper { return true }
            if bare == "I" || bare.hasPrefix("I'") || bare.hasPrefix("I’") { return true }
            return properTermKeys.contains(bare.lowercased())
        }

        for i in 0..<(out.count - 1) {
            let tok = out[i]
            guard tok.hasSuffix("."), !tok.hasSuffix("..") else { continue }
            guard !abbreviations.contains(tok.lowercased()) else { continue }
            let core = String(tok.dropLast())
            guard !core.isEmpty, !core.contains(".") else { continue }

            let next = out[i + 1]
            let bareCoreLower = core.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()")).lowercased()
            let bareNext = next.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()"))
            let bareNextLower = bareNext.lowercased()

            // Pattern A: dangling preposition/article/conjunction left before a period ("I want to. Be ...").
            if danglingBeforePeriodWords.contains(bareCoreLower) {
                out[i] = core
                if next.first?.isUppercase == true && !shouldKeepCapital(next) {
                    out[i + 1] = lowercaseFirstLetter(next)
                }
                continue
            }

            // Pattern B: period followed directly by a lowercase continuation word ("Wispr Flow. and .env").
            if next.first?.isLowercase == true {
                if directMergeWords.contains(bareNextLower) {
                    out[i] = core
                    continue
                }
                if commaMergeWords.contains(bareNextLower) {
                    out[i] = core + ","
                    continue
                }
            }

            // Pattern C: period followed by a capitalized short verbless conjunction/preposition fragment.
            let isFragConj = fragmentConjunctions.contains(bareNextLower)
            let isFragPrep = fragmentPrepositions.contains(bareNextLower)
            if next.first?.isUppercase == true && (isFragConj || isFragPrep) {
                var end = i + 1
                while end < out.count - 1 {
                    let t = out[end]
                    if let last = t.last, ".?!".contains(last), !abbreviations.contains(t.lowercased()) {
                        let tCore = String(t.dropLast())
                        if !tCore.contains(".") { break }
                    }
                    end += 1
                }
                let fragment = Array(out[(i + 1)...end])
                let maxLen = isFragConj ? 4 : 6
                let hasFiniteVerb = fragment.contains { tok in
                    let bare = tok.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()")).lowercased()
                    return finiteVerbIndicators.contains(bare) || bare.contains("'") || bare.contains("’")
                }
                if fragment.count <= maxLen && !hasFiniteVerb {
                    let useComma = (bareNextLower == "but" || bareNextLower == "yet" || bareNextLower == "which")
                    out[i] = core + (useComma ? "," : "")
                    if !shouldKeepCapital(next) {
                        out[i + 1] = lowercaseFirstLetter(next)
                    }
                }
            }
        }
        return out
    }

    private static func fixSentenceCapitalization(_ tokens: [String], preservedTerms: [String]) -> [String] {
        guard !tokens.isEmpty else { return tokens }
        let lowercaseTerms = Set(preservedTerms.filter { term in
            guard let first = term.first else { return false }
            return first.isLowercase || first == "."
        }.map { $0.lowercased() })

        var out = tokens
        var expectCap = true

        for i in out.indices {
            let token = out[i]
            let bareLower = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()")).lowercased()
            let startsPathOrDotfile = token.hasPrefix(".") || token.hasPrefix("/") || token.hasPrefix("~")
            if expectCap && !startsPathOrDotfile && !lowercaseTerms.contains(bareLower) {
                out[i] = capitalizeFirstLetter(token)
            }
            let lower = token.lowercased()
            if abbreviations.contains(lower) {
                expectCap = false
            } else if let last = token.last, ".?!".contains(last) {
                // Only treat as end of sentence if not a decimal/dotted domain/version like 2.1 or Next.js
                let core = String(token.dropLast())
                let isDottedToken = core.contains(".") || token.contains(where: \.isNumber) && last != "."
                expectCap = !isDottedToken
            } else {
                expectCap = false
            }
        }
        return out
    }


    private static func applyReplacements(_ text: String, replacements: [WordReplacement]) -> String {
        let active = replacements
            .filter { $0.enabled && !$0.spoken.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.spoken.count > $1.spoken.count }
        guard !active.isEmpty else { return text }

        var tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        for rule in active {
            let spokenWords = rule.spoken.split(whereSeparator: \.isWhitespace).map {
                String($0.lowercased().filter { $0.isLetter || $0.isNumber })
            }.filter { !$0.isEmpty }
            guard !spokenWords.isEmpty else { continue }

            var i = 0
            while i + spokenWords.count <= tokens.count {
                let window = Array(tokens[i..<i + spokenWords.count])
                let windowKeys = window.map { String($0.lowercased().filter { $0.isLetter || $0.isNumber }) }
                // Don't cross sentence punctuation inside a multi-word spoken phrase.
                let internalPunct = window.dropLast().contains { tok in
                    tok.last.map { ".?!,;".contains($0) } ?? false
                }
                if !internalPunct && windowKeys == spokenWords {
                    let leading = String(window.first!.prefix(while: { !$0.isLetter && !$0.isNumber && $0 != "." }))
                    let trailing = String(window.last!.reversed().prefix(while: { !$0.isLetter && !$0.isNumber }).reversed())
                    let replacement = leading + rule.written + trailing
                    tokens.replaceSubrange(i..<i + spokenWords.count, with: [replacement])
                }
                i += 1
            }
        }
        return tokens.joined(separator: " ")
    }

    private static func capitalizeFirstLetter(_ s: String) -> String {
        guard let idx = s.firstIndex(where: { $0.isLetter || $0.isNumber }) else { return s }
        var chars = Array(s)
        let pos = s.distance(from: s.startIndex, to: idx)
        if chars[pos].isLetter && chars[pos].isLowercase {
            chars[pos] = Character(chars[pos].uppercased())
        }
        return String(chars)
    }

    private static func lowercaseFirstLetter(_ s: String) -> String {
        guard let idx = s.firstIndex(where: { $0.isLetter || $0.isNumber }) else { return s }
        var chars = Array(s)
        let pos = s.distance(from: s.startIndex, to: idx)
        if chars[pos].isLetter && chars[pos].isUppercase {
            chars[pos] = Character(chars[pos].lowercased())
        }
        return String(chars)
    }

    /// Adapts transcript start casing and trailing period to surrounding cursor text (`beforeCursor` / `afterCursor`).
    static func adaptToCursorContext(
        _ text: String,
        beforeCursor: String,
        afterCursor: String,
        preservedTerms: [String] = []
    ) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { return "" }

        let trimmedBefore = beforeCursor.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        let isMidSentenceBefore: Bool = {
            guard let last = trimmedBefore.last else { return false }
            if ".?!:\n\r>$%❯➜›]".contains(last) { return false }
            // Bullet markers ("- ", "* ", "• ") should keep normal capitalization.
            if (last == "-" || last == "*" || last == "•") {
                let prefix = trimmedBefore.dropLast().trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                if prefix.isEmpty || prefix.hasSuffix("\n") || prefix.hasSuffix("\r") { return false }
            }
            return true
        }()

        if isMidSentenceBefore {
            var tokens = out.split(whereSeparator: \.isWhitespace).map(String.init)
            if let first = tokens.first {
                let bare = first.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()"))
                let upperLetters = bare.filter(\.isUppercase).count
                let hasInternalUpper = bare.dropFirst().contains(where: \.isUppercase)
                let isPronounI = bare == "I" || bare.hasPrefix("I'") || bare.hasPrefix("I’")
                let properTermKeys = Set(preservedTerms.filter { $0.first?.isUppercase == true }.map { $0.lowercased() })
                let matchesProperTerm = properTermKeys.contains(bare.lowercased())
                if upperLetters <= 1 && !hasInternalUpper && !isPronounI && !matchesProperTerm && bare.first?.isUppercase == true {
                    tokens[0] = lowercaseFirstLetter(first)
                    out = tokens.joined(separator: " ")
                }
            }
        }

        let trimmedAfter = afterCursor.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        let afterFirstUpperToken = trimmedAfter
            .split(whereSeparator: \.isWhitespace)
            .first
            .map { String($0).uppercased() } ?? ""
        let codeContinuationStarters: Set<String> = ["AND", "OR", "WHERE", "FROM", "JOIN", "LIMIT", "ORDER", "GROUP", "&&", "||"]
        if let firstAfter = trimmedAfter.first,
           firstAfter.isLowercase || ",;.)]}?!".contains(firstAfter) || codeContinuationStarters.contains(afterFirstUpperToken)
        {
            if out.hasSuffix(".") && !out.hasSuffix("..") {
                out.removeLast()
            } else if firstAfter == "," && out.hasSuffix(",") {
                out.removeLast()
            }
        }

        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Guardrail against LLM cleanup copying phrases from cursor/screen context that the speaker didn't say,
    /// or hallucinating significantly more words than the raw transcript.
    static func hasContextLeak(
        candidate: String,
        raw: String,
        contextSnippets: [String],
        allowShrink: Bool = false
    ) -> Bool {
        let candClean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candClean.isEmpty else { return true }

        let candWords = normalizedWords(candClean)
        let rawWords = normalizedWords(raw)
        if candWords.count > rawWords.count + 4 {
            return true
        }
        if !allowShrink && rawWords.count >= 6 && candWords.count < max(2, rawWords.count / 3) {
            return true
        }

        let rawTrigrams = wordNGrams(rawWords, n: 3)
        let candTrigrams = wordNGrams(candWords, n: 3)
        guard !candTrigrams.isEmpty else { return false }

        var contextTrigrams = Set<String>()
        for snippet in contextSnippets where !snippet.isEmpty {
            let words = normalizedWords(snippet)
            contextTrigrams.formUnion(wordNGrams(words, n: 3))
        }

        let leaked = candTrigrams.subtracting(rawTrigrams).intersection(contextTrigrams)
        return !leaked.isEmpty
    }

    private static func normalizedWords(_ s: String) -> [String] {
        s.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func wordNGrams(_ words: [String], n: Int) -> Set<String> {
        guard words.count >= n else { return [] }
        var set = Set<String>()
        for i in 0...(words.count - n) {
            set.insert(words[i..<(i + n)].joined(separator: " "))
        }
        return set
    }
}

/// Detects spoken mid-sentence self-corrections ("X, wait no, Y", "X, I mean Y", "scratch that")
/// and provides a conservative deterministic repair when running without an LLM.
enum SelfCorrectionDetector {
    private static let cuePhrases = [
        "actually no",
        "wait no",
        "no wait",
        "i mean",
        "scratch that",
        "never mind",
        "nevermind",
        "make that",
        "or rather",
        "no, make it",
        "let me rephrase",
        "correction,",
        "sorry,",
    ]

    static func hasSelfCorrectionCue(_ text: String) -> Bool {
        let lower = " " + text.lowercased() + " "
        for phrase in cuePhrases {
            if let range = lower.range(of: phrase) {
                let beforeOK = range.lowerBound == lower.startIndex
                    || !lower[lower.index(before: range.lowerBound)].isLetter
                let afterOK = range.upperBound == lower.endIndex
                    || !lower[range.upperBound].isLetter
                if beforeOK && afterOK { return true }
            }
        }
        return false
    }

    static func applyDeterministicFallback(_ text: String) -> String {
        guard hasSelfCorrectionCue(text) else { return text }

        // Find the last self-correction cue directly in `text` (safe Unicode index handling).
        var bestRange: Range<String.Index>?
        for phrase in cuePhrases {
            var searchStart = text.startIndex
            while let r = text.range(of: phrase, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                let beforeOK = r.lowerBound == text.startIndex || !text[text.index(before: r.lowerBound)].isLetter
                let afterOK = r.upperBound == text.endIndex || !text[r.upperBound].isLetter
                if beforeOK && afterOK {
                    if bestRange == nil || r.lowerBound > bestRange!.lowerBound {
                        bestRange = r
                    }
                }
                searchStart = r.upperBound
            }
        }
        guard let cueRange = bestRange else { return text }

        let rawBefore = String(text[..<cueRange.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,;:"))
        let rawAfter = String(text[cueRange.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,;:"))
        guard !rawAfter.isEmpty else { return text }

        let beforeTokens = rawBefore.split(whereSeparator: \.isWhitespace).map(String.init)
        let afterTokens = rawAfter.split(whereSeparator: \.isWhitespace).map(String.init)

        // Check sentence boundary before the cue: keep preceding sentences untouched.
        let sentenceSplitIdx = beforeTokens.lastIndex(where: { tok in
            tok.last.map { ".?!".contains($0) } ?? false
        })
        let prefixSentences = sentenceSplitIdx.map { Array(beforeTokens[...$0]) } ?? []
        let activeBefore = sentenceSplitIdx.map { Array(beforeTokens[($0 + 1)...]) } ?? beforeTokens

        let cueLower = text[cueRange].lowercased()
        if activeBefore.isEmpty {
            let isAbandonCue = cueLower.contains("scratch that") || cueLower.contains("never mind")
                || cueLower.contains("nevermind") || cueLower.contains("let me rephrase")
            if isAbandonCue && !prefixSentences.isEmpty {
                // Drop the immediately preceding sentence ("Let's ship on Wednesday. Scratch that, make it Friday.").
                let prevEnd = prefixSentences.dropLast().lastIndex(where: { tok in
                    tok.last.map { ".?!".contains($0) } ?? false
                })
                let earlier = prevEnd.map { Array(prefixSentences[...$0]) } ?? []
                if earlier.isEmpty {
                    let cappedAfter = rawAfter.prefix(1).uppercased() + rawAfter.dropFirst()
                    return cappedAfter
                }
                return earlier.joined(separator: " ") + " " + rawAfter
            }
            return prefixSentences.isEmpty ? rawAfter : (prefixSentences.joined(separator: " ") + " " + rawAfter)
        }

        if cueLower.contains("scratch that") || cueLower.contains("never mind") || cueLower.contains("nevermind") || cueLower.contains("let me rephrase") {
            let combined = prefixSentences + afterTokens
            return combined.joined(separator: " ")
        }

        // For short replacements ("send to John, wait no, Sarah"), trim up to max(1, afterTokens.count) tail words,
        // stopping before prepositions/articles/verbs when possible.
        let keepCount: Int
        if afterTokens.count <= 3 && activeBefore.count > afterTokens.count {
            let replaceCount = min(activeBefore.count - 1, afterTokens.count)
            keepCount = max(0, activeBefore.count - replaceCount)
        } else {
            keepCount = 0
        }
        let keptBefore = prefixSentences + Array(activeBefore.prefix(keepCount))
        if keptBefore.isEmpty {
            return rawAfter
        }
        let firstAfter = keptBefore.last?.last.map { ".?!".contains($0) } == true
            ? rawAfter.prefix(1).uppercased() + rawAfter.dropFirst()
            : rawAfter
        return keptBefore.joined(separator: " ") + " " + firstAfter
    }
}

/// Detects spoken editing commands when text is currently selected and handles instant deterministic transforms.
enum SelectionCommandDetector {
    private static let commandPrefixes = [
        "make this ", "make it ", "rewrite ", "rephrase ", "shorten ", "summarize ",
        "expand ", "elaborate ", "fix ", "clean up ", "convert ", "turn this into ",
        "turn it into ", "change ", "replace ", "rename ", "translate ", "format ", "bullet ",
        "capitalize ", "uppercase ", "lowercase ", "title case", "snake case",
        "camel case", "wrap ", "add ", "remove ", "delete ", "drop ", "polish",
        "proofread", "simplify", "condense", "explain ", "comment ", "refactor ",
    ]

    static func looksLikeCommand(_ spoken: String, selectedText: String) -> Bool {
        guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let clean = spoken.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        guard !clean.isEmpty else { return false }
        let wordCount = clean.split(whereSeparator: \.isWhitespace).count
        guard wordCount <= 22 else { return false }

        if ["uppercase", "lowercase", "title case", "snake case", "camel case", "shorten", "polish", "proofread", "simplify", "summarize", "clean up", "fix"].contains(clean) {
            return true
        }
        return commandPrefixes.contains { clean.hasPrefix($0) }
    }

    static func tryDeterministicEdit(selected: String, instruction: String) -> String? {
        let trimmed = selected
        guard !trimmed.isEmpty else { return nil }
        let cleanInst = instruction.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()

        if cleanInst == "uppercase" || cleanInst == "all caps" || cleanInst == "make this uppercase" || cleanInst == "make it uppercase" {
            return trimmed.uppercased()
        }
        if cleanInst == "lowercase" || cleanInst == "make this lowercase" || cleanInst == "make it lowercase" {
            return trimmed.lowercased()
        }
        if cleanInst == "title case" || cleanInst == "make this title case" || cleanInst == "make it title case" {
            return trimmed.localizedCapitalized
        }
        if cleanInst == "snake case" || cleanInst == "make this snake case" || cleanInst == "make it snake case" {
            let parts = identifierWords(from: trimmed)
            return parts.isEmpty ? nil : parts.map { $0.lowercased() }.joined(separator: "_")
        }
        if cleanInst == "camel case" || cleanInst == "make this camel case" || cleanInst == "make it camel case" {
            let parts = identifierWords(from: trimmed)
            guard let first = parts.first else { return nil }
            let tail = parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            return ([first.lowercased()] + tail).joined()
        }

        // Targeted "replace X with Y", "change X to Y", or "rename X to Y"
        for (verb, sep) in [("replace ", " with "), ("change ", " to "), ("rename ", " to ")] {
            if cleanInst.hasPrefix(verb), let sepRange = cleanInst.range(of: sep) {
                let target = String(cleanInst[cleanInst.index(cleanInst.startIndex, offsetBy: verb.count)..<sepRange.lowerBound])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                // Preserve original casing of `replacement` from `instruction`
                let rawLower = instruction.lowercased()
                if let origSep = rawLower.range(of: sep) {
                    let afterStart = instruction.index(instruction.startIndex, offsetBy: rawLower.distance(from: rawLower.startIndex, to: origSep.upperBound))
                    let replacement = String(instruction[afterStart...])
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,?!\"'")))
                    if !target.isEmpty {
                        let usesSnake = trimmed.contains("_")
                        let formattedRep: String = (usesSnake && replacement.contains(" "))
                            ? replacement.lowercased().replacingOccurrences(of: " ", with: "_")
                            : replacement
                        if trimmed.range(of: target, options: .caseInsensitive) != nil {
                            return trimmed.replacingOccurrences(of: target, with: formattedRep, options: .caseInsensitive)
                        }
                        if target.contains(" ") {
                            let snakeTarget = target.replacingOccurrences(of: " ", with: "_")
                            if trimmed.range(of: snakeTarget, options: .caseInsensitive) != nil {
                                let snakeRep = replacement.lowercased().replacingOccurrences(of: " ", with: "_")
                                return trimmed.replacingOccurrences(of: snakeTarget, with: snakeRep, options: .caseInsensitive)
                            }
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func identifierWords(from text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for ch in text {
            if ch.isLetter || ch.isNumber {
                if !current.isEmpty && ch.isUppercase && current.last?.isLowercase == true {
                    words.append(current)
                    current = String(ch)
                } else {
                    current.append(ch)
                }
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }
}
