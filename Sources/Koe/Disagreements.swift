import Foundation

/// Lines up Qwen's transcript (B: verbatim, strong formatting/numbers) against the base ANE
/// transcript (A: Parakeet Unified or Bark 3.0 Clean) word by word. Fillers and repeats only B has
/// are dropped, numbers spelled differently ("twenty thirty-two", "2032") count as agreeing, and
/// punctuation/casing glitches on agreed words are reconciled rather than blindly taking B.
/// Remaining differences, plus spans where B nearly spells a vocabulary term, go to the Fuser LLM
/// sentence by sentence, and ``merge(_:into:)`` restricts the LLM's edits strictly to those spans.
struct Disagreements {
    struct Sentence {
        let a: String  // with the alternative reading at each choice
        let b: String  // base-cleaned reading
        let disputed: Bool
        /// Both readings of every disputed span, for picking relevant vocabulary.
        let disputedText: String
        fileprivate let slots: [Slot]

        /// Coalesce runs with the same alternatives. An editor can choose
        /// a complete reading without generating the surrounding sentence.
        var readings: [(heard: String, alternative: String)] {
            var runs: [(String, String)] = []
            for slot in slots {
                if runs.last?.1 == slot.alternative {
                    runs[runs.count - 1].0 += " " + slot.text
                } else {
                    runs.append((slot.text, slot.alternative))
                }
            }
            return runs
        }
    }

    /// One of the aligned words, marked by whether the recognizers disagreed there.
    fileprivate struct Slot {
        let text: String
        let disputed: Bool
        var alternative = ""  // A's reading of the disputed span this slot belongs to
    }

    /// Keeps Fuser's answer only where the recognizers disagreed. Words both of them heard come
    /// back as aligned, and nothing is added between them or dropped.
    static func merge(_ fused: String, into group: some Sequence<Sentence>, vocabulary: [String] = []) -> String {
        let cleanedFused = TextCleaner.repairMidWordPunctuation(TextCleaner.stripReasoningArtifacts(fused))
        let slots = group.flatMap(\.slots)
        let words = cleanedFused.split(whereSeparator: \.isWhitespace).map(String.init)
        let pairs = match(slots.map { key($0.text) }, words.map(key))
        var out: [String] = []
        var s = 0, w = 0
        for (ms, mw) in pairs + [(slots.count, words.count)] {
            // Between two matches: slots s..<ms that Fuser didn't keep, and words w..<mw it wrote instead.
            let gap = slots[s..<ms]
            let answer = Array(words[w..<mw])
            let qwen = gap.filter(\.disputed).map(\.text).filter { !$0.isEmpty }
            var altSpans: [String] = []
            for slot in gap where slot.disputed && altSpans.last != slot.alternative { altSpans.append(slot.alternative) }
            let alt = altSpans.joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)
            // A short answer can be a truncated generation. Never let a
            // replacement swallow an agreed anchor or invent extra words.
            let supported = Set((qwen + alt).map(key))
            let respelled = sameJoinedLetters(answer, qwen) || sameJoinedLetters(answer, alt)
            let spelling = key(answer.joined())
            let vocabMatch = !spelling.isEmpty && vocabulary.contains { key($0) == spelling }
                && [qwen, alt].contains { reading in
                    let heard = key(reading.joined())
                    return !heard.isEmpty && (Vocabulary.similarity(heard, spelling) >= 0.66
                        || Vocabulary.phoneticKey(heard) == Vocabulary.phoneticKey(spelling))
                }
            let supportedWords = answer.count >= min(qwen.count, alt.count)
                && answer.count <= max(qwen.count, alt.count)
                && answer.allSatisfy { supported.contains(key($0)) }
            if !answer.isEmpty, !gap.isEmpty, gap.allSatisfy(\.disputed),
               respelled || vocabMatch || supportedWords, !clipsEnding(qwen, with: answer) {
                out += answer
            } else {
                out += gap.map(\.text)
            }
            if ms < slots.count { out.append(slots[ms].disputed ? words[mw] : slots[ms].text) }
            s = ms + 1
            w = mw + 1
        }
        return out.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// A vote for the first token of a shorter word can erase the rest
    /// of a phrase at a sentence boundary. Preserve the complete reading
    /// if the substitute shares its opening but loses at least half the
    /// letters. Acronyms and numbers may legitimately be much shorter.
    private static func clipsEnding(_ phrase: [String], with answer: [String]) -> Bool {
        guard answer.count == 1, phrase.count > 1, let last = phrase.last,
              TextCleaner.endsSentence(last), let word = answer.first,
              word.contains(where: \.isLowercase), !word.contains(where: \.isNumber) else { return false }
        let start = key(phrase[0]), replacement = key(word)
        return start.count >= 3 && replacement.hasPrefix(start)
            && replacement.count * 2 <= key(phrase.joined()).count
    }

