import AppKit
import AVFoundation
import FluidAudio
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class VoiceSamplesSession: ObservableObject {
    @Published private(set) var samples: [VoiceSample] = []
    @Published private(set) var isRecording = false
    @Published private(set) var isTranscribing = false
    @Published private(set) var busyMessage: String?
    @Published private(set) var startedAt = Date()
    @Published private(set) var level: Float = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var position: TimeInterval = 0
    @Published var selection: UUID? { didSet { if oldValue != selection { stopPlayback() } } }
    @Published var message: String?
    @Published var style = VoiceSample.Style.dictation
    @Published var environment = VoiceSample.Environment.quiet
    @Published var prompt: String?
    @Published var edits: [UUID: String] = [:]

    private let store = VoiceSamplesStore()
    private let canBegin: () -> Bool
    private let onRecordingChanged: (Bool) -> Void
    private let transcribe: (([Float]) async throws -> String)?
    private var task: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var playbackTimer: Timer?
    private var lastLevelUpdate = Date.distantPast
    private lazy var recorder: Recorder = {
        let recorder = Recorder()
        recorder.warmFor = 0
        recorder.onLevel = { [weak self] value in
            guard let self, self.isRecording, Date().timeIntervalSince(self.lastLevelUpdate) > 0.05 else { return }
            self.lastLevelUpdate = Date()
            self.level = value
        }
        return recorder
    }()

    var canTranscribe: Bool { transcribe != nil }
    var isBusy: Bool { isRecording || busyMessage != nil }
    var selected: VoiceSample? { samples.first { $0.id == selection } }
    var readingIndex: Int? { ReadingPrompt.all.firstIndex { $0.spoken == prompt } }

    func nextReading() {
        let index = (readingIndex ?? -1) + 1
        prompt = ReadingPrompt.all.indices.contains(index) ? ReadingPrompt.all[index].spoken : nil
    }

    init(
        canBegin: @escaping () -> Bool = { true },
        onRecordingChanged: @escaping (Bool) -> Void = { _ in },
        transcribe: (([Float]) async throws -> String)? = nil
    ) {
        self.canBegin = canBegin
        self.onRecordingChanged = onRecordingChanged
        self.transcribe = transcribe
    }

    func load() {
        guard !isBusy else { return }
        do {
            samples = try store.load()
            if selected == nil { selection = samples.first?.id }
        } catch {
            message = "Couldn’t read saved samples. \(error.localizedDescription)"
        }
    }

    func start(device: String?) {
        guard !isBusy else { return }
        stopPlayback()
        message = nil
        busyMessage = "Checking microphone access…"
        task = Task {
            defer { busyMessage = nil }
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard !Task.isCancelled else { return }
            guard allowed else {
                message = "Allow Koe to use the microphone in System Settings under Privacy & Security."
                return
            }
            guard canBegin() else {
                message = "Finish your current dictation first."
                return
            }
            recorder.selectedDeviceUID = device
            do {
                try recorder.start()
                startedAt = Date()
                isRecording = true
                onRecordingChanged(true)
            } catch {
                message = "Couldn’t start recording. Check the microphone in General."
            }
        }
    }

    func finish(options: TuningOptions) {
        guard isRecording, busyMessage == nil else { return }
        busyMessage = "Finishing…"
        task = Task {
            defer { busyMessage = nil }
            await recorder.waitForTail(milliseconds: options.releaseTailMs, adaptive: options.adaptiveReleaseTail)
            guard !Task.isCancelled else { return }
            stop(save: true)
        }
    }

    func stop(save: Bool) {
        guard isRecording else { return }
        let audio = recorder.stop()
        isRecording = false
        level = 0
        onRecordingChanged(false)
        guard save else { return }
        guard !audio.isEmpty else {
            message = "No audio arrived. Check the microphone in General."
            return
        }
        do {
            let sample = try store.add(audio, environment: environment, style: style,
                                       kind: prompt == nil ? .spontaneous : .prompted, prompt: prompt)
            insert(sample)
        } catch {
            message = "Couldn’t save this recording. \(error.localizedDescription)"
        }
    }

    func close() {
        task?.cancel()
        stop(save: false)
        stopPlayback()
    }

    func importWAVs() {
        guard !isBusy else { return }
        stopPlayback()
        let panel = NSOpenPanel()
        panel.directoryURL = Recordings.folder
        panel.allowedContentTypes = [.wav]
        panel.allowsMultipleSelection = true
        panel.prompt = "Import"
        panel.message = "Choose recordings to copy into Voice Samples. Matching Koe transcripts will be unverified drafts."
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        message = nil
        busyMessage = "Importing…"
        task = Task {
            defer { busyMessage = nil }
            var failures = 0
            for (i, url) in urls.enumerated() {
                guard !Task.isCancelled else { return }
                busyMessage = "Importing \(i + 1) of \(urls.count)…"
                do {
                    let sample = try await Task.detached(priority: .userInitiated) { [store] in
                        let audio = try AudioConverter().resampleAudioFile(url)
                        // Only open sibling transcripts from Koe's own recording directory.
                        let txt = url.deletingPathExtension().appendingPathExtension("txt").resolvingSymlinksInPath()
                        let known = txt.deletingLastPathComponent().path == Recordings.folder.resolvingSymlinksInPath().path
                        let draft = known ? try? String(contentsOf: txt, encoding: .utf8) : nil
                        return try store.add(audio, environment: .unknown, style: .unspecified, kind: .imported, draft: draft)
                    }.value
                    insert(sample)
                } catch {
                    failures += 1
                }
            }
            if failures > 0 { message = "Couldn’t import \(failures) of \(urls.count) recordings." }
        }
    }

    func makeDraft(_ sample: VoiceSample) {
        guard !isBusy, let transcribe else { return }
        guard canBegin() else {
            message = "Finish your current dictation first."
            return
        }
        stopPlayback()
        message = nil
        busyMessage = "Transcribing on this Mac…"
        isTranscribing = true
        onRecordingChanged(true)
        task = Task {
            // A cancelled task must still finish using the recognizer
            // before normal dictation can start another stream.
            defer {
                isTranscribing = false
                onRecordingChanged(false)
                busyMessage = nil
            }
            do {
                let url = store.audio(sample.id)
                let audio = try await Task.detached { try AudioConverter().resampleAudioFile(url) }.value
                try Task.checkCancellation()
                let draft = try await transcribe(audio).trimmingCharacters(in: .whitespacesAndNewlines)
                try Task.checkCancellation()
                guard !draft.isEmpty else {
                    message = "Koe didn’t hear any words. You can still enter the text by hand."
                    return
                }
                update(sample) { $0.draft = draft }
            } catch {
                if !Task.isCancelled { message = "Couldn’t transcribe this sample. \(error.localizedDescription)" }
            }
        }
    }

    private func insert(_ sample: VoiceSample) {
        samples.insert(sample, at: 0)
        selection = sample.id
    }

    @discardableResult
    func update(_ sample: VoiceSample, change: (inout VoiceSample) -> Void) -> Bool {
        guard let index = samples.firstIndex(where: { $0.id == sample.id }) else { return false }
        var updated = samples[index]
        change(&updated)
        do {
            try store.save(updated)
            samples[index] = updated
            if sample.reference != updated.reference {
                edits[sample.id] = updated.reference == nil ? sample.reference : nil
            }
            message = nil
            return true
        } catch {
            message = "Couldn’t save changes. \(error.localizedDescription)"
            return false
        }
    }

    func reveal(_ sample: VoiceSample) {
        NSWorkspace.shared.activateFileViewerSelecting([store.audio(sample.id), store.metadata(sample.id)])
    }

    func trash(_ sample: VoiceSample) {
        stopPlayback()
        let files = [store.metadata(sample.id), store.audio(sample.id)]
        NSWorkspace.shared.recycle(files) { [weak self] _, error in
            Task { @MainActor in
                self?.edits[sample.id] = nil
                self?.load()
                if let error { self?.message = "Couldn’t move the sample to Trash. \(error.localizedDescription)" }
            }
        }
    }

    func playOrPause(_ sample: VoiceSample) {
        if isPlaying {
            player?.pause()
            playbackTimer?.invalidate()
            isPlaying = false
            return
        }
        do {
            let source = try AVAudioPlayer(contentsOf: store.audio(sample.id))
            source.currentTime = position
            guard source.play() else { throw CocoaError(.fileReadCorruptFile) }
            player = source
            isPlaying = true
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isPlaying, let player = self.player else { return }
                    if player.isPlaying { self.position = player.currentTime } else { self.stopPlayback() }
                }
            }
        } catch {
            message = "Couldn’t play this recording. \(error.localizedDescription)"
        }
    }

    func seek(_ time: TimeInterval) {
        position = time
        player?.currentTime = time
    }

    private func stopPlayback() {
        playbackTimer?.invalidate()
        player?.stop()
        player = nil
        isPlaying = false
        position = 0
    }
}
