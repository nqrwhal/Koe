import FluidAudio
import Foundation
import MLX

/// Orchestrates on-device speech recognition across ANE-Solo and Hybrid modes:
/// - **ANE Solo**: Parakeet Unified 0.6B (Neural Engine) + optional CTC Vocabulary Boosting + Speller + TextCleaner.
/// - **Hybrid**: continuous ANE draft, GPU verification, then a constrained on-device editor.
///
/// Tracks idle time and automatically unloads GPU models (Qwen3-ASR + Fuser) after inactivity to keep RAM low.
final class Pipeline {
    struct ModelSyncEvent: Sendable {
        enum Phase: Sendable {
            case loading
            case ready
            case error
        }

        let phase: Phase
        let message: String
        let progress: Double?
        let baseReady: Bool
    }

    struct Result: Sendable {
        let text: String
        let rawText: String
        let baseText: String
        let qwenText: String?
        let route: String  // "ane-solo", "base-only", "agree", "fuse", "qwen-fallback", "rewrite", "raw"
        let choices: Int
        let baseMs: Int
        let qwenMs: Int
        let fuseMs: Int
        let cleanupMs: Int
        let modelSummary: String
        let contextTermsUsed: [String]
        let wasSelectionRewrite: Bool
        var beforePlacement: String?
    }

    private let base = Transcriber()
    private let qwen = QwenTranscriber()
    private let fuser = Fuser()
    private var vad: VadManager?

    private var options: TuningOptions
    private var personal: [String]
    private var terms: [String]
    private var speller: Speller
    private var replacements: [WordReplacement]
    private var vocabModDate: Date?
    private var replacementsModDate: Date?

    private let stateLock = NSLock()
    private var lastActivity = Date()
    private var idleWatcher: Task<Void, Never>?
    private var gpuReloadTask: Task<Void, Never>?

    /// Create on the main thread (``Speller`` consults `NSSpellChecker`).
    init(options: TuningOptions = TuningOptions()) {
        self.options = options
        let personal = Vocabulary.loadPersonal()
        var seen = Set<String>()
        let terms = (personal + Vocabulary.builtIn).filter { seen.insert($0.lowercased()).inserted }
        self.personal = personal
        self.terms = terms
        self.speller = Speller(terms: terms, personal: personal)
        self.replacements = ReplacementStore.load()
        self.vocabModDate = Self.modDate(for: Vocabulary.url)
        self.replacementsModDate = Self.modDate(for: ReplacementStore.url)
    }

    var currentOptions: TuningOptions {
        stateLock.withLock { options }
    }

    func updateOptions(_ newOptions: TuningOptions) {
        stateLock.withLock { options = newOptions }
    }

    /// Reloads personal vocabulary and replacements if modified on disk.
    @MainActor
    func reloadVocabularyIfNeeded(force: Bool = false) async {
        let vDate = Self.modDate(for: Vocabulary.url)
        let rDate = Self.modDate(for: ReplacementStore.url)
        let vocabChanged = force || vDate != vocabModDate
        let replChanged = force || rDate != replacementsModDate
        guard vocabChanged || replChanged else { return }

        if vocabChanged {
            let newPersonal = Vocabulary.loadPersonal()
            var seen = Set<String>()
            let newTerms = (newPersonal + Vocabulary.builtIn).filter { seen.insert($0.lowercased()).inserted }
            let newSpeller = Speller(terms: newTerms, personal: newPersonal)
            stateLock.withLock {
                self.personal = newPersonal
                self.terms = newTerms
                self.speller = newSpeller
                self.vocabModDate = vDate
            }
            // The recognizer picks up this change when the next session
            // starts. Reconfiguring it mid-utterance can reset the stream.
        }
        if replChanged {
            let newRepl = ReplacementStore.load()
            stateLock.withLock {
                self.replacements = newRepl
                self.replacementsModDate = rDate
            }
        }
    }

