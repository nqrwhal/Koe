import AVFoundation

/// When enabled, keeps each dictation's audio and transcript locally for tuning and History playback.
enum Recordings {
    static let defaultsKey = "saveRecordings"
    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Koe/Recordings")

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    @discardableResult
    static func save(_ samples: [Float], sampleRate: Double, transcript: String) -> String? {
        guard enabled, !samples.isEmpty else { return nil }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let stamp = ISO8601DateFormatter()
            stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let name = stamp.string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let wavName = name + ".wav"
            let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            let wav = folder.appendingPathComponent(wavName)
            let text = folder.appendingPathComponent(name + ".txt")
            let file = try AVAudioFile(forWriting: wav, settings: format.settings)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: wav.path)
            try file.write(from: buffer)
            file.close()
            try transcript.write(to: text, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: text.path)
            return wavName
        } catch {
            log.error("saving recording failed: \(error, privacy: .public)")
            return nil
        }
    }
}
