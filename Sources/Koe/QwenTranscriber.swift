import Foundation
import HuggingFace
import MLX
import MLXAudioCore
import MLXAudioSTT

/// Qwen3-ASR 0.6B on the GPU via MLX. It runs alongside the Neural Engine recognizer,
/// so the second opinion costs little extra wall time.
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
        let directory = try await ModelUtils.resolveOrDownloadModel(
            client: client,
            cache: client.cache ?? .default,
            repoID: Repo.ID(rawValue: variant.repoID)!,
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
    func transcribe(_ samples: [Float], context: String = "") -> String? {
        guard let model, !samples.isEmpty else { return nil }
        let maxTokens = 32 + samples.count * 12 / 16_000
        let padded = samples + [Float](repeating: 0, count: Self.trailingSilenceSamples)
        let output = model.generate(audio: MLXArray(padded), maxTokens: maxTokens, context: context, language: "English")
        guard output.generationTokens < maxTokens else { return nil }
        return output.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
