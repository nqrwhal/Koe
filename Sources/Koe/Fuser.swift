import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

/// Small on-device LLM that reconciles base ANE and Qwen3-ASR transcripts of the same audio
/// only where they disagree, and resolves pause seams.
///
/// Two speedups keep this fast:
/// - the fixed instructions are prefilled once at load and their KV cache is copied per request;
/// - lookup decoding (when KV cache supports trimming): upcoming tokens are drafted from Qwen's
///   reading and verified in a single forward pass.
actor Fuser {
    private var context: ModelContext?
    private var activeModel: FuserModel?
    private var prefixCache: [KVCache] = []
    private var seamCache: [KVCache] = []
    private var cleanupCache: [KVCache] = []
    private var rewriteCache: [KVCache] = []
    private var yesTokens: [Int] = []
    private var noTokens: [Int] = []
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

        let seamQuestion = """
            A dictation was split into two parts at a pause, and each part was transcribed separately, \
            so part 1 may end with a period that the speaker didn't intend.
            Does part 2 continue the same sentence as part 1? Answer yes or no.


            """

        yesTokens = Array(Set(
            ["yes", "Yes", "YES"].compactMap { tokenizer.convertTokenToId($0) }
            + ["yes", "Yes"].compactMap { tokenizer.encode(text: $0, addSpecialTokens: false).first }
        ))
        noTokens = Array(Set(
            ["no", "No", "NO"].compactMap { tokenizer.convertTokenToId($0) }
            + ["no", "No"].compactMap { tokenizer.encode(text: $0, addSpecialTokens: false).first }
        ))

        let seamPrefix = tokenizer.encode(text: userTurnPrefix + seamQuestion, addSpecialTokens: false)
        seamCache = try context.model.newCache(parameters: nil)
        eval(context.model(MLXArray(seamPrefix.map(Int32.init)).reshaped([1, seamPrefix.count]), cache: seamCache))

        let cleanupInstructions = """
            Clean up a raw speech-to-text dictation.
            Rules:
            - Keep the speaker's exact meaning, wording, and tone.
            - Remove spoken fillers ("um", "uh", "you know,", sentence-start "Like,", "Basically,") and stutters.
            - If the speaker self-corrects mid-sentence (e.g. "at two, wait no, three", "on Wednesday, scratch that, make it Friday"), DROP both the abandoned phrase AND the correction cue, keeping only the final intended wording.
              Example 1 Raw: "Let's ship on Wednesday. Scratch that, make it Friday afternoon."
              Example 1 Clean: "Let's ship it on Friday afternoon."
              Example 2 Raw: "Um, for caching, wait no, actually use Valkey instead of Redis, you know, for sessions."
              Example 2 Clean: "Actually use Valkey instead of Redis for sessions."
            - Fix contextual spelling or casing using the Vocabulary list only when a spoken word sounds like a listed term; never change unrelated English words.
            - Match capitalization and ending punctuation to the cursor context: if text before the cursor ends mid-sentence, start lowercase unless it is "I", an acronym, or a proper noun; if text continues immediately after the cursor, omit an unnecessary trailing period.
            - CRITICAL: Never copy, repeat, or continue words from the cursor or screen context, and never invent new facts.
            Reply with ONLY the cleaned dictated text.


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
        seamCache = []
        cleanupCache = []
        rewriteCache = []
        yesTokens = []
        noTokens = []
        stopTokens = []
        canTrim = false
        MLX.Memory.clearCache()
    }

    private func replySuffix(for family: FuserModel.Family) -> String {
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
        cursorContext _: DictationContext = .empty,
        includeCursorProse _: Bool = false,
        vocabulary: [String]
    ) -> String? {
        guard let activeModel, context != nil else { return nil }
        var lead = preceding.map { "Earlier in this dictation (context only): \($0)\n" } ?? ""
        if !vocabulary.isEmpty {
            lead += "Vocabulary: \(vocabulary.joined(separator: ", "))\n"
        }
        let requestText = lead + "Transcript 1: \(a)\nTranscript 2: \(b)" + replySuffix(for: activeModel.family)
        let prompt = context!.tokenizer.encode(text: requestText, addSpecialTokens: false)
        return generate(prompt: prompt, draft: draft, cache: prefixCache, maxTokens: prompt.count * 2 + 32)
    }

    /// Polishes a raw transcript conditioned on surrounding cursor context and domain vocabulary.
    func cleanup(
        _ raw: String,
        cursorContext: DictationContext,
        vocabulary: [String],
        aggressivePolish _: Bool
    ) -> String? {
        guard let context, let activeModel, !raw.isEmpty else { return nil }
        let lead = Self.formatContextHeader(cursorContext, vocabulary: vocabulary, maxBefore: 220, maxAfter: 100)
        let requestText = lead + "Raw dictation: \(raw)" + replySuffix(for: activeModel.family)
        let prompt = context.tokenizer.encode(text: requestText, addSpecialTokens: false)
        let maxNew = max(24, context.tokenizer.encode(text: raw, addSpecialTokens: false).count * 2 + 24)
        let candidate = generate(prompt: prompt, draft: raw, cache: cleanupCache, maxTokens: maxNew)
        let snippets = [
            cursorContext.beforeCursor,
            cursorContext.afterCursor,
            cursorContext.screenSnippet,
            cursorContext.windowTitle ?? "",
        ].filter { !$0.isEmpty }
        guard !TextCleaner.hasContextLeak(
            candidate: candidate,
            raw: raw,
            contextSnippets: snippets,
            allowShrink: SelfCorrectionDetector.hasSelfCorrectionCue(raw)
        ) else {
            return nil
        }
        return candidate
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

        var next = greedy(forward(prompt, cache)).last!
        var output: [Int] = []
        var position = 0
        while !stopTokens.contains(next) && output.count < maxTokens {
            output.append(next)
            let draft = lookup(output, in: draftSource, from: &position)
            let predictions = greedy(forward([next] + draft, cache))
            var accepted = 0
            while accepted < draft.count && draft[accepted] == predictions[accepted] { accepted += 1 }
            output += draft[..<accepted]
            if accepted < draft.count {
                for layer in cache { _ = layer.trim(draft.count - accepted) }
            }
            next = predictions[accepted]
        }
        let decoded = tokenizer.decode(tokenIds: output, skipSpecialTokens: true)
        return TextCleaner.stripReasoningArtifacts(decoded)
    }

    private static func formatContextHeader(
        _ ctx: DictationContext,
        vocabulary: [String],
        maxBefore: Int,
        maxAfter: Int
    ) -> String {
        var lead = ""
        if !ctx.isSensitiveField {
            if let app = ctx.appName, !app.isEmpty {
                lead += "App: \(app)\n"
            }
            if !ctx.beforeCursor.isEmpty {
                let tail = ctx.beforeCursor.suffix(maxBefore).replacingOccurrences(of: "\n", with: " ")
                lead += "Text before cursor (reference only, never repeat): \"…\(tail)\"\n"
            }
            if !ctx.afterCursor.isEmpty {
                let head = ctx.afterCursor.prefix(maxAfter).replacingOccurrences(of: "\n", with: " ")
                lead += "Text after cursor (reference only, never repeat): \"\(head)…\"\n"
            }
        }
        if !vocabulary.isEmpty {
            lead += "Vocabulary: \(vocabulary.joined(separator: ", "))\n"
        }
        return lead
    }

    /// Whether `next` continues the same sentence as `previous`; nil until the model has loaded.
    func continues(_ previous: String, _ next: String, relaxed: Bool = false) -> Bool? {
        guard let context, let activeModel else { return nil }
        let end = previous.split(whereSeparator: \.isWhitespace).suffix(15).joined(separator: " ")
        let start = next.split(whereSeparator: \.isWhitespace).prefix(10).joined(separator: " ")
        let promptText = "End of part 1: \"…\(end)\"\nStart of part 2: \"\(start)…\"" + replySuffix(for: activeModel.family)
        let prompt = context.tokenizer.encode(text: promptText, addSpecialTokens: false)
        let logits = forward(prompt, seamCache.map { $0.copy() })[0, -1]
        let yes = yesTokens.map { logits[$0].item(Float.self) }.max() ?? -Float.infinity
        let no = noTokens.map { logits[$0].item(Float.self) }.max() ?? -Float.infinity
        let margin = yes - no
        let threshold: Float = switch activeModel.family {
        case .gemma4: relaxed ? -0.5 : 0.5
        case .qwen3, .qwen35: relaxed ? -0.5 : 0.0
        }
        log.info("seam margin \(margin, privacy: .public) (threshold \(threshold, privacy: .public)): …\(end, privacy: .private) | \(start, privacy: .private)…")
        return margin > threshold
    }

    private func forward(_ tokens: [Int], _ cache: [KVCache]) -> MLXArray {
        context!.model(MLXArray(tokens.map(Int32.init)).reshaped([1, tokens.count]), cache: cache)
    }

    private func greedy(_ logits: MLXArray) -> [Int] {
        argMax(logits[0], axis: -1).asArray(Int32.self).map(Int.init)
    }

    /// The next source tokens after the latest stretch of output found in the source.
    private func lookup(_ output: [Int], in source: [Int], from position: inout Int) -> [Int] {
        for n in stride(from: 3, through: 1, by: -1) where output.count >= n && source.count >= n {
            let pattern = Array(output.suffix(n))
            var i = position
            while i + n <= source.count {
                if Array(source[i..<i + n]) == pattern {
                    position = i + 1
                    return Array(source[(i + n)..<min(i + n + 24, source.count)])
                }
                i += 1
            }
        }
        return []
    }
}
