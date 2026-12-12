import FluidAudio
import Foundation

/// Parakeet runs continuously across pauses. Only the GPU's second reading
/// is windowed. Keep the original audio until both readings are complete so
/// a failed stream or a missed VAD block can't silently discard speech.
final class LiveTranscription {
    enum Event {
        case samples([Float])
        case released(Bool)
    }
    typealias Audio = AsyncStream<Event>

    struct Outcome {
        let result: Pipeline.Result
        let segments: Int
        let tailMs: Int
        var usedEarlyPass = false
        var releaseToTextMs: Int?
    }

    private struct Part {
        let text: String?
        let ms: Int
        let range: Range<Int>
    }

    private static let block = VadManager.chunkSize
    // Four quiet 10 ms frames are enough to start a speculative read.
    // Recording continues. Every subsequent frame and the continuous
    // transcript are checked again before the result is usable.
    private static let earlyQuietFrames = 4
    private let pipeline: Pipeline
    private let vad: VadManager?
    private let options: TuningOptions
    private let context: DictationContext
    private let nativeStreaming: Bool
    private let minSegment: Int
    private let maxSegment: Int
    private let pauseBlocks: Int

    private let input: Audio
    private let feed: Audio.Continuation
    private var consumer: Task<Void, Never>?

    // Owned by the consumer until stop() joins it.
    private var streamStarted = false
    private var streamFedSamples = 0
    private var samples: [Float] = []
    private var segmentStart = 0
    private var draftStart = 0
    private var pending: [Task<Part, Never>] = []
    private var preview: Task<Void, Never>?
    private let review = Fuser.Review()
    private var early: (end: Int, task: Task<Part, Never>)?

    init(
        pipeline: Pipeline,
        vad: VadManager?,
        options: TuningOptions,
        dictationContext: DictationContext = .empty,
        nativeStreaming: Bool,
        audio: (Audio, Audio.Continuation)
    ) {
        self.pipeline = pipeline
        self.vad = vad
        self.options = options
        self.context = dictationContext
        self.nativeStreaming = nativeStreaming
        self.minSegment = max(6, Int(round(options.minSegmentSeconds))) * 16_000
        self.maxSegment = max(28 * 16_000, options.wholeDictationOnly ? 30 * 16_000 : minSegment)
        self.pauseBlocks = max(2, Int(ceil(options.pauseThresholdSeconds * 16_000 / Double(Self.block))))
        (input, feed) = audio
        consumer = Task { await consume() }
    }

    func append(_ chunk: [Float]) {
        feed.yield(.samples(chunk))
    }

    func release() {
        feed.yield(.released(true))
    }

    func stop() async {
        feed.finish()
        await consumer?.value
    }

    func cancel() async {
        consumer?.cancel()
        await stop()
        preview?.cancel()
        early?.task.cancel()
        for task in pending { task.cancel() }
        if streamStarted {
            await pipeline.cancelBaseStream()
            streamStarted = false
        }
    }

    /// The file replay harness delivers frames faster than real time. Let
    /// already submitted work finish to simulate time spent speaking.
    func settle() async {
        _ = await pending.last?.value
        await preview?.value
    }

