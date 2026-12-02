import AppKit
import AVFoundation
import Dispatch
import FluidAudio

private func runCLI(_ body: @escaping @Sendable () async throws -> Int32) -> Never {
    Task {
        do {
            let code = try await body()
            exit(code)
        } catch {
            FileHandle.standardError.write("Error: \(error)\n".data(using: .utf8)!)
            exit(1)
        }
    }
    dispatchMain()
}

let args = Array(CommandLine.arguments.dropFirst())

// koe --self-test : run fast deterministic unit checks on TextCleaner, Disagreements, Vocabulary, Numbers.
if args.contains("--self-test") {
    runCLI {
        @Sendable func check(_ cond: Bool, _ msg: String) {
            if !cond {
                FileHandle.standardError.write("FAIL: \(msg)\n".data(using: .utf8)!)
                exit(1)
            }
        }
        let opts = TuningOptions()
        let personal = ["Koe", "Wispr Flow", "Qwen"]
        let speller = Speller(terms: personal + Vocabulary.builtIn, personal: personal)
        let repls = ReplacementStore.defaultsTemplate

        // 1. Intra-word punctuation repair: "tuning,s"
        let fixed1 = TextCleaner.clean(
            "Some things are maybe slightly better UI and UX, better settings, tuning,s maybe like lower overall memory usage.",
            options: opts, lowercasePreservingTerms: Vocabulary.builtIn, replacements: repls
        )
        check(!fixed1.contains("tuning,s"), "tuning,s should be repaired, got: \(fixed1)")
        check(fixed1.contains("tunings,"), "tuning,s should become tunings,, got: \(fixed1)")

        // 2. Personal vocabulary deterministic match: "Whisper Flow" -> "Wispr Flow"
        let norm2 = speller.normalize("Basically, I want to be closer to other voice keyboards like Whisper Flow.")
        check(norm2.contains("Wispr Flow"), "Whisper Flow should normalize to Wispr Flow, got: \(norm2)")

        // 3. Disagreements alignment: Qwen rogue comma & mid-sentence cap & "tuning,s"
        let dis = Disagreements(
            a: "While maintaining on-device dictation.",
            b: "While maintaining on device, dictation.",
            terms: personal,
            baseHasNativePunctuation: true
        )
        let disJoined = Disagreements.join(dis.sentences().map(\.b))
        check(!disJoined.contains("device,"), "Spurious comma after device should be dropped, got: \(disJoined)")

        let dis2 = Disagreements(
            a: "While maintaining on device dictation.",
            b: "While maintaining on device, dictation.",
            terms: personal,
            baseHasNativePunctuation: true
        )
        let dis2Joined = Disagreements.join(dis2.sentences().map(\.b))
        check(!dis2Joined.contains("device,"), "Spurious comma after unhyphenated device should be dropped, got: \(dis2Joined)")

        let disCap = Disagreements(
            a: "And finally, the last one.",
            b: "And Finally, the last one.",
            terms: personal,
            baseHasNativePunctuation: true
        )
        let disCapJoined = Disagreements.join(disCap.sentences().map(\.b))
        check(disCapJoined == "And finally, the last one.", "Mid-sentence cap should be fixed, got: \(disCapJoined)")

        let disRoguePeriod = Disagreements(
            a: "Basically I want to be closer to other voice keyboards.",
            b: "Basically, um, I want to. Be closer to other voice keyboards.",
            terms: personal,
            baseHasNativePunctuation: true
        )
        let disRogueJoined = Disagreements.join(disRoguePeriod.sentences().map(\.b))
        check(!disRogueJoined.contains("to. Be"), "Rogue mid-clip period after 'to' should be dropped, got: \(disRogueJoined)")

        // 4. Lowercase after period + filler/stutter cleanup
        let fixed4 = TextCleaner.clean(
            "Um, we need the the logging. if it fails, uh, dot env is ready.",
            options: opts, lowercasePreservingTerms: Vocabulary.builtIn, replacements: repls
        )
        check(fixed4 == "We need the logging. If it fails, .env is ready.", "Cleanup mismatch, got: \(fixed4)")

        // 5. Preserve numbers, dotted technical terms, and sentence-start dotfiles
        let fixed5 = TextCleaner.clean(
            "Use Next.js and 30,000 rows on port 8080.",
            options: opts, lowercasePreservingTerms: Vocabulary.builtIn, replacements: repls
        )
        check(fixed5 == "Use Next.js and 30,000 rows on port 8080.", "Preservation mismatch, got: \(fixed5)")

        let fixed6 = TextCleaner.clean(
            "dot env is ready.",
            options: opts, lowercasePreservingTerms: Vocabulary.builtIn, replacements: repls
        )
        check(fixed6 == ".env is ready.", "Sentence-start dotfile mismatch, got: \(fixed6)")

        // 6. KeyBinding JSON round-trip and display names
        let chord = KeyBinding.defaultPasteLast
        let encodedChord = try JSONEncoder().encode(chord)
        let decodedChord = try JSONDecoder().decode(KeyBinding.self, from: encodedChord)
        check(decodedChord == chord && decodedChord.displayName == "⌥⇧V", "KeyBinding round-trip failed: \(decodedChord.displayName)")
        check(KeyBinding.defaultDictation.displayName == "Right ⌘", "Default dictation display mismatch")

        // 7. Paster spacing preparation
        check(Paster.prepareText("  Hello world.  ", spacing: .none) == "Hello world.", "Spacing .none failed")
        check(Paster.prepareText("Hello world.", spacing: .trailingSpace) == "Hello world. ", "Spacing .trailingSpace failed")

        // 8. HistoryStore persistence round-trip in temp directory
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("koe-selftest-history-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        await MainActor.run {
            let store = HistoryStore(fileURL: tempURL)
            store.append(HistoryEntry(
                text: "Test transcript",
                baseText: "test transcript",
                qwenText: nil,
                route: "ane-solo",
                durationSeconds: 1.5,
                tailMs: 28,
                baseMs: 28,
                qwenMs: 0,
                fuseMs: 0,
                segments: 1,
                modelSummary: "Parakeet Unified"
            ))
            let reloaded = HistoryStore(fileURL: tempURL)
            check(reloaded.entries.count == 1 && reloaded.entries.first?.text == "Test transcript", "HistoryStore round-trip failed")
        }

        // 9. Release tail defaults & RMS helper
        check(opts.releaseTailMs == 220 && opts.adaptiveReleaseTail, "Default release tail options mismatch")
        check(Recorder.computeRMS([Float](repeating: 0, count: 64)) == 0, "Zero signal should have zero RMS")
        check(Recorder.computeRMS([0.5, -0.5, 0.5, -0.5]) > 0.49, "Signal RMS mismatch")

        // 10. Context term extraction & secret scrubbing
        let extracted = ContextTermExtractor.extract(
            beforeCursor: "In AppDelegate.swift we deploy Immich and pgvector using sk-1234567890abcdefghijklmnop via ROCm.",
            afterCursor: "also check OPNSense.",
            selectedText: "",
            windowTitle: "Kueue — VS Code",
            screenSnippet: "Check Valkey cluster and fetchUserProfile logs. Save File Window Cancel.",
            recentDictations: []
        )
        check(extracted.contains("Immich"), "Should extract Immich, got: \(extracted)")
        check(extracted.contains("AppDelegate.swift"), "Should extract AppDelegate.swift, got: \(extracted)")
        check(extracted.contains("pgvector"), "Should extract pgvector, got: \(extracted)")
        check(extracted.contains("Kueue"), "Should extract Kueue, got: \(extracted)")
        check(extracted.contains("ROCm"), "Should extract ROCm, got: \(extracted)")
        check(!extracted.contains(where: { $0.hasPrefix("sk-") }), "Secrets must be scrubbed, got: \(extracted)")
        check(!extracted.contains("Save") && !extracted.contains("Cancel"), "UI chrome stopwords must be filtered")

        let sqlExtracted = ContextTermExtractor.extract(
            beforeCursor: "",
            afterCursor: "",
            selectedText: "",
            windowTitle: "004_pgvector.sql",
            screenSnippet: "CREATE EXTENSION IF NOT EXISTS pgvector; CREATE INDEX ON docs USING hnsw; SELECT API FROM db;",
            recentDictations: []
        )
        check(sqlExtracted.contains("pgvector") && sqlExtracted.contains("hnsw") && sqlExtracted.contains("API"), "SQL tech terms missing: \(sqlExtracted)")
        check(!sqlExtracted.contains("CREATE") && !sqlExtracted.contains("INDEX") && !sqlExtracted.contains("EXISTS") && !sqlExtracted.contains("IF"), "ALL-CAPS English SQL keywords must not extract: \(sqlExtracted)")

        // 11. Sensitive field & bundle guards
        check(ContextCapture.isSensitiveBundleID("com.1password.1password"), "1Password should be sensitive")
        check(ContextCapture.isSensitiveBundleID("com.apple.Passwords"), "Apple Passwords should be sensitive")
        check(!ContextCapture.isSensitiveBundleID("com.apple.dt.Xcode"), "Xcode should not be sensitive")
        check(ContextCapture.isSensitiveFieldMetadata(role: "AXSecureTextField", subrole: nil, label: nil), "AXSecureTextField should be sensitive")
        check(ContextCapture.isSensitiveFieldMetadata(role: "AXTextField", subrole: nil, label: "Enter your API key"), "API key field should be sensitive")
        check(!ContextCapture.isSensitiveFieldMetadata(role: "AXTextArea", subrole: nil, label: "Pinboard notes"), "Pinboard should not falsely trip pin check")

        // 12. Phonetic skeleton matching & safe context normalization
        check(Vocabulary.phoneticKey("Immich") == Vocabulary.phoneticKey("image"), "Immich/image phonetic mismatch")
        check(Vocabulary.phoneticKey("Kueue") == Vocabulary.phoneticKey("queue"), "Kueue/queue phonetic mismatch")
        check(Vocabulary.phoneticKey("Pydantic") == Vocabulary.phoneticKey("pedantic"), "Pydantic/pedantic phonetic mismatch")
        check(Vocabulary.phoneticKey("OPNSense") == Vocabulary.phoneticKey("open sense"), "OPNSense phonetic mismatch")
        check(Vocabulary.phoneticKey("ROCm") == Vocabulary.phoneticKey("rock em"), "ROCm phonetic mismatch")

        let ctxNorm1 = speller.normalize("Update appdelegate and imich right away.", contextTerms: ["AppDelegate", "Immich"])
        check(ctxNorm1.contains("AppDelegate") && ctxNorm1.contains("Immich"), "Context Speller mismatch: \(ctxNorm1)")
        let ctxNormSafe = speller.normalize("Render an image to the screen.", contextTerms: ["Immich"])
        check(ctxNormSafe.contains("image") && !ctxNormSafe.contains("Immich"), "Valid English 'image' must not be blindly overwritten by Speller: \(ctxNormSafe)")
        let ctxNoSwallow = speller.normalize("Submit to CUI cluster queue.", contextTerms: ["Kueue", "ClusterQueue"])
        check(ctxNoSwallow.contains("CUI ClusterQueue"), "Speller must not swallow adjacent word: \(ctxNoSwallow)")
        let ctxMulti = speller.normalize("Call fetch user profile in Context Capture dot Swift.", contextTerms: ["fetchUserProfile", "ContextCapture.swift"])
        check(ctxMulti.contains("fetchUserProfile") && ctxMulti.contains("ContextCapture.swift"), "Multi-word / dot identifier Speller failed: \(ctxMulti)")
        check(Vocabulary.nearMiss(in: ["image"], terms: [], contextTerms: ["Immich"], allowSingleEnglishHomophones: false) == nil, "Negative homophone suppression failed")
        check(Vocabulary.nearMiss(in: ["imich"], terms: [], contextTerms: ["Immich"], allowSingleEnglishHomophones: false)?.1 == "Immich", "Non-English phonetic nearMiss failed")
        check(Vocabulary.nearMiss(in: ["image"], terms: [], contextTerms: ["Immich"], allowSingleEnglishHomophones: true)?.1 == "Immich", "Unconditioned homophone nearMiss failed")

        // 13. Cursor-aware casing & punctuation adaptation
        let cursorMid = TextCleaner.adaptToCursorContext(
            "Check the database migration.",
            beforeCursor: "We should probably ",
            afterCursor: "before deploying.",
            preservedTerms: personal + ["Postgres"]
        )
        check(cursorMid == "check the database migration", "Mid-sentence cursor adaptation failed: \(cursorMid)")

        let cursorProper = TextCleaner.adaptToCursorContext(
            "Postgres needs an index.",
            beforeCursor: "I think ",
            afterCursor: "",
            preservedTerms: ["Postgres"]
        )
        check(cursorProper == "Postgres needs an index.", "Proper noun casing should stay capitalized: \(cursorProper)")

        // 14. Self-correction detection & deterministic fallback
        check(SelfCorrectionDetector.hasSelfCorrectionCue("Send it to John, wait no, Sarah."), "Should detect self-correction cue")
        let fallbackFix = SelfCorrectionDetector.applyDeterministicFallback("Send it to John, wait no, Sarah.")
        check(fallbackFix == "Send it to Sarah.", "Deterministic self-correction fallback failed: \(fallbackFix)")

        // 15. Selection command detector & deterministic edits
        check(SelectionCommandDetector.looksLikeCommand("Make this uppercase", selectedText: "hello world"), "Should detect selection command")
        check(!SelectionCommandDetector.looksLikeCommand("I think we should ship this feature on Friday afternoon.", selectedText: "old draft text"), "Literal replacement should not trigger command mode")
        check(SelectionCommandDetector.tryDeterministicEdit(selected: "user profile id", instruction: "make this snake case") == "user_profile_id", "Snake case transform failed")
        check(SelectionCommandDetector.tryDeterministicEdit(selected: "deploy to staging", instruction: "replace staging with production") == "deploy to production", "Deterministic replace failed")

        // 16. Anti-hallucination context leak guard
        check(TextCleaner.hasContextLeak(
            candidate: "Deploy the Immich container please check system logs before deploying",
            raw: "Deploy the Immich container",
            contextSnippets: ["please check system logs before deploying to prod"]
        ), "Should catch leaked 3-gram + word expansion")
        check(!TextCleaner.hasContextLeak(
            candidate: "Deploy the Immich container.",
            raw: "Deploy the image container",
            contextSnippets: ["Configuring Immich backup storage on NAS"]
        ), "Legitimate homophone fix must not trigger context leak")

        // 17. Paster smart spacing with before/after cursor
        let midCtx = DictationContext(
            appName: "Notes",
            bundleID: "com.apple.Notes",
            windowTitle: nil,
            beforeCursor: "Hello",
            afterCursor: "today",
            selectedText: "",
            screenSnippet: "",
            recentDictations: [],
            extractedTerms: [],
            isSensitiveField: false,
            isCodeEditor: false,
            captureMs: 1
        )
        check(Paster.prepareText("world", spacing: .smart, context: midCtx) == " world ", "Mid-sentence Paster spacing failed")

        // 18. Choppy pause-break sentence healing & Settings demo output
        let demoNorm = speller.normalize("Um, I want to use the the tuning,s for whisper flow. and dot env")
        let demoClean = TextCleaner.clean(demoNorm, options: opts, lowercasePreservingTerms: personal + Vocabulary.builtIn, replacements: repls)
        check(demoClean == "I want to use the tunings for Wispr Flow and .env", "Settings demo output mismatch: \(demoClean)")

        let capFrag1 = TextCleaner.clean("Use Wispr Flow. And .env.", options: opts, lowercasePreservingTerms: personal + Vocabulary.builtIn, replacements: repls)
        check(capFrag1 == "Use Wispr Flow and .env.", "Capitalized fragment healing failed: \(capFrag1)")

        let capFrag2 = TextCleaner.clean("Fast. But noisy.", options: opts, lowercasePreservingTerms: Vocabulary.builtIn, replacements: repls)
        check(capFrag2 == "Fast, but noisy.", "Contrastive fragment comma healing failed: \(capFrag2)")

        let danglingPrep = TextCleaner.clean("I want to. Be closer to other keyboards.", options: opts, lowercasePreservingTerms: Vocabulary.builtIn, replacements: repls)
        check(danglingPrep == "I want to be closer to other keyboards.", "Dangling preposition healing failed: \(danglingPrep)")

        let genuineTwo = TextCleaner.clean("First install dependencies. Next run migrations.", options: opts, lowercasePreservingTerms: Vocabulary.builtIn, replacements: repls)
        check(genuineTwo == "First install dependencies. Next run migrations.", "Genuine two sentences should stay separate: \(genuineTwo)")

        // 19. Prompt label stripping & capitalization after sentence-break fillers ("etc. Basically, just...")
        check(TextCleaner.stripReasoningArtifacts("A: Hello world") == "Hello world", "Failed to strip A: prefix")
        check(TextCleaner.stripReasoningArtifacts("Transcript 1: Test output") == "Test output", "Failed to strip Transcript 1: prefix")
        let hillClean = TextCleaner.clean("The models, etc. Basically, just hill climb this.", options: opts, lowercasePreservingTerms: Vocabulary.builtIn, replacements: repls)
        check(hillClean == "The models, etc. Just hill climb this.", "Capitalization after sentence-start filler failed: \(hillClean)")

        let ellipsisClean = ContextTermExtractor.extract(
            beforeCursor: "",
            afterCursor: "",
            selectedText: "",
            windowTitle: "Keyboard App Optimi...",
            screenSnippet: "",
            recentDictations: []
        )
        check(!ellipsisClean.contains(where: { $0.hasSuffix("...") }), "Ellipsis-truncated tokens should not extract: \(ellipsisClean)")

        // 20. Homophone hint keeps heard word in both A & B while exposing candidate term, and ContextPromptMode formats cleanly
        let disHint = Disagreements(
            a: "I want to design a backup system using image.",
            b: "I want to design a backup system using image.",
            terms: personal,
            contextTerms: ["Immich"],
            baseHasNativePunctuation: true,
            qwenHadContext: true
        )
        let hintSents = disHint.sentences()
        check(hintSents.count == 1 && hintSents[0].disputed, "HomophoneHint should mark sentence disputed")
        check(hintSents[0].a.contains("image") && hintSents[0].b.contains("image"), "HomophoneHint should preserve 'image' in both A & B")
        check(hintSents[0].disputedText.contains("Immich"), "HomophoneHint should include 'Immich' in disputedText")

        let ctxModes = DictationContext(
            appName: "Cursor",
            bundleID: "com.todesktop.230313mzl4w4u92",
            windowTitle: "backup.yml",
            beforeCursor: "Designing photo backup with Immich and",
            afterCursor: "",
            selectedText: "",
            screenSnippet: "",
            recentDictations: [],
            extractedTerms: ["Immich"],
            isSensitiveField: false,
            isCodeEditor: true,
            captureMs: 2
        )
        check(ctxModes.qwenContextPrompt(mode: .off).isEmpty, "ContextPromptMode.off must be empty")
        check(ctxModes.qwenContextPrompt(mode: .termsOnly) == "Technical terms: Immich", "ContextPromptMode.termsOnly mismatch")
        check(ctxModes.qwenContextPrompt(mode: .full).contains("Context: Designing photo backup with Immich and")
              && ctxModes.qwenContextPrompt(mode: .full).contains("Technical terms: Immich"), "ContextPromptMode.full mismatch")

        // 21. Orphaned filler commas & run-on sentence boundary regressions (real dictations)
        let disComma = Disagreements(
            a: "Also, I think we are now seeing a lot more run-on sentences versus proper punctuated sentences. So I think something in the last patch we just did has definitely overfitted on like adding commas, I guess. We should look into that as well.",
            b: "Also, I think we are now, um, seeing a lot more run-on sentences versus, ah, proper punctuated sentences. So, I think something in the last patch we just did has, um, definitely overfitted on, like, adding commas. I guess, we should look into that as well.",
            terms: personal,
            baseHasNativePunctuation: true
        )
        let cleanComma = TextCleaner.clean(
            Disagreements.join(disComma.sentences().map(\.b)),
            options: opts,
            lowercasePreservingTerms: Vocabulary.builtIn,
            replacements: repls
        )
        check(!cleanComma.contains("now,") && !cleanComma.contains("versus,") && !cleanComma.contains("has,"), "Orphaned filler commas leaked: \(cleanComma)")
        check(cleanComma.contains("now seeing") && cleanComma.contains("versus proper") && cleanComma.contains("I guess. We should"), "Sentence boundary lost: \(cleanComma)")

        let disRex = Disagreements(
            a: "Okay, I haven't been here for the past like hour or so previously the UI was launching engines fine, it was just showing paywall, clicking cancel launch the VM.",
            b: "Okay, I haven't been here for the past like hour or so. Previously, the UI was launching engines fine. It was just showing a paywall. Clicking cancel, launch the VM.",
            terms: personal,
            baseHasNativePunctuation: true
        )
        let cleanRex = TextCleaner.clean(
            Disagreements.join(disRex.sentences().map(\.b)),
            options: opts,
            lowercasePreservingTerms: Vocabulary.builtIn,
            replacements: repls
        )
        check(cleanRex.contains("hour or so. Previously") && cleanRex.contains("engines fine. It"), "Run-on comma splice regressed: \(cleanRex)")
        check(TextCleaner.adaptToCursorContext("Okay, let's check.", beforeCursor: "user@mac ~/koe $ ", afterCursor: "") == "Okay, let's check.", "Terminal prompt should preserve sentence-start capitalization")

        print("ALL SELF-TESTS PASSED")
        return 0
    }
}