    private enum Piece {
        case word(String)
        /// `alternative`: A's words, or the vocabulary term for a near miss. `fallback`: B's words.
        case choice(alternative: String, fallback: String, trailing: String)
        /// Agreed ordinary English word that phonetically matches a non-English context term ("image" vs "Immich").
        /// Both recognizers keep `heard`, while Fuser decides semantically whether `candidate` fits better.
        case homophoneHint(heard: String, candidate: String, trailing: String)
    }

    private(set) var choiceCount = 0
    private var pieces: [Piece] = []


    /// Words after a lowercase continuation boundary where a mid-clip period is genuinely spurious.
    private static let midClauseContinuationWords: Set<String> = [
        "and", "or", "but", "for", "with", "to", "of", "in", "on", "at", "from", "by",
        "about", "into", "that", "which", "because", "while", "than", "as",
    ]

    /// Function words after which ASR models frequently insert spurious pause commas.
    private static let commaProneFunctionWords: Set<String> = [
        "on", "in", "at", "to", "for", "with", "from", "by", "of", "about", "into", "onto", "upon",
        "through", "during", "between", "among", "against", "without", "within", "some", "any",
        "every", "no", "the", "a", "an", "this", "that", "these", "those", "my", "your", "our",
        "their", "his", "her", "its", "and", "or", "but", "nor", "yet", "is", "are", "was", "were",
        "be", "been", "being", "have", "has", "had", "do", "does", "did", "can", "could", "will",
        "would", "should", "may", "might", "must", "like", "very", "really", "just", "quite",
    ]