    func finish(_ recording: [Float]) async throws -> Outcome {
        let released = Date()
        await stop()
        preview?.cancel()
        guard streamStarted, streamFedSamples <= recording.count, segmentStart <= recording.count else {
            if streamStarted { await cancel() }
            return try await replay(recording, since: released)
        }
        do {
            if recording.count > streamFedSamples {
                try await pipeline.appendBaseStream(Array(recording[streamFedSamples...]))
            }
            let hasTail = options.engineMode == .hybrid && segmentStart < recording.count
            let shortTail = hasTail && (segmentStart == 0 ? recording.count < 16_000 : recording.count - segmentStart <= 56_000)
            if let early, early.end > recording.count ||
                Recorder.tailIsActive(recording, recentFrames: Self.earlyQuietFrames + (recording.count - early.end + 159) / 160) {
                early.task.cancel()
                self.early = nil
            }
            if hasTail && !shortTail && early == nil {
                // Run concurrently with Parakeet flushing its final frames.
                await submit(Array(recording[segmentStart...]), isFinal: true)
            }
            let base = try await pipeline.finishBaseStream()
            streamStarted = false
            let baseMs = Int(Date().timeIntervalSince(released) * 1000)
            var usedEarlyPass = false
            if let early {
                // Acoustic quiet alone isn't enough. A new word emitted by
                // the continuous recognizer also invalidates the early read.
                let moreWords = base.words.last.map { Int($0.startTime * 16_000) > early.end } ?? false
                if moreWords {
                    early.task.cancel()
                    await submit(Array(recording[segmentStart...]), isFinal: true, transcript: base.text)
                } else {
                    pending.append(early.task)
                    usedEarlyPass = true
                }
            } else if shortTail {
                let tail = Array(recording[segmentStart...])
                // A final pause may have been reviewed already. Avoid
                // decoding a standalone window of room noise as "Okay."
                // A word from either the continuous stream or the speech
                // detector is sufficient to request a second reading.
                let hasWords = base.words.last.map { Int($0.startTime * 16_000) >= segmentStart + 2_560 } ?? false
                let needsSecondPass = hasWords || (segmentStart == 0 && !base.text.isEmpty)
                let activity = needsSecondPass ? nil : try? await vad?.process(tail)
                if needsSecondPass || activity?.contains(where: { $0.probability > 0.25 }) != false {
                    if segmentStart > 0 {
                        // The last pause may already have finished a window.
                        // An isolated breath or key click is a poor ASR input.
                        // Supply a few seconds of real speech as an anchor.
                        let start = max(0, segmentStart - 40_000)
                        let draft = base.words.filter { Int($0.startTime * 16_000) >= start }.map(\.word)
                        pending.append(secondPass(Array(recording[start...]), start: start, draft: draft.joined(separator: " ")))
                    } else {
                        await submit(tail, isFinal: true, transcript: base.text)
                    }
                }
            }
            let second = await Self.collect(pending, base: base.text, fallback: base.words)
            let result = await pipeline.finishRecognition(
                rawBase: base.text, baseMs: baseMs, rawQwen: second.text,
                qwenMs: second.ms, options: options, context: context, review: review
            )
            return Outcome(result: result, segments: max(1, pending.count),
                           tailMs: Int(Date().timeIntervalSince(released) * 1000), usedEarlyPass: usedEarlyPass)
        } catch {
            log.error("Stream flush failed, replaying the full recording: \(error.localizedDescription, privacy: .public)")
            await cancel()
            return try await replay(recording, since: released)
        }
    }

    private func replay(_ recording: [Float], since released: Date) async throws -> Outcome {
        let result = try await pipeline.transcribe(recording, dictationContext: context, options: options)
        return Outcome(result: result, segments: 1, tailMs: Int(Date().timeIntervalSince(released) * 1000))
    }

