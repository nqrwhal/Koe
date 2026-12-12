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
    private static let abbreviations: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "vs.", "etc.", "e.g.", "i.e.", "fig.", "no.", "a.m.", "p.m."]
    private static let tightPhraseFollowers: Set<String> = [
        "for", "of", "to", "in", "on", "at", "with", "from", "by",
        "about", "into", "onto", "over", "under", "through", "between", "and", "or",
    ]
    private static let danglingBeforePeriodWords: Set<String> = [
        "a", "an", "the", "to", "of", "for", "with", "from", "into", "onto", "upon",
        "about", "between", "through", "during", "without", "within",
        "my", "your", "our", "their", "his", "its",
        "and", "or", "but", "nor", "if", "whether", "because", "while", "although", "since",
        "which", "versus",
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

    static func endsSentence(_ token: String) -> Bool {
        guard let last = token.last, ".?!".contains(last) else { return false }
        return !abbreviations.contains(token.lowercased())
    }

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

        if options.postProcessingMode != .off {
            let corrected = SelfCorrectionDetector.applyDeterministicFallback(tokens.joined(separator: " "))
            tokens = corrected.split(whereSeparator: \.isWhitespace).map(String.init)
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

    static func isFiller(_ token: String, after previous: String? = nil) -> Bool {
        let word = DictationPolish.core(token)
        // ER, MM and UM may be technical abbreviations or units.
        if ["mm", "um", "ah"].contains(word.lowercased()), previous?.last?.isNumber == true { return false }
        return word != word.uppercased() && fillers.contains(word.lowercased())
    }

    private static func stripFillers(_ tokens: [String]) -> [String] {
        var out: [String] = []
        var capitalizeNext = false

        for token in tokens {
            if isFiller(token, after: out.last) {
                let trailing = token.suffix(1)
                if let last = out.last, last.hasSuffix(","),
                   ["a", "an", "the", "we", "is", "are", "has", "have", "should", "to", "and", "on"].contains(String(last.dropLast()).lowercased()) {
                    out[out.count - 1].removeLast()
                }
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
        let meaningful: Set<String> = ["had", "that", "do", "very", "really", "so", "too", "bye", "more"]
        var out: [String] = []
        for token in tokens {
            if let last = out.last?.lowercased(), ["a,", "an,"].contains(last),
               ["a", "an"].contains(token.lowercased()) {
                out.removeLast()
            }
            out.append(token)
            // A repeated phrase can straddle a hesitation comma, but not
            // a real sentence boundary or an intentional numeric sequence.
            for n in stride(from: min(5, out.count / 2), through: 1, by: -1) {
                let start = out.count - 2 * n
                let mid = start + n
                let first = out[start..<mid]
                let second = out[mid...]
                guard first.allSatisfy({ word in
                    word.allSatisfy { $0.isLetter || "'’,".contains($0) }
                }) else { continue }
                let keys = first.map { Vocabulary.letters($0) }
                guard keys == second.map({ Vocabulary.letters($0) }),
                      let head = keys.first, !head.isEmpty,
                      n > 1 || (!meaningful.contains(head) &&
                                 (first.last?.last != "," || ["i", "the", "a", "we", "it", "to"].contains(head)))
                else { continue }
                // A comma can separate two occurrences of a proper name
                // (for example, a city followed by its state).
                if n > 1, first.last?.hasSuffix(",") == true,
                   first.allSatisfy({ $0.first?.isUppercase == true }),
                   second.first?.first?.isUppercase == true { continue }
                let upper = out[start].first?.isUppercase == true
                out.removeSubrange(start..<mid)
                if upper { out[start] = capitalizeFirstLetter(out[start]) }
                break
            }
        }
        return out
    }

    private static func stripDiscourseFillers(_ tokens: [String]) -> [String] {
        var joined = tokens.joined(separator: " ")
        guard !joined.isEmpty else { return tokens }
        // An unfinished two-word start followed by an explicit restart
        // ("Open the, actually, do we ..."). Never discard a complete clause.
        joined = regexReplace(joined, pattern: #"(?i)(^|[.!?]\s+)[a-z]{2,}\s+(?:the|a|an),?\s+actually,\s+(?=(?:do|does|did|should|would|can|could|is|are|will)\b)"#, with: "$1Actually, ")
        // A parenthetical owns both commas. "Do you know, by any
        // chance" and "I'd like to" are ordinary speech, not hesitations.
        joined = regexReplace(joined, pattern: #"(?i),\s*(?:you know|like),\s+"#, with: " ")
        joined = regexReplace(joined, pattern: #"(?i)(^|[.!?]\s+)you know[,.]?\s+(?=for\b|and\b|but\b|i think\b|we should\b)"#, with: "$1")
        joined = regexReplace(joined, pattern: #"(?i)(^|[.!?]\s+)you know,\s+"#, with: "$1")
        joined = regexReplace(joined, pattern: #"(?i)(^|[.!?]\s+)like\s+(?=i['’]m\b|i want\b|we should\b|there['’]s\b)"#, with: "$1")
        joined = regexReplace(joined, pattern: #"(?i)\b(there (?:is|was)|there['’]s)\s+like\s+(?=an?\s)"#, with: "$1 ")
        joined = regexReplace(joined, pattern: #"(?i)\b(stop|start|keep)\s+like\s+(?=[a-z]{2,}ing\b)"#, with: "$1 ")
        // ASR sometimes omits both hesitation commas. Require a reporting
        // verb and a complete new clause. "You know the answer" stays intact.
        joined = regexReplace(joined, pattern: #"(?i)\b(I (?:think|guess|suppose|feel))[,]? you know[,]? (?=the [a-z]+ (?:is|was) that\b)"#, with: "$1 ")
        joined = regexReplace(joined, pattern: #"(?i:\b(match|use|open|check|follow)) like (?=[A-Z][\p{L}\p{N}]+['’]s\s)"#, with: "$1 ")
        // A trailing aside frequently becomes a standalone sentence when
        // the second recognizer treats a brief pause as a period.
        joined = regexReplace(joined, pattern: #"\. (I (?:guess|suppose|think|believe))\. (?=I |We |You |They |It |He |She )"#, with: ", $1. ")
        let sentenceStartsAfterFiller = joined.split(whereSeparator: \.isWhitespace).map(String.init)
        var cleaned: [String] = []
        var capNext = false
        var resumeObject = false
        for (i, tok) in sentenceStartsAfterFiller.enumerated() {
            let lower = tok.lowercased()
            let prevEndedSentence = cleaned.isEmpty || (cleaned.last?.last.map { ".?!".contains($0) } ?? false)
            // The ASR may close a question on a hesitation before its
            // object. Keep comparisons ("write like") and preferences.
            if ["like", "like,", "like?", "like."].contains(lower), !prevEndedSentence,
               let previous = cleaned.last, i + 1 < sentenceStartsAfterFiller.count,
               lower != "like" || previous.hasSuffix(",") || sentenceStartsAfterFiller[i + 1].lowercased() == "the",
               ["check", "compare", "explain", "find", "research", "review", "test"]
                .contains(DictationPolish.core(previous).lowercased()),
               ["the", "a", "an", "my", "our", "your", "their"].contains(sentenceStartsAfterFiller[i + 1].lowercased()) {
                if previous.hasSuffix(",") { cleaned[cleaned.count - 1].removeLast() }
                resumeObject = true
                continue
            }
            if (lower == "like," || lower == "basically,") && (cleaned.isEmpty || prevEndedSentence) {
                if prevEndedSentence { capNext = true }
                continue
            }
            var adjusted = resumeObject ? lowercaseFirstLetter(tok) : tok
            resumeObject = false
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
            guard tok.hasSuffix(".") || tok.hasSuffix("?"), !tok.hasSuffix("..") else { continue }
            guard !abbreviations.contains(tok.lowercased()) else { continue }
            let core = String(tok.dropLast())
            guard !core.isEmpty, !core.contains(".") else { continue }

            let next = out[i + 1]
            let bareCoreLower = core.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()")).lowercased()
            let bareNext = next.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()"))
            let bareNextLower = bareNext.lowercased()

            if ["anyway", "anyways"].contains(bareCoreLower) && (i == 0 || endsSentence(out[i - 1])) {
                out[i] = core + ","
                if !shouldKeepCapital(next) { out[i + 1] = lowercaseFirstLetter(next) }
                continue
            }

            // A clause beginning "if" can stand alone when it goes on to
            // give instructions or ask another question. A subordinate tail
            // without a main clause belongs to the preceding sentence.
            let conditional = ["if", "whether", "unless"].contains(bareNextLower)
            let wouldLike = bareCoreLower == "like" && i >= 2 && out[i - 2].lowercased() == "would"
                && (i == 2 || endsSentence(out[i - 3]))
            let interrupted = tok.hasSuffix("?") && ["the", "a", "an", "my", "your", "our"].contains(bareNextLower)
                && (wouldLike || ["check", "see", "send", "try", "use", "open", "review", "compare"].contains(bareCoreLower))
            if conditional || interrupted {
                let end = out[(i + 1)...].firstIndex(where: endsSentence) ?? out.count - 1
                let tail = out[(i + 1)...end]
                let separate = (tok.hasSuffix("?") && out[end].hasSuffix("?"))
                    || tail.dropLast().contains { $0.hasSuffix(",") || $0.hasSuffix(":") }
                    || (conditional && ["not", "so"].contains(tail.dropFirst().first?.lowercased() ?? ""))
                    || (conditional && tail.dropFirst().contains {
                        ["please", "let's", "let’s", "i'll", "i’ll", "we'll", "we’ll"].contains($0.lowercased())
                    })
                    || (interrupted && tail.dropFirst().contains {
                        finiteVerbIndicators.contains(DictationPolish.core($0).lowercased())
                    })
                if !separate && tail.count >= 2 && !out[end].hasSuffix("!") {
                    out[i] = core
                    out[i + 1] = lowercaseFirstLetter(next)
                    if tok.hasSuffix("?") && out[end].hasSuffix(".") {
                        out[end] = String(out[end].dropLast()) + "?"
                    }
                    continue
                }
            }
            guard tok.hasSuffix(".") else { continue }

            // Pattern A: dangling preposition/article/conjunction left before a period ("I want to. Be ...").
            let startsClause = ["i", "we", "you", "they", "it", "he", "she", "why", "how", "what", "when", "then",
                                "do", "can", "please", "let's", "let’s", "thanks", "yes", "no", "okay", "now", "next",
                                "wait", "stop", "go", "give", "try", "instead", "but", "so"].contains(bareNextLower)
            let previous = i > 0 ? out[i - 1].lowercased() : ""
            let article = ["the", "an", "a", "my", "our", "their", "your"].contains(bareNextLower)
            let stranded = !startsClause && (
                (["on", "in", "at", "by", "that"].contains(bareCoreLower) && (article || next.first?.isLowercase == true))
                || (["can", "could", "should", "would", "not", "also"].contains(bareCoreLower)
                    && i > 0 && !endsSentence(previous))
            )
            let participle = ["is", "are", "was", "were", "still"].contains(bareCoreLower)
                && (bareNextLower.hasSuffix("ing") || bareNextLower.hasSuffix("ed"))
            // An auxiliary followed by a predicate can belong to the
            // preceding subject. Avoid joining an inverted question.
            let splitSubject = ["is", "are", "was", "were"].contains(bareNextLower) && i + 2 < out.count
                && (["still", "already", "being", "not"].contains(out[i + 2].lowercased())
                    || out[i + 2].lowercased().hasSuffix("ing"))
            let splitQuestion = bareCoreLower == "you" && ["can", "could", "would", "will"].contains(previous)
                && !startsClause && bareNextLower != "and"
            let dangling = danglingBeforePeriodWords.contains(bareCoreLower)
                && !["but", "instead", "thanks", "let's", "let’s"].contains(bareNextLower)
            if dangling || stranded || participle || splitSubject || splitQuestion {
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
            let identifier = token.first?.isLowercase == true && token.dropFirst().contains(where: \.isUppercase)
            if expectCap && !startsPathOrDotfile && !identifier && !lowercaseTerms.contains(bareLower) {
                out[i] = capitalizeFirstLetter(token)
            }
            expectCap = endsSentence(token)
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
        return String(s[..<idx]) + s[idx].uppercased() + s[s.index(after: idx)...]
    }

    private static func lowercaseFirstLetter(_ s: String) -> String {
        guard let idx = s.firstIndex(where: { $0.isLetter || $0.isNumber }) else { return s }
        return String(s[..<idx]) + s[idx].lowercased() + s[s.index(after: idx)...]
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
            // A bare comment or list marker starts prose. Match the
            // entire line so "#" inside a sentence still means continuation.
            if "-*•/#".contains(last) {
                let line = trimmedBefore.split(whereSeparator: \.isNewline).last?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                if ["-", "*", "•", "--", "//", "///", "//!", "/*", "/**", "/*!"].contains(line)
                    || (line.count <= 6 && line.allSatisfy({ $0 == "#" })) { return false }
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
            if ".?!".contains(firstAfter), let last = out.last, ".?!".contains(last) {
                if !out.hasSuffix("..") { out.removeLast() }
            } else if out.hasSuffix(".") && !out.hasSuffix("..") {
                out.removeLast()
            } else if firstAfter == "," && out.hasSuffix(",") {
                out.removeLast()
            }
        }

        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A short noisy ASR window can echo a prompt instead of speech.
    /// Guard both the explicit labels and a phrase copied out of context.
    static func echoesPrompt(_ text: String, prompt: String, draft: String) -> Bool {
        guard !prompt.isEmpty else { return false }
        let candidate = normalizedWords(text)
        let spoken = normalizedWords(draft)
        if (text.localizedCaseInsensitiveContains("technical terms:") && !draft.localizedCaseInsensitiveContains("technical terms"))
            || (text.lowercased().hasPrefix("context:") && !draft.lowercased().hasPrefix("context:")) {
            return true
        }
        let context = normalizedWords(prompt)
        let copied = wordNGrams(candidate, n: 3)
            .intersection(wordNGrams(context, n: 3))
            .subtracting(wordNGrams(spoken, n: 3))
        if !copied.isEmpty && candidate.count > spoken.count + 1 { return true }
        if spoken.isEmpty && candidate.count >= 2 {
            let quoted = candidate.joined(separator: " ")
            return context.joined(separator: " ").contains(quoted)
        }
        return false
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

/// Resolve only the local phrase named by an explicit correction. In
/// particular "I mean", "sorry" and "never mind" are often ordinary prose.
enum SelfCorrectionDetector {
    private static let strong = [
        ["scratch", "that"], ["wait", "no"], ["no", "wait"], ["actually", "no"],
        ["no", "make", "it"], ["no", "make", "that"], ["make", "that"], ["or", "rather"], ["correction"],
    ]
    private static let tentative = [["i", "mean"], ["sorry"]]
    private static let days: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "today", "tomorrow", "yesterday",
    ]
    private static let numbers: Set<String> = [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty",
    ]

    private static func key(_ word: String) -> String {
        word.trimmingCharacters(in: .punctuationCharacters).lowercased()
    }

    static func hasSelfCorrectionCue(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).map { key(String($0)) }
        return words.indices.contains { i in
            (strong + tentative).contains { words[i...].starts(with: $0) }
        }
    }

    static func applyDeterministicFallback(_ text: String) -> String {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var i = 1
        while i + 1 < words.count {
            defer { i += 1 }
            let lookahead = words[i...].prefix(3).map(key)
            guard let cue = (strong + tentative).first(where: { lookahead.starts(with: $0) }) else { continue }
            let marked = words[i - 1].last.map { ",.!?;:–—".contains($0) } == true
            let weak = tentative.contains(cue)
            if weak || cue == ["make", "that"] || cue == ["correction"] {
                guard marked else { continue }
            }
            var j = i + cue.count
            if words[j...].prefix(2).map(key) == ["make", "it"] { j += 2 }
            guard j < words.count else { continue }
            let next = key(words[j])
            var first = i - 1
            let suffix = key(words[first])
            if first > 0 {
                let previous = key(words[first - 1])
                if (["am", "pm", "a.m", "p.m"].contains(suffix) &&
                    (numbers.contains(previous) || previous.first?.isNumber == true)) ||
                    (["morning", "afternoon", "evening", "night"].contains(suffix) && days.contains(previous)) {
                    first -= 1
                }
            }
            let before = key(words[first])
            let previous = first > 0 ? key(words[first - 1]) : ""
            let numberPair = (numbers.contains(before) || before.first?.isNumber == true)
                && (numbers.contains(next) || next.first?.isNumber == true)
            let dayPair = days.contains(before) && days.contains(next)
            let phrase = ["to", "for", "on", "at", "with", "from", "in", "by", "use", "using", "call"].contains(previous)
            // A correction can repeat the whole lead-in: "send it to
            // Martin, wait no, send it to Jane". Keep just one copy.
            if !weak && phrase && first >= 2 && words.count > j + 2 {
                var repeated = 0
                let maxLength = min(8, first, words.count - j - 1)
                for length in stride(from: maxLength, through: 2, by: -1) {
                    if words[(first - length)..<first].map(key) == words[j..<(j + length)].map(key) {
                        repeated = length
                        break
                    }
                }
                if repeated > 0 {
                    words.removeSubrange(first..<(j + repeated))
                    i = max(0, first - 1)
                    continue
                }
            }
            let namePair = words[first].first?.isUppercase == true && words[j].first?.isUppercase == true
                && !days.contains(before) && !days.contains(next)
                && (j + 1 == words.count || words[j].hasSuffix(",")
                    || ["and", "or", "instead", "on", "by", "at", "for", "to"].contains(key(words[j + 1])))
            let restart = ["i", "we", "you", "let's", "let’s", "please", "actually", "instead", "but", "and", "it", "that", "the"].contains(next)
            if dayPair || numberPair || (phrase && !restart && (!weak || namePair)) {
                // Replace the corrected phrase, retaining its verb and preposition.
                words.removeSubrange(first..<j)
                i = max(0, first - 1)
            } else if !weak && restart {
                // A new clause only cancels a short abandoned lead-in. Leave
                // complete statements intact when the intended span is unclear.
                var start = i - 1
                while start > 0 && !words[start - 1].hasSuffix(".") && !words[start - 1].hasSuffix("?")
                    && !words[start - 1].hasSuffix("!") { start -= 1 }
                if i - start <= 3 && ["for", "on", "at", "with", "to", "in"].contains(key(words[start])) {
                    words.removeSubrange(start..<j)
                    i = max(0, start - 1)
                }
            }
        }
        return words.joined(separator: " ")
    }
}

/// Detects spoken editing commands when text is currently selected and handles instant deterministic transforms.
enum SelectionCommandDetector {
    static func looksLikeCommand(_ spoken: String, selectedText: String) -> Bool {
        guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let clean = spoken.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        guard !clean.isEmpty else { return false }
        let wordCount = clean.split(whereSeparator: \.isWhitespace).count
        guard wordCount <= 22 else { return false }
        if tryDeterministicEdit(selected: selectedText, instruction: spoken) != nil { return true }
        if ["shorten", "polish", "proofread", "simplify", "summarize", "clean up", "fix", "rewrite", "rephrase",
            "fix spelling", "fix grammar", "fix punctuation", "fix typos"].contains(clean) { return true }
        // An ordinary imperative like "Add a meeting on Thursday" can be
        // the literal replacement. Require a specific reference to the
        // selection or an edit target actually present in the selection.
        let target = #"(?:this|it|the selection|the selected text)\b"#
        let instructions = [
            #"(?:rewrite|rephrase|shorten|summarize|clean up|translate|format|capitalize|polish|proofread|simplify|condense|refactor) "# + target,
            #"(?:turn|convert|change|replace|wrap) "# + target + #" (?:to|into|with|in|as)\b"#,
            #"make "# + target + #" (?:(?:much|a little|a bit) )?(?:more |less )?(?:concise|formal|casual|professional|polite|clear|clearer|friendly|friendlier|shorter|longer|direct|readable|a list|bullet points|an? (?:email|message))\b"#,
            #"fix "# + target + #"(?:$| (?:grammar|spelling|punctuation|typos|sentence|paragraph)\b)"#,
            #"(?:add|remove|delete|drop) .+ (?:to|from) (?:this|the selection|the selected text)$"#,
        ]
        return instructions.contains { clean.range(of: #"^(?:please )?"# + $0, options: .regularExpression) != nil }
    }

    static func tryDeterministicEdit(selected: String, instruction: String) -> String? {
        let trimmed = selected
        guard !trimmed.isEmpty else { return nil }
        var spoken = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if let prefix = spoken.range(of: #"^please,?\s+"#, options: [.regularExpression, .caseInsensitive]) {
            spoken.removeSubrange(prefix)
        }
        let cleanInst = spoken.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()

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
            if cleanInst.hasPrefix(verb), let sepRange = cleanInst.range(of: sep),
               cleanInst.distance(from: cleanInst.startIndex, to: sepRange.lowerBound) > verb.count {
                let target = String(cleanInst[cleanInst.index(cleanInst.startIndex, offsetBy: verb.count)..<sepRange.lowerBound])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                // Preserve original casing of `replacement` from `instruction`
                if let origSep = spoken.range(of: sep, options: .caseInsensitive) {
                    let replacement = String(spoken[origSep.upperBound...])
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,?!\"'")))
                    guard !target.isEmpty, !replacement.isEmpty else { return nil }
                    // In a rename, "this" refers to the selected identifier.
                    // Do not rename an unrelated occurrence of "this" in a
                    // larger snippet, or strip indentation from the selection.
                    if verb == "rename ", ["it", "this", "the selection", "the selected text"].contains(target) {
                        let name = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                              let range = trimmed.range(of: name) else { return nil }
                        return trimmed.replacingCharacters(in: range, with: formatReplacement(replacement, like: name))
                    }
                    // The speller may have already turned "user ID" into
                    // "user_id". Match the identifier in the selection and
                    // follow its style in either case. Never rename a
                    // substring of another identifier or interpret "$1".
                    let parts = identifierWords(from: target)
                    var variants = [target]
                    if parts.count > 1 && target.contains(" ") {
                        variants += [parts.joined(separator: "_"), parts.joined()]
                    }
                    for variant in variants {
                        let pattern = #"(?<![\p{L}\p{N}_])"# + NSRegularExpression.escapedPattern(for: variant)
                            + #"(?![\p{L}\p{N}_])"#
                        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
                        let range = NSRange(trimmed.startIndex..., in: trimmed)
                        let matches = regex.matches(in: trimmed, range: range)
                        guard !matches.isEmpty else { continue }
                        var edited = trimmed
                        for match in matches.reversed() {
                            guard let span = Range(match.range, in: edited) else { return nil }
                            let original = String(edited[span])
                            let value = formatReplacement(replacement, like: original)
                            edited.replaceSubrange(span, with: value)
                        }
                        return edited
                    }
                }
            }
        }
        return nil
    }

    private static func formatReplacement(_ value: String, like original: String) -> String {
        guard value.contains(" "), value.allSatisfy({ $0.isLetter || $0.isNumber || $0.isWhitespace }),
              original.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return value }
        let parts = identifierWords(from: value)
        if original.contains("_") {
            let result = parts.joined(separator: "_")
            return original == original.uppercased() ? result.uppercased() : result.lowercased()
        }
        guard let first = parts.first, original.contains(where: \.isLowercase),
              original.dropFirst().contains(where: \.isUppercase) else { return value }
        let head = original.first?.isLowercase == true ? first.lowercased() : first.capitalized
        return head + parts.dropFirst().map {
            $0 == $0.uppercased() && original.hasSuffix($0) ? $0 : $0.capitalized
        }.joined()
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
