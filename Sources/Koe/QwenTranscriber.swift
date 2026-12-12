import Foundation
import HuggingFace
import MLX
import MLXAudioCore
import MLXAudioSTT

/// Qwen3-ASR on the GPU via MLX. Independently verifies token suggestions
/// from the Neural Engine against the audio.
actor QwenTranscriber {
    private static let trailingSilenceSamples = 4_000  // 250 ms post-speech pad at 16 kHz
    private var model: Qwen3ASRModel?
    private(set) var currentVariant: QwenASRVariant?

    var isLoaded: Bool { model != nil }

    private static func loadFromHub(
        variant: QwenASRVariant,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> Qwen3ASRModel {
        let client = HubClient(cache: .default)
        let repo = Repo.ID(rawValue: variant.repoID)!
        let cache = client.cache ?? .default
        // Reuse a complete local Hub snapshot even if it was downloaded
        // outside MLX Audio. Avoid a second download for the same weights.
        let mlxDirectory = cache.cacheDirectory.appendingPathComponent("mlx-audio/" + variant.repoID.replacingOccurrences(of: "/", with: "_"))
        if !FileManager.default.fileExists(atPath: mlxDirectory.path),
           let weights = cache.cachedFilePath(repo: repo, kind: .model, revision: "main", filename: "model.safetensors") {
            let snapshot = weights.deletingLastPathComponent()
            if ["config.json", "tokenizer_config.json", "merges.txt", "vocab.json"].allSatisfy({
                FileManager.default.fileExists(atPath: snapshot.appendingPathComponent($0).path)
            }), let cached = try? await Qwen3ASRModel.fromModelDirectory(snapshot) {
                return cached
            }
        }
        let directory = try await ModelUtils.resolveOrDownloadModel(
            client: client,
            cache: cache,
            repoID: repo,
            requiredExtension: "safetensors",
            progressHandler: { p in progress?(p.fractionCompleted) }
        )
        return try await Qwen3ASRModel.fromModelDirectory(directory)
    }

    static func download(
        variant: QwenASRVariant = .qwen06B4Bit,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        _ = try await loadFromHub(variant: variant, progress: progress)
    }

    func load(
        variant: QwenASRVariant = .qwen06B4Bit,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        if model != nil && currentVariant == variant { return }
        unload()
        MLX.Memory.cacheLimit = Fuser.defaultCacheLimitBytes
        let loaded = try await Self.loadFromHub(variant: variant, progress: progress)
        _ = loaded.generate(audio: MLXArray.zeros([16_000]), language: "English")
        self.model = loaded
        self.currentVariant = variant
        MLX.Memory.clearCache()
    }

    func unload() {
        model = nil
        currentVariant = nil
        MLX.Memory.clearCache()
    }

    /// Nil until loaded, or when output loops into the token cap. Expects 16 kHz mono samples.
    func transcribe(_ samples: [Float], context: String = "", draft: String = "") -> String? {
        guard let model, !samples.isEmpty, !Task.isCancelled else { return nil }
        guard Recorder.computeRMS(samples) > 0.00001 else { return "" }
        let maxTokens = 32 + samples.count * 12 / 16_000
        let padded = samples + [Float](repeating: 0, count: max(Self.trailingSilenceSamples, 16_000 - samples.count))
        // Parakeet already heard these words while the key was down. Verify a
        // run at a time, without putting the proposed words in the ASR prompt.
        if !draft.isEmpty, samples.count <= 32 * 16_000, let tokenizer = model.tokenizer {
            let (features, mask, count) = model.preprocessAudio(MLXArray(padded))
            let prompt = model.buildPrompt(numAudioTokens: count, context: context, language: "English")
            let cache = model.makeCache()
            let stop = Set(["<|im_end|>", "<|endoftext|>"].compactMap { tokenizer.convertTokenToId($0) })
            guard let tokens = DraftDecoder.decode(
                source: tokenizer.encode(text: draft, addSpecialTokens: false),
                stop: stop,
                limit: maxTokens,
                window: 12,
                prefill: { ids in
                    let input = MLXArray(ids.map(Int32.init)).reshaped([1, ids.count])
                    let logits = model(inputIds: MLX.concatenated([prompt, input], axis: 1),
                                       inputFeatures: features, featureAttentionMask: mask, cache: cache)
                    return argMax(logits[0, (prompt.dim(1) - 1)...], axis: -1).asArray(Int32.self).map(Int.init)
                },
                predict: { ids in
                    let input = MLXArray(ids.map(Int32.init)).reshaped([1, ids.count])
                    return argMax(model(inputIds: input, cache: cache)[0], axis: -1).asArray(Int32.self).map(Int.init)
                },
                rewind: { n in cache.allSatisfy { $0.trim(n) == n } }
            ) else { return nil }
            return tokenizer.decode(tokens: tokens).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let output = model.generate(audio: MLXArray(padded), maxTokens: maxTokens, context: context, language: "English")
        guard output.generationTokens < maxTokens else { return nil }
        return output.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