    private func consume() async {
        guard nativeStreaming else {
            feed.finish() // the batch path reads the recorder's own copy
            return
        }
        do {
            try await pipeline.beginBaseStream()
            streamStarted = true
            var state = VadStreamState.initial()
            var quiet = 0
            var offset = 0
            var releaseAt: Int?
            var nextAttempt = 0
            for await event in input {
                if Task.isCancelled { return }
                switch event {
                case .released(let released):
                    early?.task.cancel()
                    early = nil
                    releaseAt = released ? samples.count : nil
                    // A physical key release often reaches the microphone
                    // just after the event. Include that transient before
                    // looking for quiet instead of decoding the tail twice.
                    nextAttempt = samples.count + min(80, max(0, options.releaseTailMs - 100)) * 16
                case .samples(let chunk):
                    samples.append(contentsOf: chunk)
                }
                if let releaseAt, early == nil, options.engineMode == .hybrid,
                   samples.count >= nextAttempt, samples.count >= (segmentStart == 0 ? 16_000 : 56_000),
                   samples.count - releaseAt <= max(0, options.releaseTailMs - 50) * 16 {
                    nextAttempt = samples.count + 320
                    // Spend part of the key-up grace period on recognition.
                    // Keep recording and invalidate the result on any restart.
                    if !Recorder.tailIsActive(samples, recentFrames: Self.earlyQuietFrames) {
                        let partial = await pipeline.partialBaseStreamText()
                        let task = secondPass(samples, transcript: partial)
                        early = (segmentStart + samples.count, task)
                    }
                }
                while streamFedSamples + Self.block <= offset + samples.count {
                    let end = streamFedSamples + Self.block
                    let block = Array(samples[(streamFedSamples - offset)..<(end - offset)])
                    try await pipeline.appendBaseStream(block)
                    try await pipeline.processBaseStream()
                    streamFedSamples = end
                    guard options.engineMode == .hybrid else {
                        samples.removeFirst(Self.block)
                        offset = end
                        continue
                    }

                    if let vad, let result = try? await vad.processStreamingChunk(block, state: state) {
                        state = result.state
                        quiet = result.probability < 0.25 ? quiet + 1 : 0
                    } else {
                        quiet = 0
                    }
                    let length = end - segmentStart
                    guard releaseAt == nil, length >= minSegment || length >= maxSegment else { continue }
                    // Find a real valley between words even when the VAD
                    // groups an entire spoken paragraph as continuous speech.
                    let eligible = !options.wholeDictationOnly && length >= minSegment
                    let gap = (eligible || length >= maxSegment)
                        ? Self.quietCut(in: samples, end: end - offset, frames: length >= minSegment + 80_000 ? 12 : 20)
                        : nil
                    let cut: Int
                    let overlap: Int
                    if eligible && quiet >= pauseBlocks && quiet * Self.block < length {
                        cut = end - quiet * Self.block / 2
                        overlap = 0
                    } else if let gap {
                        cut = gap + offset
                        overlap = 0
                    } else if length >= maxSegment {
                        cut = end
                        overlap = 32_000
                    } else {
                        continue
                    }
                    await submit(Array(samples[..<(cut - offset)]), isFinal: false)
                    segmentStart = cut - overlap
                    samples.removeFirst(segmentStart - offset)
                    offset = segmentStart
                    quiet = 0
                }
            }
        } catch {
            log.error("Live recognition failed, retaining complete audio: \(error.localizedDescription, privacy: .public)")
            preview?.cancel()
            early?.task.cancel()
            for task in pending { task.cancel() }
            await pipeline.cancelBaseStream()
            streamStarted = false
        }
    }

    /// Use the last four seconds to estimate background energy. Look for
    /// consecutive quiet 10 ms frames, avoiding a cut on a single plosive.
    static func quietCut(in audio: [Float], end: Int, frames: Int) -> Int? {
        let frame = 160
        let start = max(0, end - 64_000)
        guard frames > 0, end <= audio.count, end - start >= frame * 50 else { return nil }
        let levels = audio.withUnsafeBufferPointer { buffer in
            stride(from: start, through: end - frame, by: frame).map { i in
                Recorder.computeRMS(UnsafeBufferPointer(rebasing: buffer[i..<(i + frame)]))
            }
        }
        let sorted = levels.sorted()
        let threshold = max(0.00035, min(sorted[sorted.count / 10] * 1.75, sorted[sorted.count * 9 / 10] * 0.58))
        var quiet = 0
        for i in levels.indices.suffix(26 + frames) {
            quiet = levels[i] < threshold ? quiet + 1 : 0
            if quiet >= frames { return start + (i + 1 - frames / 2) * frame }
        }
        return nil
    }

    private func secondPass(_ audio: [Float], transcript: String) -> Task<Part, Never> {
        let draft = transcript.split(whereSeparator: \.isWhitespace).dropFirst(draftStart).joined(separator: " ")
        return secondPass(audio, start: segmentStart, draft: draft)
    }

    private func secondPass(_ audio: [Float], start: Int, draft: String) -> Task<Part, Never> {
        let previous = pending.last
        let range = start..<(start + audio.count)
        return Task { [pipeline, options, context] in
            _ = await previous?.value
            guard !Task.isCancelled else { return Part(text: nil, ms: 0, range: range) }
            let pass = await pipeline.recognizeSecondPass(audio, draft: draft, context: context, options: options)
            return Part(text: pass.text, ms: pass.ms, range: range)
        }
    }

