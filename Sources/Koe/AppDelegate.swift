import AppKit
import AVFoundation
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let statusLine = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    private let pasteLastItem = NSMenuItem(title: "Paste Last Dictation", action: #selector(pasteLast), keyEquivalent: "")
    private let pasteLastRawItem = NSMenuItem(title: "Paste Last Verbatim (Raw)", action: #selector(pasteLastRaw), keyEquivalent: "")
    private let recentMenu = NSMenu(title: "Recent Dictations")
    private let hybridModeItem = NSMenuItem(title: "Mode: Hybrid", action: #selector(selectHybridMode), keyEquivalent: "")
    private let aneModeItem = NSMenuItem(title: "Mode: ANE Solo", action: #selector(selectANEMode), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let recordingsItem = NSMenuItem(title: "Save Recordings for Tuning", action: #selector(toggleRecordings), keyEquivalent: "")

    private let settings = AppSettings.shared
    private let history = HistoryStore.shared
    private let hotkey = Hotkey()
    private let recorder = Recorder()
    private lazy var pipeline = Pipeline(options: settings.snapshot())
    private let hud = HUD()
    private var settingsWindow: SettingsWindowController?

    private var ready = false
    private var hotkeyTrusted = false
    private var isSyncingModels = false
    private var pendingModelSync = false
    private var activeSyncStatus: String?
    private var lastSyncError: String?
    private var modelLoad: Task<Void, Never>?
    private var recording = false
    private var captureFeed: LiveTranscription.Audio.Continuation?
    private var startLiveTask: Task<(LiveTranscription, DictationContext), Never>?
    private var finishTailTask: Task<Void, Never>?
    private var previousSession: Task<Void, Never>?
    private var pendingSessions = 0
    private var sampleBusy = false
    private lazy var voiceSamples = VoiceSamplesSession(
        canBegin: { [weak self] in
            guard let self else { return false }
            return !self.recording && self.pendingSessions == 0 && !self.isSyncingModels
        },
        onRecordingChanged: { [weak self] busy in
            guard let self else { return }
            self.sampleBusy = busy
            self.hotkey.isSuspended = busy
            if !busy && self.pendingModelSync { self.scheduleModelSync() }
        },
        transcribe: { [weak self] samples in
            guard let self else { throw CancellationError() }
            let opts = self.settings.snapshot()
            let outcome = try await self.pipeline.replay(samples, options: opts)
            return outcome.result.text
        }
    )
    private var resumedDuringTail = false
    private var recordingOptions = TuningOptions()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        buildMenu()
        setIcon(.loading)

        settingsWindow = SettingsWindowController(
            settings: settings,
            history: history,
            pipeline: pipeline,
            hotkey: hotkey,
            voiceSamples: voiceSamples,
            onPasteHistory: { [weak self] text in
                self?.pasteSavedText(text)
            },
            onModelReloadRequested: { [weak self] in
                self?.scheduleModelSync()
            },
            onVocabularyChanged: { [weak self] in
                guard let self else { return }
                Task { await self.pipeline.reloadVocabularyIfNeeded(force: true) }
            }
        )

        syncHotkeySettings()
        syncRecorderSettings()
        settings.onHotkeyConfigChanged = { [weak self] in self?.syncHotkeySettings() }
        settings.onRecorderConfigChanged = { [weak self] in self?.syncRecorderSettings() }
        settings.onModelConfigChanged = { [weak self] in
            self?.refreshModeMenuChecks()
            self?.scheduleModelSync()
        }
        settings.onIdleTimerChanged = { [weak self] in
            guard let self else { return }
            self.pipeline.updateOptions(self.settings.snapshot())
            self.pipeline.syncIdleTimer()
        }

        hotkey.onPress = { [unowned self] in startRecording() }
        hotkey.onLock = { [unowned self] in
            if self.recording { self.hud.show(.lockedListening) }
        }
        hotkey.onRelease = { [unowned self] in finishRecording() }
        hotkey.onCancel = { [unowned self] in cancelRecording() }
        hotkey.onShortTap = { [unowned self] in
            if resumedDuringTail { finishRecording() } else { cancelRecording() }
        }
        hotkey.onPasteLast = { [unowned self] in pasteLast() }

        recorder.onLevel = { [unowned self] level in
            Task { @MainActor in self.hud.model.level = level }
        }

        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        installHotkeyWhenTrusted()
        // Avoid spending the first context deadline reading the dictionary.
        Task.detached { _ = Vocabulary.isDictionaryWord("dictionary") }
        scheduleModelSync()

        // Bring the GPU and Neural Engine back up after sleep, before the next key press.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [unowned self] _ in
            Task { @MainActor in
                guard !self.recording, !self.sampleBusy, self.pendingSessions == 0, self.modelLoad == nil else { return }
                let warm = Task { await self.pipeline.warmUp() }
                self.previousSession = warm
                await warm.value
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            settingsWindow?.open(tab: .general)
        }
        return true
    }

    // MARK: Dictation

    private func startRecording() {
        if recording, let tail = finishTailTask {
            // A quick re-press during hangover means the speaker is continuing.
            captureFeed?.yield(.released(false))
            resumedDuringTail = true
            tail.cancel()
            finishTailTask = nil
            hud.show(.listening)
            return
        }
        guard !recording, !sampleBusy else { return }
        // One ordered stream from the very first audio callback, including
        // pre-roll, even while the AX request or a prior dictation drains.
        let (input, feed) = LiveTranscription.Audio.makeStream()
        recorder.onCapture = { if !$0.isEmpty { feed.yield(.samples($0)) } }

        do {
            try recorder.start()
        } catch {
            feed.finish()
            recorder.onCapture = { _ in }
            setStatus("Microphone unavailable")
            return
        }

        captureFeed = feed
        resumedDuringTail = false
        recording = true
        let opts = settings.snapshot()
        recordingOptions = opts
        let front = NSWorkspace.shared.frontmostApplication
        let frontName = front?.localizedName
        let frontPID = front?.processIdentifier
        let recentTexts = Array(
            history.entries
                .filter { Date().timeIntervalSince($0.timestamp) <= 600 && frontName != nil && $0.appName == frontName }
                .prefix(3)
                .map(\.text)
        )
        let previous = previousSession
        let loading = modelLoad
        startLiveTask = Task { [pipeline] in
            let ctx = await Self.boundedContext(
                recent: recentTexts, screen: opts.screenContextEnabled,
                expectedPID: frontPID, metadataOnly: !opts.contextAwarenessEnabled
            )
            self.settingsWindow?.updateLastContext(opts.contextAwarenessEnabled ? ctx : .empty)
            // The stateful recognizer is shared. A second key press starts
            // capturing immediately, but mustn't reset the first stream.
            await previous?.value
            await loading?.value
            let session = await pipeline.startLive(options: opts, context: ctx, audio: (input, feed))
            return (session, ctx)
        }
        if loading == nil { pipeline.wakeGPU() }
        setIcon(.recording)
        hud.show(.listening)
    }

    private static func boundedContext(
        recent: [String], screen: Bool, expectedPID: pid_t?, placementOnly: Bool = false, metadataOnly: Bool = false
    ) async -> DictationContext {
        // AX can block inside an uncooperative app. A task group would wait
        // for its cancelled child at scope exit, defeating the deadline.
        let (stream, result) = AsyncStream<DictationContext>.makeStream()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(placementOnly ? 35 : 60)) {
            result.finish()
        }
        Task.detached(priority: .userInitiated) {
            result.yield(ContextCapture.capture(
                recentDictations: recent, includeScreenContext: screen, placementOnly: placementOnly,
                expectedPID: expectedPID, metadataOnly: metadataOnly,
                onFocused: { result.yield($0) }
            ))
            result.finish()
        }
        var context = DictationContext.empty
        context.processID = expectedPID
        for await snapshot in stream where snapshot.processID == expectedPID { context = snapshot }
        return context
    }

    private func finishRecording() {
        guard recording, finishTailTask == nil else { return }
        hud.show(.transcribing)
        let released = Date()
        captureFeed?.yield(.released(true))
        let opts = recordingOptions

        finishTailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.recorder.waitForTail(milliseconds: opts.releaseTailMs, adaptive: opts.adaptiveReleaseTail)
            guard !Task.isCancelled, self.recording else { return }
            self.pendingSessions += 1
            self.previousSession = self.finishTailTask
            self.finishTailTask = nil

            let samples = self.recorder.stop()
            self.captureFeed = nil
            self.recorder.onCapture = { _ in }
            let duration = Double(samples.count) / self.recorder.sampleRate
            let liveStart = self.startLiveTask
            self.startLiveTask = nil
            self.recording = false
            self.setIcon(self.ready ? .idle : .loading)

            var heldForReview = false
            defer {
                self.sessionEnded()
                if heldForReview && !self.recording && self.pendingSessions == 0 { self.hud.showSavedNotice() }
            }
            guard let (session, ctx) = await liveStart?.value else { return }
            do {
                let outcome = try await session.finish(samples)
                let result = outcome.result
                guard !result.text.isEmpty else { return }
                // The caret can move during a long dictation or while a
                // previous paste drains. Never use the old selection blindly.
                var current = await Self.boundedContext(
                    recent: [], screen: false, expectedPID: ctx.processID,
                    placementOnly: true, metadataOnly: !opts.contextAwarenessEnabled
                )
                let targetChanged = ctx.processID.map { NSWorkspace.shared.frontmostApplication?.processIdentifier != $0 } ?? false
                let failedEdit = opts.selectionCommandsEnabled && opts.postProcessingMode != .off &&
                    !result.wasSelectionRewrite &&
                    SelectionCommandDetector.looksLikeCommand(result.rawText, selectedText: ctx.selectedText)
                let canPaste = !targetChanged && !failedEdit && ctx.canInsert(in: current, rewriting: result.wasSelectionRewrite)
                // The placement check does not re-read the window title.
                // Keep its code-file hint only within the same focused field.
                if canPaste, ctx.focus != nil, ctx.isCodeEditor { current.isCodeEditor = true }
                let spacing: SpacingMode = result.wasSelectionRewrite ? .none : opts.spacingMode
                let placed = self.pipeline.place(result, at: current)
                if canPaste {
                    Paster.paste(placed, spacing: spacing, context: current)
                } else {
                    log.info("Automatic paste withheld after a focus or selection change or unavailable edit")
                }
                // Keep sensitive dictations out of history, saved recordings,
                // and the next request's vocabulary.
                guard !ctx.isSensitiveField, !current.isSensitiveField else { return }
                heldForReview = !canPaste
                let pasteMs = Int(Date().timeIntervalSince(released) * 1000)
                let text = canPaste ? placed : result.text
                // Last Captured Context can show all candidates in memory.
                // Keep unrelated material from the window out of History.
                let usedTerms = result.contextTermsUsed.filter { text.contains($0) }
                let audioFile = Recordings.save(samples, sampleRate: self.recorder.sampleRate, transcript: text)
                let entry = HistoryEntry(
                    text: text,
                    rawText: result.qwenText.flatMap { $0.isEmpty ? nil : $0 } ?? result.baseText,
                    baseText: result.baseText,
                    qwenText: result.qwenText,
                    route: result.route,
                    durationSeconds: duration,
                    tailMs: pasteMs,
                    baseMs: result.baseMs,
                    qwenMs: result.qwenMs,
                    fuseMs: result.fuseMs,
                    cleanupMs: result.cleanupMs,
                    segments: outcome.segments,
                    modelSummary: result.modelSummary,
                    audioFilename: audioFile,
                    appName: ctx.appName,
                    contextTerms: usedTerms.isEmpty ? nil : usedTerms,
                    selectedText: canPaste && result.wasSelectionRewrite ? ctx.selectedText : nil,
                    wasContextUsed: opts.contextAwarenessEnabled && ctx.hasAnyTextContext
                )
                self.history.append(entry)
                log.info("\(duration, format: .fixed(precision: 1), privacy: .public)s audio → \(pasteMs, privacy: .public)ms to paste; \(outcome.segments, privacy: .public) seg(s), \(result.route, privacy: .public)")
            } catch {
                log.error("transcription failed: \(error, privacy: .public)")
            }
        }
    }

    private func cancelRecording() {
        guard recording else { return }
        finishTailTask?.cancel()
        finishTailTask = nil
        _ = recorder.stop()
        captureFeed = nil
        recorder.onCapture = { _ in }
        let liveStart = startLiveTask
        startLiveTask = nil
        pendingSessions += 1
        previousSession = Task {
            if let (session, _) = await liveStart?.value { await session.cancel() }
            sessionEnded()
        }
        recording = false
        setIcon(ready ? .idle : .loading)
        hud.hide()
    }

    private func sessionEnded() {
        pendingSessions -= 1
        guard !recording, pendingSessions == 0 else { return }
        previousSession = nil
        hud.hide()
        if pendingModelSync { scheduleModelSync() }
    }

    // MARK: Setup & Sync

    private func syncHotkeySettings() {
        hotkey.binding = settings.dictationShortcut
        hotkey.triggerMode = settings.triggerMode
        hotkey.doubleTapLock = settings.doubleTapLock
        hotkey.pasteLastBinding = settings.pasteLastShortcut
        updateMenuStatusLine()
        if ready && !isSyncingModels {
            settingsWindow?.updateModelState(
                status: readyStatusText(),
                isSwitching: false,
                progress: nil,
                error: lastSyncError
            )
        }
    }

    private func syncRecorderSettings() {
        recorder.selectedDeviceUID = settings.selectedMicUID
        recorder.warmFor = TimeInterval(settings.keepMicWarmSeconds)
    }

    private func scheduleModelSync() {
        pendingModelSync = true
        guard !isSyncingModels, !recording, !sampleBusy, pendingSessions == 0 else { return }
        isSyncingModels = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.pendingModelSync {
                self.pendingModelSync = false
                let opts = self.settings.snapshot()
                await self.runModelSync(opts)
            }
            self.isSyncingModels = false
            self.modelLoad = nil
        }
        modelLoad = task
    }

    private func runModelSync(_ opts: TuningOptions) async {
        let initialMessage = ready ? "Switching models…" : "Loading \(opts.baseModel.shortName)…"
        lastSyncError = nil
        activeSyncStatus = initialMessage
        settingsWindow?.updateModelState(
            status: initialMessage,
            isSwitching: true,
            progress: nil,
            error: nil
        )
        updateMenuStatusLine()

        let (stream, continuation) = AsyncStream.makeStream(of: Pipeline.ModelSyncEvent.self)
        let consumer = Task { @MainActor [weak self] in
            for await event in stream {
                self?.handleModelSyncEvent(event)
            }
        }
        await pipeline.syncModels(opts) { event in
            continuation.yield(event)
        }
        continuation.finish()
        await consumer.value
    }

    private func handleModelSyncEvent(_ event: Pipeline.ModelSyncEvent) {
        ready = event.baseReady
        if !recording {
            setIcon(ready ? .idle : .loading)
        }

        switch event.phase {
        case .loading:
            lastSyncError = nil
            activeSyncStatus = event.message
            settingsWindow?.updateModelState(
                status: event.message,
                isSwitching: true,
                progress: event.progress,
                error: nil
            )
        case .ready:
            lastSyncError = nil
            activeSyncStatus = nil
            settingsWindow?.updateModelState(
                status: readyStatusText(),
                isSwitching: false,
                progress: nil,
                error: nil,
                refreshMemory: true
            )
        case .error:
            lastSyncError = event.message
            activeSyncStatus = nil
            settingsWindow?.updateModelState(
                status: ready ? readyStatusText() : event.message,
                isSwitching: false,
                progress: nil,
                error: event.message,
                refreshMemory: true
            )
        }
        updateMenuStatusLine()
    }

    private func installHotkeyWhenTrusted() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary), hotkey.install() {
            hotkeyTrusted = true
            updateMenuStatusLine()
            return
        }
        hotkeyTrusted = false
        updateMenuStatusLine()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                guard AXIsProcessTrusted(), self.hotkey.install() else { return }
                timer.invalidate()
                self.hotkeyTrusted = true
                self.updateMenuStatusLine()
            }
        }
    }

    // MARK: Menus

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Koe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self

        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let historyItem = NSMenuItem(title: "History & Inspector…", action: #selector(openHistory), keyEquivalent: "")
        historyItem.target = self
        menu.addItem(historyItem)

        let samplesItem = NSMenuItem(title: "Voice Samples…", action: #selector(openVoiceSamples), keyEquivalent: "")
        samplesItem.target = self
        menu.addItem(samplesItem)

        let vocabItem = NSMenuItem(title: "Vocabulary & Replacements…", action: #selector(openVocabulary), keyEquivalent: "")
        vocabItem.target = self
        menu.addItem(vocabItem)

        menu.addItem(.separator())

        pasteLastItem.target = self
        pasteLastRawItem.target = self
        menu.addItem(pasteLastItem)
        menu.addItem(pasteLastRawItem)

        let recentItem = NSMenuItem(title: "Recent Dictations", action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu
        menu.addItem(recentItem)

        menu.addItem(.separator())

        hybridModeItem.target = self
        aneModeItem.target = self
        menu.addItem(hybridModeItem)
        menu.addItem(aneModeItem)

        menu.addItem(.separator())

        loginItem.target = self
        recordingsItem.target = self
        menu.addItem(loginItem)
        menu.addItem(recordingsItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Koe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        statusItem.menu = menu
        refreshModeMenuChecks()
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        recordingsItem.state = settings.saveRecordings ? .on : .off
        refreshModeMenuChecks()

        if let latest = history.entries.first {
            let preview = latest.text.count > 44 ? latest.text.prefix(44) + "…" : latest.text
            let keyText = settings.pasteLastShortcut.map { " (\($0.displayName))" } ?? ""
            pasteLastItem.title = "Paste Last\(keyText): \(preview)"
            pasteLastItem.isEnabled = true

            if let raw = latest.rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                let rawPreview = raw.count > 40 ? raw.prefix(40) + "…" : raw
                pasteLastRawItem.title = "Paste Last Verbatim: \(rawPreview)"
                pasteLastRawItem.isEnabled = true
            } else {
                pasteLastRawItem.title = "Paste Last Verbatim (Raw)"
                pasteLastRawItem.isEnabled = false
            }
        } else {
            pasteLastItem.title = "Nothing dictated yet"
            pasteLastItem.isEnabled = false
            pasteLastRawItem.title = "Paste Last Verbatim (Raw)"
            pasteLastRawItem.isEnabled = false
        }

        recentMenu.removeAllItems()
        let recent = Array(history.entries.prefix(5))
        if recent.isEmpty {
            let empty = NSMenuItem(title: "No history yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentMenu.addItem(empty)
        } else {
            for entry in recent {
                let preview = entry.text.count > 55 ? entry.text.prefix(55) + "…" : entry.text
                let item = NSMenuItem(title: preview, action: #selector(copyHistoryEntry(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.text
                recentMenu.addItem(item)
            }
        }
    }

    private func refreshModeMenuChecks() {
        hybridModeItem.state = settings.engineMode == .hybrid ? .on : .off
        aneModeItem.state = settings.engineMode == .aneSolo ? .on : .off
    }

    @objc private func openSettings() {
        settingsWindow?.open(tab: .general)
    }

    @objc private func openHistory() {
        settingsWindow?.open(tab: .history)
    }

    @objc private func openVoiceSamples() {
        settingsWindow?.open(tab: .voiceSamples)
    }

    @objc private func openVocabulary() {
        settingsWindow?.open(tab: .vocabulary)
    }

    @objc private func selectHybridMode() {
        settings.engineMode = .hybrid
    }

    @objc private func selectANEMode() {
        settings.engineMode = .aneSolo
    }

    @objc private func pasteLast() {
        guard let latest = history.entries.first else { return }
        pasteSavedText(latest.text)
    }

    @objc private func pasteLastRaw() {
        guard let raw = history.entries.first?.rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
        pasteSavedText(raw)
    }

    private func pasteSavedText(_ text: String) {
        let spacing = settings.spacingMode
        let metadataOnly = !settings.contextAwarenessEnabled || spacing != .smart
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        Task {
            let current = await Self.boundedContext(
                recent: [], screen: false, expectedPID: pid, placementOnly: true, metadataOnly: metadataOnly
            )
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            Paster.paste(text, spacing: spacing, context: current)
        }
    }

    @objc private func copyHistoryEntry(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            log.error("login item change failed: \(error, privacy: .public)")
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleRecordings() {
        settings.saveRecordings.toggle()
        recordingsItem.state = settings.saveRecordings ? .on : .off
    }

    private func readyPrompt() -> String {
        let key = settings.dictationShortcut.displayName
        return settings.triggerMode == .hold ? "Hold \(key) to dictate" : "Press \(key) to dictate"
    }

    private func readyStatusText() -> String {
        let modeLabel = settings.engineMode == .aneSolo ? "ANE Solo" : settings.fuserModel.displayName
        return "\(readyPrompt()) · \(modeLabel)"
    }

    private func updateMenuStatusLine() {
        if !hotkeyTrusted {
            statusLine.title = "Grant Accessibility access in System Settings"
            return
        }
        if let activeSyncStatus {
            statusLine.title = activeSyncStatus
        } else if ready {
            if lastSyncError != nil {
                statusLine.title = "\(readyStatusText()) (GPU fallback)"
            } else {
                statusLine.title = readyStatusText()
            }
        } else {
            statusLine.title = lastSyncError ?? "Model failed to load"
        }
    }

    private func setStatus(_ text: String) {
        statusLine.title = text
    }

    private enum IconState { case loading, idle, recording }

    /// The menu bar shows 声: dimmed while models load, red while recording.
    private func setIcon(_ state: IconState) {
        let color: NSColor = switch state {
        case .loading: .tertiaryLabelColor
        case .idle: .labelColor
        case .recording: NSColor(srgbRed: 0.84, green: 0.24, blue: 0.17, alpha: 1)
        }
        statusItem.button?.attributedTitle = NSAttributedString(string: "声", attributes: [
            .font: NSFont(name: "HiraMinProN-W6", size: 15) ?? .menuBarFont(ofSize: 15),
            .foregroundColor: color,
        ])
        statusItem.button?.setAccessibilityLabel("Koe")
    }
}
