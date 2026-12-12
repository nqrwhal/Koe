import Foundation

/// The language model proposes punctuation. Rebuild from the actual dictation
/// so a short completion, paraphrase or an answer to a question can't replace it.
enum DictationPolish {
    private static let punctuation = ".,?!;:"

    static func shouldRun(_ text: String, options: TuningOptions) -> Bool {
        guard options.engineMode == .hybrid, options.postProcessingMode != .off,
              options.smartPunctuationCleanup, !text.isEmpty else { return false }
        if options.postProcessingMode == .alwaysLLM { return true }
        // Short, already-punctuated answers don't need a generation.
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.count > 3 || text.last.map { !".?!".contains($0) } == true
            || text.dropLast().contains(where: { ",.!?".contains($0) })
    }

    /// Bound the prompt and decoder work on long recordings. Prefer complete
    /// sentences and never let an artificial window acquire a final period.
    static func windows(_ text: String, limit: Int = 48) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace)
        var chunks: [String] = []
        var start = 0
        for i in words.indices {
            let count = i + 1 - start
            let boundary = count >= 16 && TextCleaner.endsSentence(String(words[i]))
            if boundary || count >= limit || i == words.count - 1 {
                chunks.append(words[start...i].joined(separator: " "))
                start = i + 1
            }
        }
        return chunks
    }

    static func core(_ token: String) -> String {
        guard let last = token.last, punctuation.contains(last), token.count > 1,
              !token.hasSuffix("..") else { return token }
        return String(token.dropLast())
    }

    private static let wh: Set<String> = ["when", "where", "why", "how", "what", "who", "which", "whose"]
    private static let auxiliaries: Set<String> = [
        "can", "could", "would", "should", "will", "did", "do", "does", "are", "is", "was", "were",
        "have", "has", "had", "am", "may", "might", "shall",
    ]
    private static let subjects: Set<String> = ["i", "we", "you", "they", "he", "she", "it", "there", "this", "that"]

    /// Positive evidence for adding a question mark. Don't treat an
    /// embedded question ("tell me when it is") as an inverted one.
    private static func isQuestion(_ sentence: ArraySlice<String>) -> Bool {
        for i in sentence.indices {
            guard i == sentence.startIndex || sentence[i - 1].hasSuffix(",") else { continue }
            let offset = wh.contains(key(sentence[i])) ? 1 : 0
            guard i + offset + 1 < sentence.endIndex else { continue }
            let verb = key(sentence[i + offset]), subject = key(sentence[i + offset + 1])
            if ["do", "have"].contains(verb) && ["it", "this", "that"].contains(subject) { continue }
            if subjects.contains(subject) && (auxiliaries.contains(verb) || (offset == 1 && verb.hasSuffix("n't"))) {
                return true
            }
        }
        return false
    }

    /// A recognizer may attach the next question's intonation to a request
    /// or a reported question. Keep ambiguous short questions and tags.
    static func isStatement(_ sentence: ArraySlice<String>) -> Bool {
        guard sentence.count >= 3, let last = sentence.last, !isQuestion(sentence) else { return false }
        let words = sentence.map(key)
        if ["right", "okay", "ok", "correct", "yeah", "no"].contains(key(last)) { return false }
        // Keep a separate direct question after an introduction, even if
        // its subject isn't a pronoun ("Tell me, where is the exit?").
        if let comma = sentence.lastIndex(where: { $0.hasSuffix(",") }), comma < sentence.endIndex - 1 {
            let next = key(sentence[comma + 1])
            if wh.contains(next) || auxiliaries.contains(next) || next.hasSuffix("n't") { return false }
        }
        if sentence.dropLast().suffix(3).contains(where: { $0.hasSuffix(",") }) &&
            words.suffix(3).contains(where: { $0.hasSuffix("n't") || wh.contains($0) }) { return false }
        let head = words[0]
        if head == "i", ["like", "prefer", "love", "want", "think", "believe"].contains(words[1] == "really" ? words[2] : words[1]) {
            return true
        }
        let lead = words.prefix(8).joined(separator: " ") + " "
        if ["tell me ", "let me know ", "find out ", "let's ", "please ", "i wonder ",
            "i don't know ", "i have no idea ", "i'd like to ", "i'm asking ",
            "we need to ", "we should ", "i was wondering ", "the question is ", "the real question is "]
            .contains(where: { lead.hasPrefix($0) }) { return true }
        if head == "what", subjects.contains(String(words[1].prefix { $0 != "'" })) || words[1] == "matters" {
            return words.dropFirst(2).contains(where: { ["is", "was", "are", "were"].contains($0) })
        }
        return false
    }

    static func finish(_ text: String) -> String {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var start = 0
        for i in words.indices {
            let end = words[i]
            let complete = TextCleaner.endsSentence(end)
            guard complete || i == words.count - 1 else { continue }
            defer { start = i + 1 }
            let sentence = words[start...i]
            if end.hasSuffix("?"), isStatement(sentence) {
                words[i] = core(end) + "."
                continue
            }
            guard let last = end.last, (complete && last == ".") || last.isLetter || last.isNumber,
                  !end.hasSuffix("..") else { continue }
            if isQuestion(sentence) {
                words[i] = core(end) + "?"
            } else if !complete, sentence.count >= 5, end.allSatisfy(\.isLetter),
                      !sentence.contains(where: { $0.hasPrefix("--") || $0.hasPrefix("/") }) {
                words[i].append(".")
            }
        }
        return words.joined(separator: " ")
    }

    private static func key(_ token: String) -> String {
        core(token).lowercased().replacingOccurrences(of: "’", with: "'")
    }

    /// Restrict optional deletions to an interjection between two words.
    /// Comparisons ("looks like") and preferences ("I'd like") are content.
    private static func hesitation(at i: Int, in keys: [String]) -> Bool {
        guard keys[i] == "like", i > 0, i + 1 < keys.count else { return false }
        let previous = keys[i - 1], next = keys[i + 1]
        if ["stop", "start", "keep"].contains(previous) { return next.hasSuffix("ing") }
        if previous == "match" { return next.hasSuffix("'s") }
        if ["to", "just", "also"].contains(previous) {
            return ["see", "get", "make", "try", "find", "keep", "check", "go", "add", "use", "do", "fix"].contains(next)
        }
        return false
    }

    static func apply(
        _ candidate: String, to original: String, removeFillers: Bool,
        preservedTerms: Set<String>, initial: Bool = true, final: Bool = true
    ) -> String {
        let source = original.split(whereSeparator: \.isWhitespace).map(String.init)
        let proposed = candidate.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !source.isEmpty, !proposed.isEmpty, proposed.count <= source.count + 2 else { return original }
        let keys = source.map(key)
        let pairs = Disagreements.match(keys, proposed.map(key))
        // Drop a truncated completion, stray answer or paraphrase. For a
        // small substitution, use punctuation only at intact boundaries.
        guard pairs.count * 5 >= source.count * 4, let end = pairs.last,
              end.0 == source.count - 1, end.1 == proposed.count - 1 else { return original }
        let indices = Dictionary(uniqueKeysWithValues: pairs)
        var result: [String] = []
        for i in source.indices {
            let token = source[i]
            let word = core(token)
            let oldMark = String(token.dropFirst(word.count))
            let j = indices[i]
            if j == nil, removeFillers, hesitation(at: i, in: keys),
               let left = indices[i - 1], indices[i + 1] == left + 1 { continue }

            let suggestion = j.map { proposed[$0] } ?? token
            let body = core(suggestion)
            var mark = String(suggestion.dropFirst(body.count))
            let last = i + 1 == source.count
            let next = last ? "" : keys[i + 1]
            // Don't manufacture a new question at an internal hesitation.
            // A genuine question can still precede another sentence here.
            if mark == "?", oldMark != "?", !last && oldMark != "." {
                let begin = source[..<i].lastIndex(where: TextCleaner.endsSentence).map { $0 + 1 } ?? 0
                if !isQuestion(source[begin...i]) && !wh.contains(keys[begin]) { mark = oldMark }
            }
            let intact = j.map { last || indices[i + 1] == $0 + 1 } ?? false
            let nextClause = ["i", "we", "they", "you", "he", "she", "it", "then", "next", "now", "please"].contains(next)
            let shortAnswer = i >= 1 && (i == 1 || TextCleaner.endsSentence(source[i - 2]))
                && ["i", "we", "you", "they"].contains(keys[i - 1])
                && ["can", "could", "should", "would", "do", "did", "will"].contains(keys[i])
            let protectedBreak = oldMark == "." && (
                !TextCleaner.endsSentence(token)
                || (word.contains(".") && nextClause)
                || (["don't", "can't", "won't", "no"].contains(keys[i]) && (i == 0 || TextCleaner.endsSentence(source[i - 1])))
                || ["thanks", "wait", "let's", "please"].contains(next)
                || shortAnswer
            )
            if protectedBreak || !intact || ["?", "!", ":", ";"].contains(oldMark) ||
                (oldMark == "," && nextClause && ["sorry", "yes", "no", "thanks", "well"].contains(keys[i])) ||
                (oldMark == "." && nextClause && mark != "?" &&
                 (["that", "it", "this", "there"].contains(keys[i]) ||
                  (i > 0 && keys[i - 1] == "i" && ["guess", "think", "suppose", "believe"].contains(keys[i])))) ||
                (last && (!final || mark.isEmpty || mark == ",")) {
                mark = oldMark
            }
            // Preserve exact spelling, case-sensitive identifiers, paths,
            // currency, contractions, and punctuation within a token.
            let startsSentence = result.last.map(TextCleaner.endsSentence) ?? initial
            let lexical = word.allSatisfy { $0.isLetter || $0 == "'" || $0 == "’" }
            let canChangeCase = lexical && !word.dropFirst().contains(where: \.isUppercase)
                && !preservedTerms.contains(word.lowercased())
            var restored = word
            if keys[i] == "i" || keys[i].hasPrefix("i'") {
                restored = "I" + word.dropFirst()
            } else if canChangeCase && startsSentence {
                restored = word.prefix(1).uppercased() + word.dropFirst()
            } else if canChangeCase && body.first?.isLowercase == true && i > 0
                        && TextCleaner.endsSentence(source[i - 1]) && !startsSentence {
                restored = word.prefix(1).lowercased() + word.dropFirst()
            }
            result.append(restored + mark)
        }
        return result.joined(separator: " ")
    }
}
