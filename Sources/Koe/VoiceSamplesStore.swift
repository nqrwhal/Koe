import AVFoundation
import Foundation

/// The human-readable script is also the source of the in-app reading
/// prompts. Quoted lines contain the desired paste for a spoken correction.
struct ReadingPrompt: Equatable {
    let spoken: String
    var expected: String

    static let all: [ReadingPrompt] = {
        guard let url = Bundle.main.url(forResource: "ReadAloud", withExtension: "md"),
              let script = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parse(script)
    }()

    static func parse(_ script: String) -> [ReadingPrompt] {
        var prompts: [ReadingPrompt] = []
        for line in script.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("> "), !prompts.isEmpty {
                prompts[prompts.count - 1].expected = String(trimmed.dropFirst(2))
            } else if let dot = trimmed.firstIndex(of: "."), Int(trimmed[..<dot]) == prompts.count + 1 {
                let sentence = String(trimmed[dot...].dropFirst()).trimmingCharacters(in: .whitespaces)
                if !sentence.isEmpty { prompts.append(ReadingPrompt(spoken: sentence, expected: sentence)) }
            }
        }
        return prompts
    }
}

struct VoiceSample: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable { case spontaneous, prompted, imported }
    enum Style: String, Codable, CaseIterable {
        case dictation, conversation, unspecified
        var title: String { self == .unspecified ? "Unspecified" : rawValue.capitalized }
    }
    enum Environment: String, Codable, CaseIterable {
        case quiet, voices, music, fan, traffic, outdoors, distance, other, unknown

        var title: String {
            switch self {
            case .quiet: return "Quiet room"
            case .voices: return "Background voices"
            case .music: return "Music or TV"
            case .fan: return "Fan or machinery"
            case .traffic: return "Traffic"
            case .outdoors: return "Outdoors or wind"
            case .distance: return "Distant microphone"
            case .other: return "Other"
            case .unknown: return "Unknown"
            }
        }
    }

    let schemaVersion: Int
    let id: UUID
    let createdAt: Date
    let durationSeconds: Double
    var environment: Environment
    var style: Style
    let kind: Kind
    let prompt: String?
    var draft: String?
    // The benchmark target comes from explicit confirmation or an imported
    // recording reviewed against a script, never the generated transcript.
    var reference: String?
    var reviewNote: String?

    var reading: ReadingPrompt? { ReadingPrompt.all.first { $0.spoken == prompt } }
}

/// A pair of sibling files per recording. A clip is visible to the benchmark
/// only once the WAV is closed and its JSON metadata is atomically published.
struct VoiceSamplesStore: Sendable {
    var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Koe/VoiceSamples", isDirectory: true)

    func audio(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".wav") }
    func metadata(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

    func load() throws -> [VoiceSample] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return [] }
        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files.compactMap { url -> VoiceSample? in
            guard url.pathExtension == "json", let data = try? Data(contentsOf: url),
                  let sample = try? decoder.decode(VoiceSample.self, from: data),
                  sample.schemaVersion == 1, sample.durationSeconds > 0, sample.durationSeconds < Double(UInt32.max),
                  metadata(sample.id).lastPathComponent == url.lastPathComponent,
                  fm.fileExists(atPath: audio(sample.id).path) else { return nil }
            return sample
        }.sorted { $0.createdAt > $1.createdAt }
    }

    func save(_ sample: VoiceSample) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = metadata(sample.id)
        try encoder.encode(sample).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func add(
        _ samples: [Float], environment: VoiceSample.Environment, style: VoiceSample.Style,
        kind: VoiceSample.Kind, prompt: String? = nil, draft: String? = nil
    ) throws -> VoiceSample {
        guard !samples.isEmpty, let frames = AVAudioFrameCount(exactly: samples.count) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let sample = VoiceSample(
            schemaVersion: 1, id: UUID(), createdAt: Date(), durationSeconds: Double(frames) / 16_000,
            environment: environment, style: style, kind: kind, prompt: prompt, draft: draft
        )
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = audio(sample.id)
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ])
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
                  let channel = buffer.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
            buffer.frameLength = frames
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
            try file.write(from: buffer)
            file.close()
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try save(sample)
            return sample
        } catch {
            try? fm.removeItem(at: metadata(sample.id))
            try? fm.removeItem(at: url)
            throw error
        }
    }

    static func selfTest() throws {
        let readings = ReadingPrompt.parse("# Script\n1. Is it ready?\n2. Go now, sorry, tomorrow.\n   > Go tomorrow.")
        guard readings.count == 2, readings.first?.expected == "Is it ready?", readings.last?.expected == "Go tomorrow.",
              Bundle.main.bundleURL.pathExtension != "app" || !ReadingPrompt.all.isEmpty
        else { throw CocoaError(.fileReadCorruptFile) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = VoiceSamplesStore(folder: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let speech = (0..<1_600).map { Float(sin(Double($0) * 0.1)) / 4 }
        var item = try store.add(speech, environment: .voices, style: .conversation,
                                 kind: .imported, draft: "An unconfirmed transcript.")
        let file = try AVAudioFile(forReading: store.audio(item.id))
        let settings = file.fileFormat.settings
        guard file.length == speech.count, file.fileFormat.sampleRate == 16_000,
              file.fileFormat.channelCount == 1, settings[AVLinearPCMBitDepthKey] as? Int == 16,
              let loaded = try store.load().first, loaded.id == item.id, loaded.durationSeconds == 0.1,
              loaded.draft == item.draft, loaded.reference == nil else { throw CocoaError(.fileReadCorruptFile) }
        item.reference = "A corrected transcript."
        try store.save(item)
        let stored = try store.load()
        guard stored.count == 1, stored.first?.reference == item.reference, stored.first?.draft == item.draft else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
