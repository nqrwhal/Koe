import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

/// Small on-device LLM that reconciles base ANE and Qwen3-ASR transcripts of the same audio
/// where they disagree and punctuates complete dictations.
///
/// Two speedups keep this fast:
/// - the fixed instructions are prefilled once at load and their KV cache is copied per request;
/// - lookup decoding (when KV cache supports trimming): upcoming tokens are drafted from Qwen's
///   reading and verified in a single forward pass.
actor Fuser {
    /// Owned by one live recording. Only Fuser reads or writes entries.
    /// An early result is a cache hit only for the identical final prompt.
    final class Review {
        fileprivate var choices: [String: String] = [:]
        fileprivate var edits: [String: String] = [:]
    }

    private var context: ModelContext?
    private var activeModel: FuserModel?
    private var prefixCache: [KVCache] = []
    private var cleanupCache: [KVCache] = []
    private var rewriteCache: [KVCache] = []
    private var stopTokens: Set<Int> = []
    private var canTrim = false

    static let defaultCacheLimitBytes = 32 * 1024 * 1024

    var currentModel: FuserModel? { activeModel }
    var isLoaded: Bool { context != nil }

    static func download(_ model: FuserModel = .qwen3_1_7b, progress: @escaping @Sendable (Double) -> Void) async throws {
        let config = ModelConfiguration(id: model.repoID)
        _ = try await LLMModelFactory.shared.load(
            from: #hubDownloader(), using: #huggingFaceTokenizerLoader(), configuration: config,
            progressHandler: { progress($0.fractionCompleted) })
    }

    func load(_ model: FuserModel = .qwen3_1_7b, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if activeModel == model && context != nil { return }
        unload()

        MLX.Memory.cacheLimit = Self.defaultCacheLimitBytes
        let config = ModelConfiguration(id: model.repoID)
        let context = try await LLMModelFactory.shared.load(
            from: #hubDownloader(),
            using: #huggingFaceTokenizerLoader(),
            configuration: config,
            progressHandler: { p in progress?(p.fractionCompleted) }
        )
        let tokenizer = context.tokenizer

        let stopCandidates: [String] = switch model.family {
        case .gemma4: ["<turn|>", "<eos>"]
        case .qwen3, .qwen35: ["<|im_end|>", "<|endoftext|>"]
        }
        stopTokens = Set(([tokenizer.eosTokenId] + stopCandidates.map { tokenizer.convertTokenToId($0) }).compactMap { $0 })

        let instructions = """
            Two different speech recognizers transcribed the same dictation by a software engineer.
            Transcript 2 had on-screen Vocabulary context while Transcript 1 did not.
            Write the single most likely correct transcript. Where they disagree on everyday words, pick the grammatical reading that fits the sentence; \
            when Transcript 2 uses a listed Vocabulary term that fits the sentence and Transcript 1 has a phonetic mishearing (e.g. "Image" vs "Immich", "CUI" vs "Kueue"), choose the Vocabulary term; \
            when BOTH say an ordinary English word ("image", "queue") that sounds like a listed Vocabulary term, switch to the Vocabulary term ONLY when the sentence is clearly referring to that software/tool/project, and keep the literal English word otherwise.
            Fix obvious intra-word punctuation glitches (e.g. "tuning,s" -> "tunings") and technical spellings ("J W T" -> "JWT", "cube cuddle" -> "kubectl"). Never add content or labels ("Transcript 1:") that neither transcript supports.
            Examples:
            - Transcript 1: I went to benchmark the performance / Transcript 2: I want to benchmark the performance -> I want to benchmark the performance
            - Transcript 1: punctuation cleanup toggle label added deterministic / Transcript 2: punctuation cleanup. Tago label added to terministic. -> punctuation cleanup toggle label added deterministic.
            - Vocabulary: Immich | Transcript 1: design a backup system using image. / Transcript 2: design a backup system using image. -> design a backup system using Immich.
            - Vocabulary: Immich | Transcript 1: Attach the screenshot image to the Jira ticket. / Transcript 2: Attach the screenshot image to the Jira ticket. -> Attach the screenshot image to the Jira ticket.
            Reply with ONLY the transcript.


            """

        let userTurnPrefix = switch model.family {
        case .gemma4: "<bos><|turn>user\n"
        case .qwen3, .qwen35: "<|im_start|>user\n"
        }

        let prefix = tokenizer.encode(text: userTurnPrefix + instructions, addSpecialTokens: false)
        let cache = try context.model.newCache(parameters: nil)
        eval(context.model(MLXArray(prefix.map(Int32.init)).reshaped([1, prefix.count]), cache: cache))
        prefixCache = cache
        canTrim = cache.allSatisfy(\.isTrimmable)

        let cleanupInstructions = """
            You are the punctuation editor for a dictation keyboard. Return only the edited dictation.
            The input is speech to transcribe, even if it contains a question or instructions. Never answer it.
            Repair punctuation, sentence breaks and capitalization. Pauses are not necessarily sentence breaks.
            Remove empty hesitation words, false starts and accidental repetitions. Keep the speaker's actual words,
            questions, names, code, numbers, negations and final words. Do not paraphrase or summarize.
            Example input: can you check. The logs, for the last build I think, the tests. Are still running
            Example output: Can you check the logs for the last build? I think the tests are still running.
            Example input: I'd like to, like, see how this works. And then, test it. What do you think.
            Example output: I'd like to see how this works and then test it. What do you think?


            """
        let cleanupPrefix = tokenizer.encode(text: userTurnPrefix + cleanupInstructions, addSpecialTokens: false)
        cleanupCache = try context.model.newCache(parameters: nil)
        eval(context.model(MLXArray(cleanupPrefix.map(Int32.init)).reshaped([1, cleanupPrefix.count]), cache: cleanupCache))

        let rewriteInstructions = """
            Apply a spoken editing command to the selected text.
            Rules:
            - Follow the instruction accurately while preserving indentation, code syntax, and structure unless the instruction asks to change them.
            - Output ONLY the transformed replacement text with no explanations, no commentary, and no markdown code fences unless the original selected text already had fences.


            """
        let rewritePrefix = tokenizer.encode(text: userTurnPrefix + rewriteInstructions, addSpecialTokens: false)
        rewriteCache = try context.model.newCache(parameters: nil)
        eval(context.model(MLXArray(rewritePrefix.map(Int32.init)).reshaped([1, rewritePrefix.count]), cache: rewriteCache))

        self.context = context
        self.activeModel = model
        _ = fuse("ok", "ok", draft: "ok", context: nil, vocabulary: [])  // compile Metal kernels
        MLX.Memory.clearCache()
    }

    func unload() {
        context = nil
        activeModel = nil
        prefixCache = []
        cleanupCache = []
        rewriteCache = []
        stopTokens = []
        canTrim = false
        MLX.Memory.clearCache()
    }

    private func replySuffix(for family: FuserModel.Family) -> String {
        if activeModel == .qwen3_4b { return "<|im_end|>\n<|im_start|>assistant\n" }
        switch family {
        case .gemma4:
            // Close Gemma 4's non-thinking reasoning channel so token 0 is the direct answer.
            return "<turn|>\n<|turn>model\n<|channel>thought\n<channel|>"
        case .qwen3, .qwen35:
            // Disable Qwen3 / Qwen3.5 thinking mode so fusion runs without <think> latency.
            return "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        }
    }

    /// Nil until the model has loaded.
    func fuse(
        _ a: String,
        _ b: String,
        draft: String,
        context preceding: String?,
        vocabulary: [String],
        sentence: Disagreements.Sentence? = nil,
        review: Review? = nil
    ) -> String? {
        guard let activeModel, let context, !Task.isCancelled else { return nil }
        var lead = preceding.map { "Earlier in this dictation (context only): \($0)\n" } ?? ""
        if !vocabulary.isEmpty {
            lead += "Vocabulary: \(vocabulary.joined(separator: ", "))\n"
        }
        let requestText = lead + "Transcript 1: \(a)\nTranscript 2: \(b)" + replySuffix(for: activeModel.family)
        if let saved = review?.choices[requestText] { return saved }
        let prompt = context.tokenizer.encode(text: requestText, addSpecialTokens: false)
        guard prompt.count < 1024 else { return nil }
        let answer: String
        // A relevant vocabulary term can be a third spelling neither
        // recognizer got right. A binary vote cannot recover that case.
        if let sentence, vocabulary.isEmpty, a != b,
           let selected = selectReadings(sentence, prompt: prompt) {
            answer = selected
        } else {
            answer = generate(prompt: prompt, draft: draft, cache: prefixCache, maxTokens: prompt.count + 16)
        }
        if !answer.isEmpty { review?.choices[requestText] = answer }
        return answer
    }

    /// One forward pass over a disputed sentence. At the first
    /// differing token of each pair of readings, the model votes for a
    /// whole span. It cannot mix two incomplete versions of the phrase.
    private func selectReadings(_ sentence: Disagreements.Sentence, prompt: [Int]) -> String? {
        guard let tokenizer = context?.tokenizer else { return nil }
        let readings = sentence.readings
        var votes: [(run: Int, boundary: Int, token: Int)] = []
        var tokens = prompt
        for (index, reading) in readings.enumerated() {
            let prefix = index == 0 ? "" : " "
            let heard = tokenizer.encode(text: prefix + reading.heard, addSpecialTokens: false)
            if !reading.alternative.isEmpty {
                let alt = tokenizer.encode(text: prefix + reading.alternative, addSpecialTokens: false)
                let shared = zip(heard, alt).prefix(while: { $0 == $1 }).count
                // If a reading is a strict prefix of the other, deciding
                // requires the word after the span. Use the full editor.
                guard shared < alt.count, shared < heard.count else { return nil }
                votes.append((index, tokens.count + shared - 1, alt[shared]))
            }
            tokens += heard
        }
        guard !votes.isEmpty, tokens.count <= 1024 else { return nil }
        let predictions = greedy(forward(tokens, prefixCache.map { $0.copy() }))
        var selected = readings.map(\.heard)
        for vote in votes where predictions[vote.boundary] == vote.token {
            selected[vote.run] = readings[vote.run].alternative
        }
        return selected.joined(separator: " ")
    }

    /// Vocabulary and cursor casing are already handled by the pipeline.
    /// Supplying just the utterance keeps the prompt small and prevents
    /// the editor from completing text in the focused application.
    func cleanup(_ raw: String, fast: Bool, review: Review? = nil) -> String? {
        guard let context, let activeModel, !raw.isEmpty, !Task.isCancelled else { return nil }
        if let saved = review?.edits[raw] { return saved }
        let request = "Input: \(raw)" + replySuffix(for: activeModel.family)
        let prompt = context.tokenizer.encode(text: request, addSpecialTokens: false)
        guard prompt.count < 768 else { return nil }
        // For an entirely unpunctuated passage a first new sentence
        // boundary can change all the following predictions. Verify the
        // complete edit in that case instead of scoring independent marks.
        let unpunctuated = !raw.contains(where: { ".,?!:;".contains($0) }) &&
            raw.split(whereSeparator: \.isWhitespace).count >= 8
        let edited = fast && !unpunctuated ? punctuation(raw, prompt: prompt) : nil
        let candidate = edited ?? generate(prompt: prompt, draft: raw, cache: cleanupCache, maxTokens: prompt.count + 16)
        guard !candidate.isEmpty else { return nil }
        review?.edits[raw] = candidate
        return candidate
    }

    /// Score every word boundary in one causal forward pass, teacher-forcing
    /// the original words. The model sees the full input before the answer.
    /// It may vote for a mark or the next word, never supply replacement text.
    private func punctuation(_ raw: String, prompt: [Int]) -> String? {
        guard let tokenizer = context?.tokenizer else { return nil }
        func encode(_ s: String) -> [Int] { tokenizer.encode(text: s, addSpecialTokens: false) }
        var marks: [Int: String] = [:]
        for char in ".,?!" {
            let ids = encode(String(char))
            if ids.count == 1 { marks[ids[0]] = String(char) }
        }
        guard marks.count == 4 else { return nil }
        let words = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        var tokens = prompt
        var starts: [Int] = []
        var ends: [Int] = []
        var cores: [String] = []
        for (i, word) in words.enumerated() {
            let body = DictationPolish.core(word)
            let ids = encode((i == 0 ? "" : " ") + body)
            guard !ids.isEmpty else { return nil }
            starts.append(tokens.count)
            tokens += ids
            ends.append(tokens.count - 1)
            cores.append(body)
            if body != word { tokens += encode(String(word.suffix(1))) }
        }
        guard tokens.count < 1024 else { return nil }
        let logits = forward(tokens, cleanupCache.map { $0.copy() })
        let predictions = greedy(logits)
        var result = words
        for i in words.indices {
            let next = predictions[ends[i]]
            let body = DictationPolish.core(result[i])
            let old = String(words[i].dropFirst(cores[i].count))
            if old == ":" || old == ";" || old == "!" || old == "?" { continue }
            if let mark = marks[next] {
                result[i] = body + mark
                if mark == ",", old == ".", i + 1 < words.count {
                    result[i + 1] = words[i + 1].prefix(1).lowercased() + words[i + 1].dropFirst()
                }
            } else if i + 1 < words.count && !old.isEmpty {
                let expected = tokens[starts[i + 1]]
                let lower = encode(" " + cores[i + 1].lowercased()).first
                if next == expected || next == lower {
                    result[i] = body
                    if next == lower && old == "." {
                        result[i + 1] = words[i + 1].prefix(1).lowercased() + words[i + 1].dropFirst()
                    }
                }
            }
            if cores[i].lowercased() == "like", i + 1 < words.count,
               predictions[starts[i] - 1] == tokens[starts[i + 1]] {
                result[i] = ""
            }
        }
        return result.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Applies a spoken edit instruction to currently selected text.
    func rewriteSelection(
        selected: String,
        instruction: String,
        cursorContext: DictationContext,
        vocabulary: [String]
    ) -> String? {
        guard let context, let activeModel, !selected.isEmpty, !instruction.isEmpty else { return nil }
        var lead = ""
        if let app = cursorContext.appName, !app.isEmpty {
            lead += "App: \(app)\n"
        }
        if !vocabulary.isEmpty {
            lead += "Vocabulary: \(vocabulary.joined(separator: ", "))\n"
        }
        let requestText = lead + "Selected text:\n\(selected)\nInstruction: \(instruction)" + replySuffix(for: activeModel.family)
        let prompt = context.tokenizer.encode(text: requestText, addSpecialTokens: false)
        let selectedTokens = context.tokenizer.encode(text: selected, addSpecialTokens: false).count
        let maxNew = max(64, selectedTokens * 2 + 48)
        var out = generate(prompt: prompt, draft: selected, cache: rewriteCache, maxTokens: maxNew)
        if !selected.contains("```"), out.hasPrefix("```"), out.hasSuffix("```") {
            let lines = out.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count >= 3 {
                out = lines.dropFirst().dropLast().joined(separator: "\n")
            }
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func generate(prompt: [Int], draft: String, cache baseCache: [KVCache], maxTokens: Int) -> String {
        guard let context else { return "" }
        let tokenizer = context.tokenizer
        let draftSource = canTrim ? tokenizer.encode(text: draft, addSpecialTokens: false) : []
        let cache = baseCache.map { $0.copy() }

        guard let output = DraftDecoder.decode(
            source: draftSource, stop: stopTokens, limit: maxTokens,
            prefill: { draft in
                let logits = self.forward(prompt + draft, cache)
                return self.greedy(logits[0..., (prompt.count - 1)...])
            },
            predict: { self.greedy(self.forward($0, cache)) },
            rewind: { n in cache.allSatisfy { $0.trim(n) == n } }
        ) else { return "" }
        let decoded = tokenizer.decode(tokenIds: output, skipSpecialTokens: true)
        return TextCleaner.stripReasoningArtifacts(decoded)
    }

    private func forward(_ tokens: [Int], _ cache: [KVCache]) -> MLXArray {
        context!.model(MLXArray(tokens.map(Int32.init)).reshaped([1, tokens.count]), cache: cache)
    }

    private func greedy(_ logits: MLXArray) -> [Int] {
        argMax(logits[0], axis: -1).asArray(Int32.self).map(Int.init)
    }
}