    init(
        a: String,
        b: String,
        terms: [String],
        contextTerms: [String] = [],
        baseHasNativePunctuation: Bool = true,
        qwenHadContext: Bool = false,
        removeFillers: Bool = true,
        collapseStutters: Bool = true
    ) {
        let cleanA = TextCleaner.repairMidWordPunctuation(a)
        let cleanB = TextCleaner.repairMidWordPunctuation(b)
        let aWords = cleanA.split(whereSeparator: \.isWhitespace).map(String.init)
        let bWords = cleanB.split(whereSeparator: \.isWhitespace).map(String.init)
        let pairs = Self.match(aWords.map(Self.key), bWords.map(Self.key))

        var i = 0, j = 0
        var lastEmittedWord: String?

        for (mi, mj) in pairs + [(aWords.count, bWords.count)] {
            func heard(_ span: ArraySlice<String>) -> [String] {
                span.indices.compactMap { i in
                    let word = span[i]
                    let previous = i > span.startIndex ? span[i - 1] : lastEmittedWord
                    guard !Self.key(word).isEmpty,
                          !(removeFillers && TextCleaner.isFiller(word, after: previous)) else { return nil }
                    return word
                }
            }
            let gapA = heard(aWords[i..<mi])
            let gapB = heard(bWords[j..<mj])
            if !gapA.isEmpty && !gapB.isEmpty && Numbers.same(gapA, gapB) {
                // "twenty thirty-two" and "2032" agree: keep the form with digits.
                let chosen = Numbers.digits(gapA) > Numbers.digits(gapB) ? Array(gapA) : gapB
                var numbered = chosen
                if let last = numbered.last, Self.trailingPunct(last).isEmpty,
                   let mark = gapB.last?.last, ".?!".contains(mark) {
                    numbered[numbered.count - 1].append(mark)
                }
                pieces += numbered.map(Piece.word)
                lastEmittedWord = numbered.last
            } else if !gapA.isEmpty && !gapB.isEmpty && Self.sameJoinedLetters(gapA, gapB) {
                // Hyphenated / split-compound agreement ("on-device" vs "on device,", "built-in" vs "built in"):
                // avoid an unnecessary LLM call and prefer the hyphenated compound without spurious mid-phrase comma.
                let aJoined = gapA.joined(separator: " ")
                let bJoined = gapB.joined(separator: " ")
                let preferA = (gapA.count == 1 && aJoined.contains("-"))
                    || (baseHasNativePunctuation && Self.trailingPunct(bJoined) == "," && Self.trailingPunct(aJoined).isEmpty)
                let chosen: [String]
                if preferA {
                    var arr = Array(gapA)
                    let trailB = Self.trailingPunct(bJoined)
                    if (trailB == "." || trailB == "?" || trailB == "!"),
                       let last = arr.last, Self.trailingPunct(last).isEmpty
                    {
                        arr[arr.count - 1] = last + trailB
                    }
                    chosen = arr
                } else {
                    chosen = gapB
                }
                pieces += chosen.map(Piece.word)
                lastEmittedWord = chosen.last
            } else if gapA.isEmpty || gapB.isEmpty {
                // Only one recognizer heard these words. Silence from the
                // other isn't evidence against them (especially at an edge
                // or between repeated phrases). Keep the audio evidence
                // even when the text model is unavailable or stops early.
                let words = gapB.isEmpty ? gapA : gapB
                let restart = collapseStutters && Self.isRestart(
                    words, previous: lastEmittedWord, next: mj < bWords.count ? bWords[mj] : nil
                )
                if !restart, !words.isEmpty {
                    pieces += words.map(Piece.word)
                    lastEmittedWord = words.last
                }
            } else {
                if qwenHadContext, !gapA.isEmpty, !gapB.isEmpty,
                   let canonicalB = Self.canonicalContextMatch(gapB: gapB, gapA: Array(gapA), contextTerms: contextTerms)
                {
                    pieces += canonicalB.map(Piece.word)
                    lastEmittedWord = canonicalB.last
                } else {
                    addChoice(a: gapA.joined(separator: " "), b: gapB)
                    lastEmittedWord = gapB.last ?? gapA.last
                }
            }
            if mj < bWords.count {
                let nextWordA = (mi + 1 < aWords.count) ? aWords[mi + 1] : nil
                let nextIsLowerA = nextWordA?.first?.isLowercase ?? false
                let nextStartsUpperA = nextWordA?.first?.isUppercase ?? false
                let nextWordLowerA = nextWordA?
                    .trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:\"'()"))
                    .lowercased() ?? ""
                let nextIsDroppedFillerB = removeFillers && mj + 1 < bWords.count && TextCleaner.isFiller(bWords[mj + 1])
                var word = Self.chooseAgreedWord(
                    a: aWords[mi],
                    b: bWords[mj],
                    prevWord: lastEmittedWord,
                    nextIsLowerA: nextIsLowerA,
                    nextStartsUpperA: nextStartsUpperA,
                    nextWordLowerA: nextWordLowerA,
                    nextIsDroppedFillerB: nextIsDroppedFillerB,
                    aContinues: mi + 1 < aWords.count,
                    isNearEnd: mj >= bWords.count - 2,
                    isMidClip: mj < bWords.count - 1,
                    baseHasNativePunctuation: baseHasNativePunctuation
                )
                // A single question mark needn't override an explicit
                // statement in the other reading. Both sides can be wrong.
                if word.hasSuffix("?"), aWords[mi].hasSuffix("?") != bWords[mj].hasSuffix("?") {
                    let start = bWords[..<mj].lastIndex(where: TextCleaner.endsSentence).map { $0 + 1 } ?? 0
                    if DictationPolish.isStatement(bWords[start...mj]) {
                        word = String(word.dropLast()) + "."
                    }
                }
                // The continuous reading spans the pause. Trust its boundary
                // only when both sides agree on the next connecting word.
                if word.hasSuffix("?"), !TextCleaner.endsSentence(aWords[mi]),
                   nextIsLowerA, mj + 1 < bWords.count, Self.key(bWords[mj + 1]) == nextWordLowerA,
                   ["the", "a", "an", "whether", "if", "to", "and", "of"].contains(Self.key(word)) {
                    word.removeLast()
                }
                pieces.append(.word(word))
                lastEmittedWord = word
            }
            i = mi + 1
            j = mj + 1
        }
        markNearMisses(terms: terms, contextTerms: contextTerms, qwenHadContext: qwenHadContext)
    }

    /// A second attempt at a phrase, heard by just one recognizer:
    /// "if [they if] the tests" or "prompt [the prompt] me". Only a
    /// short function-word fragment can be abandoned this way.
    private static func isRestart(_ words: [String], previous: String?, next: String?) -> Bool {
        guard (2...3).contains(words.count), let previous, let next,
              !([previous] + words).contains(where: { $0.last.map { "?!".contains($0) } == true }) else { return false }
        let fragments: Set<String> = ["a", "an", "the", "my", "your", "our", "i", "we", "they", "it", "to"]
        let keys = words.map(key)
        // An ASR window can end between an abandoned subject and its
        // restart, e.g. "if they. If the jobs finish...".
        let subjectRestart = ["if", "when", "because", "unless", "while"].contains(key(previous))
            && keys.last == key(previous) && !previous.hasSuffix(".")
        guard subjectRestart || !([previous] + words).contains(where: { $0.hasSuffix(".") }) else { return false }
        let again = keys.last == key(previous) && keys.dropLast().allSatisfy(fragments.contains)
        let before = keys.first == key(next) && keys.dropFirst().allSatisfy(fragments.contains)
        return again || before
    }

    private static func canonicalContextMatch(gapB: [String], gapA: [String], contextTerms: [String]) -> [String]? {
        guard !contextTerms.isEmpty else { return nil }
        let lettersB = Vocabulary.letters(gapB.joined(separator: " "))
        let lettersA = Vocabulary.letters(gapA.joined(separator: " "))
        guard !lettersB.isEmpty, !lettersA.isEmpty else { return nil }

        guard let matchedTerm = contextTerms.first(where: { Vocabulary.letters($0) == lettersB }) else {
            return nil
        }
        // If A also matches a context term, let Fuser arbitrate.
        if contextTerms.contains(where: { Vocabulary.letters($0) == lettersA }) {
            return nil
        }

        let phoneticMatch = Vocabulary.phoneticKey(gapA.joined(separator: " ")) == Vocabulary.phoneticKey(matchedTerm)
        let simClose = Vocabulary.similarity(lettersA, lettersB) >= 0.45
        let nonDictMishearing = gapA.count == 1 && gapB.count == 1
            && !Vocabulary.isDictionaryWord(lettersA)
            && abs(lettersA.count - lettersB.count) <= 3
        guard phoneticMatch || simClose || nonDictMishearing else { return nil }

        let termWords = matchedTerm.split(whereSeparator: \.isWhitespace).map(String.init)
        let leading = String(gapB.first!.prefix(while: { !$0.isLetter && !$0.isNumber }))
        let trailing = trailingPunct(gapB.last!)
        if termWords.count <= 1 {
            return [leading + matchedTerm + trailing]
        }
        var out = termWords
        out[0] = leading + out[0]
        out[out.count - 1] = out[out.count - 1] + trailing
        return out
    }

    /// Reconciles casing and punctuation when both recognizers heard the exact same word.
    private static func chooseAgreedWord(
        a: String,
        b: String,
        prevWord: String?,
        nextIsLowerA: Bool,
        nextStartsUpperA: Bool,
        nextWordLowerA: String,
        nextIsDroppedFillerB: Bool,
        aContinues: Bool,
        isNearEnd: Bool,
        isMidClip: Bool,
        baseHasNativePunctuation: Bool
    ) -> String {
        // Guard against any residual intra-word punctuation.
        let safeB = hasMidWordPunctuation(b) ? TextCleaner.repairMidWordPunctuation(b) : b
        let safeA = hasMidWordPunctuation(a) ? TextCleaner.repairMidWordPunctuation(a) : a

        // 1. Choose base word spelling/casing.
        var chosenCore = stripOuterPunct(safeB)
        let coreA = stripOuterPunct(safeA)
        let coreB = chosenCore

        let aHasDistinctiveCase = coreA != coreA.lowercased() && coreA != coreA.capitalized
        let bHasDistinctiveCase = coreB != coreB.lowercased() && coreB != coreB.capitalized
        let afterSentenceEnd = prevWord?.last.map { ".?!".contains($0) } ?? true

        if aHasDistinctiveCase && !bHasDistinctiveCase {
            chosenCore = coreA
        } else if !afterSentenceEnd && !bHasDistinctiveCase && coreB.first?.isUppercase == true && coreA.first?.isLowercase == true {
            // Qwen randomly capitalized a mid-sentence word ("And Finally," or after a suppressed rogue ".") that A kept lowercase.
            chosenCore = coreA
        } else if afterSentenceEnd && coreB.first?.isLowercase == true && coreA.first?.isUppercase == true && !aHasDistinctiveCase {
            chosenCore = coreA
        }

        // Preserve hyphenated compounds when A has a hyphen ("on-device") and B split or kept it unhyphenated.
        if coreA.contains("-") && !coreB.contains("-") && key(coreA) == key(coreB) {
            chosenCore = coreA
        }

        // 2. Choose leading/trailing punctuation.
        let leadB = String(safeB.prefix(while: { !$0.isLetter && !$0.isNumber && $0 != "." }))
        let trailA = trailingPunct(safeA)
        var trailB = trailingPunct(safeB)
        let lowerCore = coreB.lowercased()

        // Mid-clip period truncation guard: only drop B's period on dangling function words
        // ("to.", "we.") or tight mid-clause continuations; never downgrade B's clean sentence
        // break to A's comma splice ("hour or so. Previously" must stay a period).
        if aContinues != isMidClip {
            // Only the longer reading knows whether this was a break.
            // "Check the backup." / "Check the backup before leaving."
            if aContinues { trailB = trailA }
        } else if trailA == "?" && (trailB == "." || trailB.isEmpty) {
            trailB = "?"
        } else if !isMidClip && trailB.isEmpty && [".", "!"].contains(trailA) {
            trailB = trailA
        } else if isMidClip && trailB == "." && ![".", "?", "!"].contains(trailA) {
            if commaProneFunctionWords.contains(lowerCore)
                || (baseHasNativePunctuation && nextIsLowerA && midClauseContinuationWords.contains(nextWordLowerA))
            {
                trailB = ""
            }
        } else if isMidClip && trailA == "." && (trailB == "," || trailB.isEmpty) &&
                    nextStartsUpperA && !commaProneFunctionWords.contains(lowerCore) {
            // Preserve A's clean sentence boundary when B slipped in a comma splice ("adding commas. We should").
            trailB = "."
        }

        // Spurious comma filter: B put "," where A had none.
        if trailB == "," && trailA.isEmpty {
            if commaProneFunctionWords.contains(lowerCore) || nextIsDroppedFillerB {
                // Avoid orphaned filler commas like "now, um, seeing" -> "now seeing".
                trailB = ""
            } else if baseHasNativePunctuation && nextIsLowerA &&
                        ["of", "to", "into", "onto", "out"].contains(nextWordLowerA) &&
                        !["first", "second", "finally", "also", "now", "well", "so"].contains(lowerCore) {
                // Keep a following particle or complement attached when
                // only the second reading heard a pause ("log, out").
                trailB = ""
            } else if baseHasNativePunctuation && (isNearEnd || prevWord == nil) {
                // Parakeet Unified rarely misses real pauses near start/end; Qwen often inserts hesitation commas ("on device, dictation").
                trailB = ""
            }
        }

        return leadB + chosenCore + trailB
    }

    private static func sameJoinedLetters(_ a: [String], _ b: [String]) -> Bool {
        let ja = a.map(key).joined()
        let jb = b.map(key).joined()
        return !ja.isEmpty && ja == jb
    }

    private static func hasMidWordPunctuation(_ word: String) -> Bool {
        TextCleaner.hasMidWordPunctuation(word)
    }

    private static func stripOuterPunct(_ word: String) -> String {
        var s = word
        while let first = s.first, !first.isLetter && !first.isNumber && first != "." {
            s.removeFirst()
        }
        while let last = s.last, ".,?!;:\"'()".contains(last) {
            s.removeLast()
        }
        return s.isEmpty ? word : s
    }

    private static func trailingPunct(_ word: String) -> String {
        String(word.reversed().prefix(while: { ".,?!;:\"'()".contains($0) }).reversed())
    }

    func sentences() -> [Sentence] {
        var result: [Sentence] = []
        var a: [String] = [], b: [String] = [], slots: [Slot] = [], disputedText: [String] = []
        var disputed = false
        func flush() {
            if !b.isEmpty || !a.isEmpty {
                result.append(Sentence(a: a.joined(separator: " "), b: b.joined(separator: " "), disputed: disputed,
                                       disputedText: disputedText.joined(separator: " "), slots: slots))
            }
            a = []; b = []; slots = []; disputedText = []; disputed = false
        }
        for piece in pieces {
            switch piece {
            case .word(let w):
                a.append(w); b.append(w)
                slots.append(Slot(text: w, disputed: false))
            case .choice(let alternative, let fallback, let trailing):
                disputed = true
                let alternative = Self.ending(alternative, with: trailing), fallback = Self.ending(fallback, with: trailing)
                if !alternative.isEmpty { a.append(alternative) }
                if !fallback.isEmpty { b.append(fallback) }
                slots += fallback.split(whereSeparator: \.isWhitespace).map { Slot(text: String($0), disputed: true, alternative: alternative) }
                disputedText += [alternative, fallback]
            case .homophoneHint(let heard, let candidate, let trailing):
                disputed = true
                let kept = Self.ending(heard, with: trailing)
                if !kept.isEmpty {
                    a.append(kept)
                    b.append(kept)
                }
                let alt = Self.ending(candidate, with: trailing)
                slots += kept.split(whereSeparator: \.isWhitespace).map {
                    Slot(text: String($0), disputed: true, alternative: alt)
                }
                disputedText += [kept, alt]
            }
            if let last = b.last?.last, ".?!".contains(last) { flush() }
        }
        flush()
        return result
    }

    /// Joins sentences into the final text, capitalizing the first letter.
    static func join(_ sentences: [String]) -> String {
        let joined = sentences.filter { !$0.isEmpty }.joined(separator: " ")
        // The first token may be an exact, case-sensitive identifier.
        let first = joined.prefix { !$0.isWhitespace }
        if first.dropFirst().contains(where: \.isUppercase) { return joined }
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }

    private static func ending(_ text: String, with trailing: String) -> String {
        guard !trailing.isEmpty, let last = text.last, !".,?!;:".contains(last) else { return text }
        return text + trailing
    }

    private mutating func addChoice(a: String, b: [String]) {
        let trailing = b.last.flatMap { $0.last }.map { ".,?!;:".contains($0) ? String($0) : "" } ?? ""
        choiceCount += 1
        pieces.append(.choice(alternative: a, fallback: b.joined(separator: " "), trailing: trailing))
    }

    /// Agreed words that nearly spell a vocabulary term ("whisper flow" for "Wispr Flow") or sound
    /// like a screen/cursor context term ("image" -> "Immich") become choices / semantic hints.
    private mutating func markNearMisses(terms: [String], contextTerms: [String], qwenHadContext: Bool) {
        let nonEnglishContextTerms = contextTerms.filter { ContextTermExtractor.isNonEnglishDomainTerm($0) }
        var index = 0
        while index < pieces.count {
            var run: [String] = []
            var end = index
            while end < pieces.count, case .word(let w) = pieces[end] { run.append(w); end += 1 }
            if !run.isEmpty, let (range, term) = Vocabulary.nearMiss(
                in: run,
                terms: terms,
                contextTerms: contextTerms,
                allowSingleEnglishHomophones: false
            ) {
                let span = run[range].joined(separator: " ")
                let trailing = span.last.map { ".,?!;:".contains($0) ? String($0) : "" } ?? ""
                choiceCount += 1
                pieces.replaceSubrange((index + range.lowerBound)..<(index + range.upperBound),
                                       with: [.choice(alternative: term, fallback: span, trailing: trailing)])
                continue  // rescan this run
            }
            if qwenHadContext, !run.isEmpty, !nonEnglishContextTerms.isEmpty,
               let (range, term) = Vocabulary.nearMiss(
                   in: run,
                   terms: [],
                   contextTerms: nonEnglishContextTerms,
                   allowSingleEnglishHomophones: true
               )
            {
                // A common noun following a modifier ("priority queue")
                // is stronger evidence than a product name on screen. Only
                // reconsider it where a name could stand on its own.
                if range.lowerBound > 0 {
                    let before = Self.key(run[range.lowerBound - 1])
                    let nameContexts: Set<String> = [
                        "using", "use", "install", "open", "run", "deploy", "launch", "configure",
                        "to", "into", "from", "via", "with", "in", "on", "for", "called", "named",
                    ]
                    if !nameContexts.contains(before) {
                        index += range.upperBound
                        continue
                    }
                }
                let span = run[range].joined(separator: " ")
                let trailing = span.last.map { ".,?!;:".contains($0) ? String($0) : "" } ?? ""
                choiceCount += 1
                pieces.replaceSubrange((index + range.lowerBound)..<(index + range.upperBound),
                                       with: [.homophoneHint(heard: span, candidate: term, trailing: trailing)])
                continue  // rescan this run
            }
            index = end + 1
        }
    }

    private static func key(_ word: String) -> String {
        String(word.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Longest common subsequence of the two key lists, as index pairs.
    static func match(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        // A long locked recording should not allocate a quadratic matrix.
        // Swift's collection diff returns the same ordered common words.
        if a.count > 1_000_000 / b.count {
            let difference = b.difference(from: a) { !$0.isEmpty && $0 == $1 }
            var removed = Set<Int>(), inserted = Set<Int>()
            for change in difference {
                switch change {
                case .remove(let index, _, _): removed.insert(index)
                case .insert(let index, _, _): inserted.insert(index)
                }
            }
            return Array(zip(a.indices.filter { !removed.contains($0) }, b.indices.filter { !inserted.contains($0) }))
        }
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = !a[i].isEmpty && a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = 0, j = 0
        while i < a.count && j < b.count {
            if !a[i].isEmpty && a[i] == b[j] { pairs.append((i, j)); i += 1; j += 1 }
            else if table[i + 1][j] >= table[i][j + 1] { i += 1 }
            else { j += 1 }
        }
        return pairs
    }
}