// koe --install-models : download every model up front (used by install.sh).
if args.contains("--install-models") {
    var fuser: FuserModel = .qwen3_1_7b
    var qwenASR: QwenASRVariant = .qwen06B4Bit
    var includeGPU = true
    var i = 0
    while i < args.count {
        if args[i] == "--fuser", i + 1 < args.count, let parsed = FuserModel(rawValue: args[i + 1]) {
            fuser = parsed
            i += 1
        } else if args[i] == "--qwen-asr", i + 1 < args.count, let parsed = QwenASRVariant(rawValue: args[i + 1]) {
            qwenASR = parsed
            i += 1
        } else if args[i] == "--ane-only" {
            includeGPU = false
        }
        i += 1
    }
    let selectedFuser = fuser
    let selectedQwenASR = qwenASR
    let withGPU = includeGPU
    runCLI {
        await ModelInstaller.run(fuser: selectedFuser, qwenASR: selectedQwenASR, includeGPU: withGPU)
    }
}

// koe --bench-ax : measure live Accessibility capture latency and extracted context 3 times.
if args.contains("--bench-ax") {
    var samples: [[String: Any]] = []
    for run in 1...3 {
        let ctx = ContextCapture.capture(includeScreenContext: true)
        samples.append([
            "run": run,
            "trusted": AXIsProcessTrusted(),
            "appName": ctx.appName ?? "",
            "bundleID": ctx.bundleID ?? "",
            "windowTitle": ctx.windowTitle ?? "",
            "captureMs": ctx.captureMs,
            "beforeChars": ctx.beforeCursor.count,
            "afterChars": ctx.afterCursor.count,
            "selectedChars": ctx.selectedText.count,
            "screenChars": ctx.screenSnippet.count,
            "extractedTerms": ctx.extractedTerms,
            "qwenPrompt": ctx.qwenContextPrompt(mode: .full),
        ])
    }
    let data = try JSONSerialization.data(withJSONObject: samples, options: [.prettyPrinted, .sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}

// koe --eval [--mode ane-solo|hybrid] [--base unified-stream|unified-batch|bark]
//            [--fuser qwen3-0.6b|qwen3.5-0.8b|qwen3-1.7b|gemma4-e2b|gemma4-e4b]
//            [--qwen-asr 0.6b-4bit|0.6b-8bit] [--context-mode off|terms|full]
//            [--no-ctc] [--whole] [--no-clean] [--post off|auto|always-llm] [--no-context] file.wav...
// koe --eval-manifest manifest.jsonl [same pipeline flags]
private func parseEvalOptions(_ tailArgs: ArraySlice<String>) -> (options: TuningOptions, positional: [String]) {
    var opts = TuningOptions()
    var positional: [String] = []
    var i = tailArgs.startIndex
    while i < tailArgs.endIndex {
        switch tailArgs[i] {
        case "--mode":
            if i + 1 < tailArgs.endIndex, let v = EngineMode(rawValue: tailArgs[i + 1]) { opts.engineMode = v; i += 1 }
        case "--base":
            if i + 1 < tailArgs.endIndex, let v = BaseModel(rawValue: tailArgs[i + 1]) { opts.baseModel = v; i += 1 }
        case "--fuser":
            if i + 1 < tailArgs.endIndex, let v = FuserModel(rawValue: tailArgs[i + 1]) { opts.fuserModel = v; i += 1 }
        case "--qwen-asr":
            if i + 1 < tailArgs.endIndex, let v = QwenASRVariant(rawValue: tailArgs[i + 1]) { opts.qwenASRVariant = v; i += 1 }
        case "--context-mode":
            if i + 1 < tailArgs.endIndex, let v = ContextPromptMode(rawValue: tailArgs[i + 1]) {
                opts.contextPromptMode = v
                if v == .off { opts.contextAwarenessEnabled = false }
                i += 1
            }
        case "--no-ctc":
            opts.ctcVocabBoosting = false
        case "--whole":
            opts.wholeDictationOnly = true
        case "--no-clean":
            opts.smartPunctuationCleanup = false
            opts.removeFillers = false
            opts.collapseStutters = false
        case "--no-context":
            opts.contextAwarenessEnabled = false
            opts.contextPromptMode = .off
        case "--post":
            if i + 1 < tailArgs.endIndex, let v = PostProcessingMode(rawValue: tailArgs[i + 1]) { opts.postProcessingMode = v; i += 1 }
        case "--min-seg":
            if i + 1 < tailArgs.endIndex, let v = Double(tailArgs[i + 1]) { opts.minSegmentSeconds = v; i += 1 }
        case "--pause":
            if i + 1 < tailArgs.endIndex, let v = Double(tailArgs[i + 1]) { opts.pauseThresholdSeconds = v; i += 1 }
        default:
            positional.append(tailArgs[i])
        }
        i += 1
    }
    return (opts, positional)
}

if let evalIdx = args.firstIndex(of: "--eval") {
    let parsed = parseEvalOptions(args[(evalIdx + 1)...])
    let evalOpts = parsed.options
    let evalFiles = parsed.positional
    if evalFiles.isEmpty {
        FileHandle.standardError.write("No wav files given to --eval\n".data(using: .utf8)!)
        exit(2)
    }
    runCLI {
        let pipeline = await MainActor.run { Pipeline(options: evalOpts) }
        try await pipeline.loadInitial(options: evalOpts) { _ in }
        await pipeline.loadRest(options: evalOpts) { msg in
            FileHandle.standardError.write("\(msg)\n".data(using: .utf8)!)
        }

        let audioConverter = AudioConverter()
        for path in evalFiles {
            let samples = try audioConverter.resampleAudioFile(URL(fileURLWithPath: path))
            let audioSeconds = Double(samples.count) / 16_000.0

            let outcome: LiveTranscription.Outcome
            if evalOpts.wholeDictationOnly && samples.count <= 30 * 16_000 {
                let start = Date()
                let r = try await pipeline.transcribe(samples, options: evalOpts)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                outcome = LiveTranscription.Outcome(text: r.text, segments: [r], tailMs: ms)
            } else {
                let live = await pipeline.startLive(options: evalOpts)!
                for start in stride(from: 0, to: samples.count, by: 160) {
                    live.append(Array(samples[start..<min(start + 160, samples.count)]))
                }
                await live.stop()
                await live.settle()
                outcome = try await live.finish(samples)
            }

            let last = outcome.segments.last
            let mem = MemoryMonitor.current()
            let row: [String: Any] = [
                "file": URL(fileURLWithPath: path).lastPathComponent,
                "audio_s": (audioSeconds * 100).rounded() / 100,
                "text": outcome.text,
                "raw_text": outcome.segments.map(\.rawText).joined(separator: " "),
                "base_text": outcome.segments.map(\.baseText).joined(separator: " "),
                "qwen_text": outcome.segments.compactMap(\.qwenText).joined(separator: " "),
                "segments": outcome.segments.count,
                "ms": outcome.tailMs,
                "route": last?.route ?? "none",
                "base_ms": outcome.segments.map(\.baseMs).reduce(0, +),
                "qwen_ms": outcome.segments.map(\.qwenMs).reduce(0, +),
                "fuse_ms": outcome.segments.map(\.fuseMs).reduce(0, +),
                "cleanup_ms": outcome.segments.map(\.cleanupMs).reduce(0, +),
                "footprint_mb": mem.footprintMB,
                "mlx_active_mb": mem.mlxActiveMB,
                "mlx_cache_mb": mem.mlxCacheMB,
            ]
            print(String(data: try JSONSerialization.data(withJSONObject: row), encoding: .utf8)!)
        }
        return 0
    }
}

if let manifestIdx = args.firstIndex(of: "--eval-manifest") {
    let parsed = parseEvalOptions(args[(manifestIdx + 1)...])
    let baseOpts = parsed.options
    guard let manifestPath = parsed.positional.first else {
        FileHandle.standardError.write("No manifest jsonl given to --eval-manifest\n".data(using: .utf8)!)
        exit(2)
    }

    struct ManifestCase: Decodable {
        let id: String
        let wav: String?
        let raw_input: String?
        let before_cursor: String?
        let after_cursor: String?
        let selected_text: String?
        let screen_snippet: String?
        let app_name: String?
        let bundle_id: String?
        let window_title: String?
        let recent_dictations: [String]?
        let is_sensitive: Bool?
        let use_context: Bool?
        let post_processing: String?
        let selection_commands: Bool?
    }

    runCLI {
        let rawManifest = try String(contentsOfFile: manifestPath, encoding: .utf8)
        let lines = rawManifest.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let decoder = JSONDecoder()

        let pipeline = await MainActor.run { Pipeline(options: baseOpts) }
        try await pipeline.loadInitial(options: baseOpts) { _ in }
        await pipeline.loadRest(options: baseOpts) { msg in
            FileHandle.standardError.write("\(msg)\n".data(using: .utf8)!)
        }

        let audioConverter = AudioConverter()
        for line in lines {
            let item = try decoder.decode(ManifestCase.self, from: Data(line.utf8))
            var caseOpts = baseOpts
            if let useCtx = item.use_context { caseOpts.contextAwarenessEnabled = useCtx }
            if let postStr = item.post_processing, let postMode = PostProcessingMode(rawValue: postStr) {
                caseOpts.postProcessingMode = postMode
            }
            if let selCmd = item.selection_commands { caseOpts.selectionCommandsEnabled = selCmd }

            let before = item.before_cursor ?? ""
            let after = item.after_cursor ?? ""
            let selected = item.selected_text ?? ""
            let screen = item.screen_snippet ?? ""
            let recent = item.recent_dictations ?? []
            let sensitive = item.is_sensitive ?? ContextCapture.isSensitiveBundleID(item.bundle_id)
            let extracted: [String] = sensitive ? [] : ContextTermExtractor.extract(
                beforeCursor: before,
                afterCursor: after,
                selectedText: selected,
                windowTitle: item.window_title,
                screenSnippet: screen,
                recentDictations: recent
            )
            let ctx = sensitive
                ? DictationContext.sensitive(appName: item.app_name, bundleID: item.bundle_id, captureMs: 0)
                : DictationContext(
                    appName: item.app_name,
                    bundleID: item.bundle_id,
                    windowTitle: item.window_title,
                    beforeCursor: before,
                    afterCursor: after,
                    selectedText: selected,
                    screenSnippet: screen,
                    recentDictations: recent,
                    extractedTerms: extracted,
                    isSensitiveField: false,
                    isCodeEditor: ContextCapture.isCodeEditorApp(
                        bundleID: item.bundle_id,
                        beforeCursor: before,
                        selectedText: selected,
                        windowTitle: item.window_title
                    ),
                    captureMs: 0
                )

            let start = Date()
            let result: Pipeline.Result
            if let wavPath = item.wav, !wavPath.isEmpty {
                let samples = try audioConverter.resampleAudioFile(URL(fileURLWithPath: wavPath))
                result = try await pipeline.transcribe(samples, dictationContext: ctx, options: caseOpts)
            } else {
                result = await pipeline.processTextOnly(item.raw_input ?? "", context: ctx, options: caseOpts)
            }
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            let mem = MemoryMonitor.current()
            let row: [String: Any] = [
                "id": item.id,
                "text": result.text,
                "raw_text": result.rawText,
                "base_text": result.baseText,
                "qwen_text": result.qwenText ?? "",
                "route": result.route,
                "extracted_terms": ctx.extractedTerms,
                "ms": elapsedMs,
                "base_ms": result.baseMs,
                "qwen_ms": result.qwenMs,
                "fuse_ms": result.fuseMs,
                "cleanup_ms": result.cleanupMs,
                "was_rewrite": result.wasSelectionRewrite,
                "footprint_mb": mem.footprintMB,
                "mlx_active_mb": mem.mlxActiveMB,
            ]
            print(String(data: try JSONSerialization.data(withJSONObject: row), encoding: .utf8)!)
        }
        return 0
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