    private func submit(_ audio: [Float], isFinal: Bool, transcript: String? = nil) async {
        let partial: String
        if let transcript { partial = transcript } else { partial = await pipeline.partialBaseStreamText() }
        pending.append(secondPass(audio, transcript: partial))
        draftStart = partial.split(whereSeparator: \.isWhitespace).count

        // Use time spent speaking to edit prior sentences. This never
        // commits a prefix. Finish reconciles the full pair of transcripts
        // and only reuses work on exactly matching sentences.
        preview?.cancel()
        guard !isFinal, !partial.isEmpty, context.selectedText.isEmpty,
              options.postProcessingMode != .off else { return }
        preview = Task(priority: .utility) { [pending, pipeline, options, context, review] in
            let second = await Self.collect(pending, base: partial)
            guard !Task.isCancelled, let text = second.text else { return }
            _ = await pipeline.finishRecognition(
                rawBase: partial, baseMs: 0, rawQwen: text, qwenMs: second.ms,
                options: options, context: context, review: review
            )
        }
    }

    private static func collect(
        _ parts: [Task<Part, Never>], base: String, fallback: [WordTiming] = []
    ) async -> (text: String?, ms: Int) {
        var second = ""
        var ms = 0, covered = 0
        var hasSecondPass = false
        for task in parts {
            let part = await task.value
            ms += part.ms
            defer { covered = part.range.upperBound }
            if let text = part.text, !text.isEmpty {
                if part.range.lowerBound >= covered {
                    second = join(second, text, base: base)
                    hasSecondPass = true
                    continue
                } else if let joined = stitch(second, text) {
                    second = joined
                    hasSecondPass = true
                    continue
                }
            }
            // Missing or unalignable window. Fill just this region with
            // time-aligned words from the continuous reading. Its full text
            // independently supplies any word straddling a boundary.
            let gap = covered..<part.range.upperBound
            let recovered = fallback.filter { gap.contains(Int($0.startTime * 16_000)) }.map(\.word)
            if !recovered.isEmpty {
                second += (second.isEmpty ? "" : " ") + recovered.joined(separator: " ")
            }
        }
        return (hasSecondPass ? second : nil, ms)
    }

    /// Independent GPU windows often end in a period even at a pause
    /// inside a sentence. Trust a matching, uninterrupted three-word run
    /// from the primary recognizer for punctuation at that boundary.
    static func join(_ previous: String, _ next: String, base: String) -> String {
        guard !previous.isEmpty else { return next }
        let fallback = previous + " " + next
        guard previous.hasSuffix("."), !previous.hasSuffix(".."),
              let word = next.split(separator: " ").first else { return fallback }
        let head = previous.split(separator: " ").suffix(2)
        guard head.count == 2 else { return fallback }
        let target = (Array(head) + [word]).map { Vocabulary.letters(String($0)) }
        let words = base.split(whereSeparator: \.isWhitespace)
        guard words.count >= 3 else { return fallback }
        for i in stride(from: words.count - 3, through: 0, by: -1) {
            guard words[i..<(i + 3)].map({ Vocabulary.letters(String($0)) }) == target else { continue }
            let mark = words[i + 1].last
            guard mark.map({ !".?!".contains($0) }) == true else { break }
            let lower = words[i + 2].first?.isLowercase == true &&
                !word.dropFirst().contains(where: \.isUppercase)
            let right = lower ? next.prefix(1).lowercased() + next.dropFirst() : next
            return String(previous.dropLast()) + (mark == "," ? ", " : " ") + right
        }
        return fallback
    }

    /// Anchor overlapping audio on shared words, favoring the longest run
    /// and keeping the *second* window's ending. Without a reliable anchor,
    /// use the uninterrupted ANE reading instead of guessing a cut.
    static func stitch(_ previous: String, _ next: String) -> String? {
        let left = previous.split(whereSeparator: \.isWhitespace)
        let right = next.split(whereSeparator: \.isWhitespace)
        let a = left.suffix(14).map { Vocabulary.letters(String($0)) }
        let b = right.prefix(14).map { Vocabulary.letters(String($0)) }
        var best: (i: Int, j: Int, length: Int)?
        for i in a.indices {
            for j in b.indices {
                var n = 0
                while i + n < a.count && j + n < b.count && !a[i + n].isEmpty && a[i + n] == b[j + n] {
                    n += 1
                }
                if n >= 2 && j <= 4 && a.count - (i + n) <= 5 && n > (best?.length ?? 0) { best = (i, j, n) }
            }
        }
        guard let best else { return nil }
        let midpoint = best.length / 2
        let prefix = left.prefix(left.count - a.count + best.i + midpoint)
        return (prefix + right.dropFirst(best.j + midpoint)).joined(separator: " ")
    }
}