    private static func modDate(for url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    var isBaseLoaded: Bool {
        get async { await base.isLoaded }
    }

    func syncIdleTimer() {
        startIdleWatcher()
    }

    func loadInitial(options: TuningOptions? = nil, progress: @escaping @Sendable (Double) -> Void) async throws {
        if let options { updateOptions(options) }
        let opts = currentOptions
        let backend = Transcriber.Backend(rawValue: opts.baseModel.rawValue) ?? .parakeetUnifiedStreaming
        let currentPersonal = stateLock.withLock { personal }
        let ctcTerms: [String]? = (opts.engineMode == .aneSolo && opts.ctcVocabBoosting) ? currentPersonal : nil
        try await base.load(backend: backend, ctcTerms: ctcTerms, progress: progress)
        if vad == nil {
            vad = try? await VadManager()
        }
    }

    /// Backwards-compatible alias for CLI callers.
    func loadBark(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await loadInitial(progress: progress)
    }

    /// Loads secondary GPU models when in Hybrid mode, or unloads them in ANE Solo mode.
    func loadRest(options: TuningOptions? = nil, status: @escaping @Sendable (String) -> Void) async {
        if let options { updateOptions(options) }
        let opts = currentOptions
        guard opts.engineMode == .hybrid else {
            await unloadGPU()
            status("Ready (ANE Solo)")
            return
        }

        MLX.Memory.cacheLimit = Fuser.defaultCacheLimitBytes
        do {
            status("Loading \(opts.qwenASRVariant.rawValue)…")
            try await qwen.load(variant: opts.qwenASRVariant)
            status("Loading \(opts.fuserModel.displayName)…")
            try await fuser.load(opts.fuserModel)
            touchActivity()
            startIdleWatcher()
            status("Ready")
        } catch {
            log.error("GPU model load failed: \(error, privacy: .public)")
            status("Some GPU models failed to load")
        }
    }

    /// Reconciles loaded ANE and GPU models with `newOptions` and reports throttled progress/state events.
    func syncModels(_ newOptions: TuningOptions, onEvent: @escaping @Sendable (ModelSyncEvent) -> Void) async {
        updateOptions(newOptions)
        let targetBackend = Transcriber.Backend(rawValue: newOptions.baseModel.rawValue) ?? .parakeetUnifiedStreaming
        let currentPersonal = stateLock.withLock { personal }
        let hasValidPersonal = currentPersonal.contains(where: Transcriber.canBoost)
        let supportsCTC = targetBackend == .parakeetUnifiedStreaming || targetBackend == .parakeetUnifiedBatch
        let wantsCTC = newOptions.engineMode == .aneSolo && newOptions.ctcVocabBoosting && supportsCTC && hasValidPersonal

        log.info(
            "Model sync starting: mode=\(newOptions.engineMode.rawValue, privacy: .public) base=\(newOptions.baseModel.rawValue, privacy: .public) fuser=\(newOptions.fuserModel.rawValue, privacy: .public) ctc=\(wantsCTC, privacy: .public)"
        )

        let baseLoadedBackend = await base.loadedBackend
        let baseHasCTC = await base.hasVocabularyBoosting
        let needBaseReload = baseLoadedBackend != targetBackend || wantsCTC != baseHasCTC

        if needBaseReload {
            let wasBaseReady = await base.isLoaded
            onEvent(ModelSyncEvent(
                phase: .loading,
                message: "Loading \(newOptions.baseModel.shortName)…",
                progress: nil,
                baseReady: wasBaseReady
            ))
            let baseProgress = Self.makeThrottledProgress(
                label: newOptions.baseModel.shortName,
                baseReady: wasBaseReady,
                onEvent: onEvent
            )
            do {
                try await loadInitial(options: newOptions, progress: baseProgress)
            } catch {
                log.error("Base model load failed (\(newOptions.baseModel.rawValue, privacy: .public)): \(error, privacy: .public)")
                onEvent(ModelSyncEvent(
                    phase: .error,
                    message: "Failed to load \(newOptions.baseModel.shortName): \(error.localizedDescription)",
                    progress: nil,
                    baseReady: await base.isLoaded
                ))
                return
            }
        } else if vad == nil {
            vad = try? await VadManager()
        }

        guard newOptions.engineMode == .hybrid else {
            await unloadGPU()
            log.info("Model sync ready: ANE Solo (\(newOptions.baseModel.rawValue, privacy: .public))")
            onEvent(ModelSyncEvent(
                phase: .ready,
                message: "Ready (ANE Solo)",
                progress: nil,
                baseReady: true
            ))
            return
        }

        MLX.Memory.cacheLimit = Fuser.defaultCacheLimitBytes
        do {
            let qwenLoaded = await qwen.isLoaded
            let qwenVar = await qwen.currentVariant
            if !qwenLoaded || qwenVar != newOptions.qwenASRVariant {
                onEvent(ModelSyncEvent(
                    phase: .loading,
                    message: "Loading \(newOptions.qwenASRVariant.displayName)…",
                    progress: nil,
                    baseReady: true
                ))
                let qwenProgress = Self.makeThrottledProgress(
                    label: "Qwen3-ASR",
                    baseReady: true,
                    onEvent: onEvent
                )
                try await qwen.load(variant: newOptions.qwenASRVariant, progress: qwenProgress)
            }

            if await fuser.currentModel != newOptions.fuserModel {
                let label = newOptions.fuserModel.displayName
                onEvent(ModelSyncEvent(
                    phase: .loading,
                    message: "Loading \(label)…",
                    progress: nil,
                    baseReady: true
                ))
                let fuserProgress = Self.makeThrottledProgress(
                    label: label,
                    baseReady: true,
                    onEvent: onEvent
                )
                try await fuser.load(newOptions.fuserModel, progress: fuserProgress)
            }

            touchActivity()
            startIdleWatcher()
            log.info("Model sync ready: Hybrid (\(newOptions.baseModel.rawValue, privacy: .public) + \(newOptions.fuserModel.rawValue, privacy: .public))")
            onEvent(ModelSyncEvent(
                phase: .ready,
                message: "Ready",
                progress: nil,
                baseReady: true
            ))
        } catch {
            log.error("GPU model load failed: \(error, privacy: .public)")
            onEvent(ModelSyncEvent(
                phase: .error,
                message: "GPU model load failed (\(error.localizedDescription)) — using ANE fallback",
                progress: nil,
                baseReady: true
            ))
        }
    }

    /// Hot-applies updated model settings from the UI without restarting Koe.
    func applyModelChanges(_ newOptions: TuningOptions, status: @escaping @Sendable (String) -> Void) async {
        await syncModels(newOptions) { event in
            status(event.message)
        }
    }

    private final class ProgressGate: @unchecked Sendable {
        private let lock = NSLock()
        private var lastPercent = -1

        func shouldEmit(_ percent: Int) -> Bool {
            lock.withLock {
                guard percent != lastPercent else { return false }
                lastPercent = percent
                return true
            }
        }
    }

    private static func makeThrottledProgress(
        label: String,
        baseReady: Bool,
        onEvent: @escaping @Sendable (ModelSyncEvent) -> Void
    ) -> @Sendable (Double) -> Void {
        let gate = ProgressGate()
        return { fraction in
            guard fraction.isFinite, fraction >= 0.005, fraction < 0.995 else { return }
            let pct = Int(fraction * 100)
            guard gate.shouldEmit(pct) else { return }
            onEvent(ModelSyncEvent(
                phase: .loading,
                message: "Downloading \(label)… \(pct)%",
                progress: fraction,
                baseReady: baseReady
            ))
        }
    }

    /// Both modes can stream Parakeet while the shortcut is held. The
    /// complete, unsplit recording remains available if streaming fails.
    func startLive(
        options overrideOptions: TuningOptions? = nil,
        context dictationContext: DictationContext = .empty,
        audio: (LiveTranscription.Audio, LiveTranscription.Audio.Continuation) = LiveTranscription.Audio.makeStream()
    ) async -> LiveTranscription {
        let opts = overrideOptions ?? currentOptions
        await prepareContextVocabularyIfNeeded(options: opts, context: dictationContext)
        let streaming = await base.supportsStreamingSession
        return LiveTranscription(
            pipeline: self, vad: vad, options: opts, dictationContext: dictationContext,
            nativeStreaming: opts.baseModel.supportsNativeStreaming && streaming, audio: audio
        )
    }

    /// File replay follows the same stream and final flush as a key press.
    /// Real-time evaluation includes any backlog at the last audio buffer.
    func replay(
        _ samples: [Float], options: TuningOptions, context: DictationContext = .empty,
        realtime: Bool = false, keyUpFrame: Int? = nil
    ) async throws -> LiveTranscription.Outcome {
        let live = await startLive(options: options, context: context)
        var released: Date?
        do {
            let started = ContinuousClock.now
            let releaseAt = keyUpFrame ?? max(0, samples.count - options.releaseTailMs * 16)
            if realtime && releaseAt == 0 { live.release(); released = Date() }
            for start in stride(from: 0, to: samples.count, by: 160) {
                try Task.checkCancellation()
                let end = min(start + 160, samples.count)
                if realtime {
                    try await Task.sleep(until: started + .microseconds(end * 1_000_000 / 16_000), clock: .continuous)
                }
                live.append(Array(samples[start..<end]))
                if realtime && start < releaseAt && end >= releaseAt {
                    live.release()
                    released = Date()
                }
            }
            if !realtime {
                await live.stop()
                await live.settle()
            }
        } catch {
            await live.cancel()
            throw error
        }
        var outcome = try await live.finish(samples)
        if let released { outcome.releaseToTextMs = Int(Date().timeIntervalSince(released) * 1000) }
        return outcome
    }

    static func boostTerms(personal: [String], context: DictationContext, options: TuningOptions) -> [String] {
        guard options.engineMode == .aneSolo && options.ctcVocabBoosting else { return [] }
        let includeContext = options.contextAwarenessEnabled && options.contextPromptMode != .off && !context.isSensitiveField
        let extra = includeContext ? context.extractedTerms.filter(ContextTermExtractor.isNonEnglishDomainTerm) : []
        var seen = Set<String>()
        return Array((personal + extra).filter {
            Transcriber.canBoost($0) && seen.insert($0.lowercased()).inserted
        }.prefix(25))
    }

    private func prepareContextVocabularyIfNeeded(options opts: TuningOptions, context: DictationContext) async {
        guard opts.engineMode == .aneSolo else { return }
        await reloadVocabularyIfNeeded()
        let terms = Self.boostTerms(personal: stateLock.withLock { personal }, context: context, options: opts)
        // An empty list is meaningful. FluidAudio retains the last vocabulary
        // across reset(), so a field with no terms must detach the previous one.
        guard let backend = await base.loadedBackend else { return }
        do {
            try await base.load(backend: backend, ctcTerms: terms) { _ in }
        } catch {
            log.error("Could not reset the speech vocabulary: \(error.localizedDescription, privacy: .public)")
        }
    }

    func warmUp() async {
        let opts = currentOptions
        _ = try? await base.transcribe([Float](repeating: 0, count: 16_000), sampleRate: 16_000)
        if opts.engineMode == .hybrid {
            if await qwen.isLoaded {
                _ = await qwen.transcribe([Float](repeating: 0, count: 16_000))
            }
            if await fuser.isLoaded {
                _ = await fuser.fuse("ok", "ok", draft: "ok", context: nil, vocabulary: [])
            }
        }
        MLX.Memory.clearCache()
    }

    /// Called on key press: wakes GPU or triggers reload if GPU models were auto-unloaded while idle.
    func wakeGPU() {
        let opts = currentOptions
        touchActivity()
        guard opts.engineMode == .hybrid else { return }
        Task {
            let variant = await qwen.currentVariant
            let model = await fuser.currentModel
            if variant != opts.qwenASRVariant || model != opts.fuserModel {
                await ensureHybridLoaded(opts)
            }
        }
    }

    func unloadGPU() async {
        idleWatcher?.cancel()
        idleWatcher = nil
        await qwen.unload()
        await fuser.unload()
    }

    private func ensureHybridLoaded(_ opts: TuningOptions) async {
        let task = stateLock.withLock {
            if let existing = gpuReloadTask { return existing }
            let reload = Task {
                defer { stateLock.withLock { gpuReloadTask = nil } }
                do {
                    try await qwen.load(variant: opts.qwenASRVariant)
                    try await fuser.load(opts.fuserModel)
                    touchActivity()
                    startIdleWatcher()
                } catch {
                    log.error("Unable to reload GPU models: \(error, privacy: .public)")
                }
            }
            gpuReloadTask = reload
            return reload
        }
        await task.value
    }

    private func touchActivity() {
        stateLock.withLock { lastActivity = Date() }
    }

    private func startIdleWatcher() {
        idleWatcher?.cancel()
        let minutes = currentOptions.idleUnloadMinutes
        guard minutes > 0, currentOptions.engineMode == .hybrid else {
            idleWatcher = nil
            return
        }
        idleWatcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                let opts = self.currentOptions
                guard opts.idleUnloadMinutes > 0, opts.engineMode == .hybrid else { return }
                let elapsed = self.stateLock.withLock { Date().timeIntervalSince(self.lastActivity) }
                if elapsed >= TimeInterval(opts.idleUnloadMinutes * 60) {
                    let qwenLoaded = await self.qwen.isLoaded
                    let fuserLoaded = await self.fuser.isLoaded
                    if qwenLoaded || fuserLoaded {
                        log.info("Idle for \(opts.idleUnloadMinutes, privacy: .public)m — unloading GPU models to save RAM")
                        await self.unloadGPU()
                    }
                    return
                }
            }
        }
    }

    // MARK: - Streaming Base Delegation

    func beginBaseStream() async throws { try await base.beginStream() }
    func appendBaseStream(_ samples: [Float]) async throws {
        touchActivity()
        try await base.appendStreamSamples(samples, sampleRate: 16_000)
    }
    func processBaseStream() async throws { try await base.processStream() }
    func partialBaseStreamText() async -> String { await base.partialStreamText() }
    func finishBaseStream() async throws -> (text: String, words: [WordTiming]) { try await base.finishStream() }
    func cancelBaseStream() async { await base.cancelStream() }

    /// Runs the post-processing / self-correction / selection-rewrite stage directly on a pre-transcribed text (used by benchmarks).
    func processTextOnly(
        _ rawInput: String,
        context dictationContext: DictationContext = .empty,
        options overrideOptions: TuningOptions? = nil
    ) async -> Result {
        await reloadVocabularyIfNeeded()
        let opts = overrideOptions ?? currentOptions
        if opts.engineMode == .hybrid && opts.postProcessingMode != .off {
            let fuserModel = await fuser.currentModel
            if fuserModel != opts.fuserModel {
                await ensureHybridLoaded(opts)
            }
        }
        return await finalizeTranscript(
            rawCandidate: rawInput,
            route: opts.engineMode == .aneSolo ? "ane-solo" : "agree",
            choices: 0,
            baseText: rawInput,
            qwenText: nil,
            baseMs: 0,
            qwenMs: 0,
            fuseMs: 0,
            modelSummary: "text-only",
            options: opts,
            context: dictationContext
        )
    }

    private func promptMode(_ opts: TuningOptions, _ context: DictationContext) -> ContextPromptMode {
        opts.contextAwarenessEnabled && !context.isSensitiveField ? opts.contextPromptMode : .off
    }

    func recognizeSecondPass(
        _ samples: [Float], draft: String, context: DictationContext, options opts: TuningOptions
    ) async -> (text: String?, ms: Int) {
        touchActivity()
        // With no primary words to verify, a standalone stretch of typing
        // or room noise can become a fluent made-up sentence. Only skip the
        // second reading if the speech detector also found no voice. The
        // complete continuous reading still participates at finalization.
        if draft.isEmpty, samples.count <= 32 * 16_000, let vad,
           let activity = try? await vad.process(samples), !activity.isEmpty,
           !activity.contains(where: { $0.probability > 0.3 }),
           activity.lazy.filter({ $0.probability > 0.2 }).prefix(2).count < 2 {
            return (nil, 0)
        }
        let variant = await qwen.currentVariant
        let currentFuser = await fuser.currentModel
        if variant != opts.qwenASRVariant || currentFuser != opts.fuserModel {
            await ensureHybridLoaded(opts)
        }
        let prompt = samples.count <= 32_000 && draft.isEmpty
            ? "" : context.recognitionPrompt(mode: promptMode(opts, context), draft: draft)
        return await timed { () -> String? in
            guard let text = await self.qwen.transcribe(samples, context: prompt, draft: draft) else { return nil }
            let count = text.split(whereSeparator: \.isWhitespace).count
            let implausible = count > 4 + samples.count * 6 / 16_000
            if implausible || TextCleaner.echoesPrompt(text, prompt: prompt, draft: draft) {
                // Prefer the continuous reading over prompt text invented
                // in a short, quiet, or noisy window.
                return nil
            }
            return text
        }
    }

    /// File input, non-streaming backends and recovery from a failed stream.
    func transcribe(
        _ samples: [Float],
        dictationContext: DictationContext = .empty,
        options overrideOptions: TuningOptions? = nil
    ) async throws -> Result {
        let opts = overrideOptions ?? currentOptions
        if opts.engineMode == .aneSolo {
            await prepareContextVocabularyIfNeeded(options: opts, context: dictationContext)
        }
        async let baseRun = timed { try await self.base.transcribe(samples, sampleRate: 16_000) }
        let second: (text: String?, ms: Int) = opts.engineMode == .hybrid
            ? await recognizeSecondPass(samples, draft: "", context: dictationContext, options: opts)
            : (nil, 0)
        let (rawBase, baseMs) = try await baseRun
        return await finishRecognition(
            rawBase: rawBase, baseMs: baseMs, rawQwen: second.text, qwenMs: second.ms,
            options: opts, context: dictationContext
        )
    }

    /// Reconcile complete readings, then apply selection commands, cleanup,
    /// replacements and cursor adaptation exactly once per dictation.
    func finishRecognition(
        rawBase rawA: String, baseMs: Int, rawQwen rawB: String?, qwenMs: Int,
        options opts: TuningOptions, context dictationContext: DictationContext, review: Fuser.Review? = nil
    ) async -> Result {
        await reloadVocabularyIfNeeded()
        touchActivity()
        if opts.engineMode == .aneSolo || opts.postProcessingMode == .off {
            let model = opts.engineMode == .hybrid
                ? "\(opts.baseModel.shortName) + Qwen3-ASR \(opts.qwenASRVariant.rawValue)"
                : opts.baseModel.shortName + (await base.hasVocabularyBoosting ? " + CTC" : "")
            return await finalizeTranscript(
                rawCandidate: rawB.flatMap { $0.isEmpty ? nil : $0 } ?? rawA, route: "ane-solo", choices: 0,
                baseText: rawA, qwenText: rawB, baseMs: baseMs, qwenMs: qwenMs, fuseMs: 0,
                modelSummary: model,
                options: opts, context: dictationContext
            )
        }
        let (personalSnap, spellerSnap) = stateLock.withLock { (personal, speller) }
        let contextTerms = (opts.contextAwarenessEnabled && !dictationContext.isSensitiveField) ? dictationContext.extractedTerms : []
        let promptMode = promptMode(opts, dictationContext)
        let qwenPrompt = dictationContext.recognitionPrompt(mode: promptMode, draft: rawA)
        let a = spellerSnap.normalize(rawA, contextTerms: contextTerms)

        guard let rawB, !rawB.isEmpty else {
            return await finalizeTranscript(
                rawCandidate: rawA,
                route: "base-only",
                choices: 0,
                baseText: rawA,
                qwenText: nil,
                baseMs: baseMs,
                qwenMs: qwenMs,
                fuseMs: 0,
                modelSummary: opts.baseModel.shortName,
                options: opts,
                context: dictationContext
            )
        }

        let b = spellerSnap.normalize(rawB, contextTerms: contextTerms)
        let disagreements = Disagreements(
            a: a,
            b: b,
            terms: personalSnap,
            contextTerms: contextTerms,
            baseHasNativePunctuation: opts.baseModel.hasNativePunctuation,
            qwenHadContext: !qwenPrompt.isEmpty,
            removeFillers: opts.removeFillers,
            collapseStutters: opts.collapseStutters
        )
        let count = disagreements.choiceCount
        let sentences = disagreements.sentences()
        let modelSummary = "\(opts.baseModel.shortName) + Qwen3-ASR \(opts.qwenASRVariant.rawValue) + \(opts.fuserModel.displayName)"

        if count == 0 {
            let joined = Disagreements.join(sentences.map(\.b))
            return await finalizeTranscript(
                rawCandidate: joined,
                route: "agree",
                choices: 0,
                baseText: rawA,
                qwenText: rawB,
                baseMs: baseMs,
                qwenMs: qwenMs,
                fuseMs: 0,
                modelSummary: modelSummary,
                options: opts,
                context: dictationContext, review: review
            )
        }

        var parts: [String] = []
        var fuseMs = 0
        var fellBack = false
        for sentence in sentences {
            guard sentence.disputed, !Task.isCancelled else {
                parts.append(sentence.b)
                continue
            }
            let previous = parts.last
            let vocabulary = Vocabulary.relevant(
                to: [sentence.disputedText], personal: personalSnap, context: contextTerms, builtIn: Vocabulary.builtIn
            )
            let (fused, ms) = await timed {
                await self.fuser.fuse(
                    sentence.a, sentence.b, draft: sentence.b, context: previous,
                    vocabulary: vocabulary, sentence: sentence, review: review
                )
            }
            fuseMs += ms
            if let fused, !fused.isEmpty {
                parts.append(Disagreements.merge(fused, into: [sentence], vocabulary: vocabulary))
            } else {
                parts.append(sentence.b)
                fellBack = true
            }
        }
        let joined = Disagreements.join(parts)
        return await finalizeTranscript(
            rawCandidate: joined,
            route: fellBack ? "qwen-fallback" : "fuse",
            choices: count,
            baseText: rawA,
            qwenText: rawB,
            baseMs: baseMs,
            qwenMs: qwenMs,
            fuseMs: fuseMs,
            modelSummary: modelSummary,
            options: opts,
            context: dictationContext, review: review
        )
    }

    private func finalizeTranscript(
        rawCandidate: String,
        route: String,
        choices: Int,
        baseText: String,
        qwenText: String?,
        baseMs: Int,
        qwenMs: Int,
        fuseMs: Int,
        modelSummary: String,
        options opts: TuningOptions,
        context ctx: DictationContext,
        review: Fuser.Review? = nil
    ) async -> Result {
        let (personalSnap, termsSnap, spellerSnap, replSnap) = stateLock.withLock {
            (personal, terms, speller, replacements)
        }
        let rawText = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let contextTerms = (opts.contextAwarenessEnabled && !ctx.isSensitiveField) ? ctx.extractedTerms : []
        let activeContext = (opts.contextAwarenessEnabled && !ctx.isSensitiveField) ? ctx : .empty
        // 1. Selection voice commands (when text is selected & instruction matches a rewrite pattern).
        if opts.postProcessingMode != .off,
           opts.selectionCommandsEnabled,
           !activeContext.selectedText.isEmpty,
           SelectionCommandDetector.looksLikeCommand(rawText, selectedText: activeContext.selectedText)
        {
            if let instant = SelectionCommandDetector.tryDeterministicEdit(selected: activeContext.selectedText, instruction: rawText) {
                return Result(
                    text: instant,
                    rawText: rawText,
                    baseText: baseText,
                    qwenText: qwenText,
                    route: "rewrite",
                    choices: choices,
                    baseMs: baseMs,
                    qwenMs: qwenMs,
                    fuseMs: fuseMs,
                    cleanupMs: 0,
                    modelSummary: modelSummary,
                    contextTermsUsed: contextTerms,
                    wasSelectionRewrite: true
                )
            }
            if await fuser.isLoaded {
                let vocabForPrompt = Vocabulary.relevant(
                    to: [rawText], personal: personalSnap, context: contextTerms, builtIn: Vocabulary.builtIn
                )
                let (rewritten, rwMs) = await timed {
                    await self.fuser.rewriteSelection(
                        selected: activeContext.selectedText,
                        instruction: rawText,
                        cursorContext: activeContext,
                        vocabulary: vocabForPrompt
                    )
                }
                if let rewritten, !rewritten.isEmpty {
                    return Result(
                        text: rewritten,
                        rawText: rawText,
                        baseText: baseText,
                        qwenText: qwenText,
                        route: "rewrite",
                        choices: choices,
                        baseMs: baseMs,
                        qwenMs: qwenMs,
                        fuseMs: fuseMs,
                        cleanupMs: rwMs,
                        modelSummary: modelSummary,
                        contextTermsUsed: contextTerms,
                        wasSelectionRewrite: true
                    )
                }
            }
        }

        // 2. Verbatim Raw bypass.
        if opts.postProcessingMode == .off {
            return Result(
                text: rawText,
                rawText: rawText,
                baseText: baseText,
                qwenText: qwenText,
                route: "raw",
                choices: choices,
                baseMs: baseMs,
                qwenMs: qwenMs,
                fuseMs: fuseMs,
                cleanupMs: 0,
                modelSummary: modelSummary,
                contextTermsUsed: [],
                wasSelectionRewrite: false
            )
        }

        let started = Date()
        let terms = termsSnap + contextTerms
        let normalized = opts.engineMode == .aneSolo || route == "base-only" || modelSummary == "text-only"
            ? spellerSnap.normalize(rawText, contextTerms: contextTerms) : rawText
        var cleaned = TextCleaner.clean(
            normalized,
            options: opts, lowercasePreservingTerms: terms, replacements: replSnap
        )
        if DictationPolish.shouldRun(cleaned, options: opts), await fuser.isLoaded {
            let windows = DictationPolish.windows(cleaned)
            let protected = Set(terms.map { $0.lowercased() })
            var polished: [String] = []
            for (index, window) in windows.enumerated() {
                if let candidate = await fuser.cleanup(window, fast: opts.postProcessingMode == .auto, review: review) {
                    polished.append(DictationPolish.apply(
                        candidate, to: window, removeFillers: opts.removeFillers,
                        preservedTerms: protected,
                        initial: polished.last?.split(whereSeparator: \.isWhitespace).last
                            .map { TextCleaner.endsSentence(String($0)) } ?? true,
                        final: index == windows.count - 1
                    ))
                } else {
                    polished.append(window)
                }
            }
            cleaned = polished.joined(separator: " ")
        }
        if opts.smartPunctuationCleanup {
            cleaned = DictationPolish.finish(cleaned)
        }
        let cleanupMs = Int(Date().timeIntervalSince(started) * 1000)
        let adapted = activeContext.placed(cleaned, preserving: terms)

        return Result(
            text: adapted,
            rawText: rawText,
            baseText: baseText,
            qwenText: qwenText,
            route: route,
            choices: choices,
            baseMs: baseMs,
            qwenMs: qwenMs,
            fuseMs: fuseMs,
            cleanupMs: cleanupMs,
            modelSummary: modelSummary,
            contextTermsUsed: contextTerms,
            wasSelectionRewrite: false,
            beforePlacement: cleaned
        )
    }

    /// Case and terminal punctuation depend on the current caret, not on
    /// a potentially stale snapshot from the beginning of a long recording.
    func place(_ result: Result, at context: DictationContext) -> String {
        guard let text = result.beforePlacement else { return result.text }
        guard !context.isSensitiveField, context.hasCaret else { return text }
        let protected = stateLock.withLock { terms } + result.contextTermsUsed
        return context.placed(text, preserving: protected)
    }

    private func timed<T>(_ body: () async throws -> T) async rethrows -> (T, Int) {
        let start = Date()
        let value = try await body()
        return (value, Int(Date().timeIntervalSince(start) * 1000))
    }
}
