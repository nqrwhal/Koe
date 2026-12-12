import SwiftUI

struct VoiceSamplesView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var session: VoiceSamplesSession
    @State private var pendingTrash: VoiceSample?

    private static let prompts = [
        "Ask a teammate to investigate a bug. Include a file name and a version number.",
        "Describe your day to a friend, then ask them a question.",
        "Plan a meeting. Change your mind about the day or time as you speak.",
        "Explain a problem in your own words. Pause in the middle, then finish the thought.",
        "Give directions somewhere familiar. Mention two places with similar names.",
        "Dictate a longer request. Include a constraint that matters right at the end.",
    ]

    private var unreviewed: [VoiceSample] { session.samples.filter { $0.reference == nil } }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Voice Samples").font(.title3.weight(.semibold))
                        Text("\(session.samples.count) saved on this Mac · \(unreviewed.count) to review")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    captureControls
                }
                HStack {
                    Picker("Speaking style", selection: $session.style) {
                        Text("Dictation").tag(VoiceSample.Style.dictation)
                        Text("Conversation").tag(VoiceSample.Style.conversation)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer()
                    Picker("Environment", selection: $session.environment) {
                        ForEach(VoiceSample.Environment.allCases, id: \.self) { env in
                            Text(env.title).tag(env)
                        }
                    }
                    .labelsHidden().frame(maxWidth: 174)
                    Menu {
                        Button("Speak freely") { session.prompt = nil }
                        if !ReadingPrompt.all.isEmpty {
                            Button("Read aloud") { session.prompt = ReadingPrompt.all.first?.spoken }
                        }
                        Divider()
                        ForEach(Self.prompts, id: \.self) { prompt in
                            Button(prompt) { session.prompt = prompt }
                        }
                    } label: {
                        Label(session.readingIndex == nil ? "Prompt" : "Read aloud", systemImage: "text.bubble")
                    }
                    .fixedSize()
                }
                .disabled(session.isBusy)
                if let index = session.readingIndex {
                    HStack(spacing: 6) {
                        Menu("\(index + 1) of \(ReadingPrompt.all.count)") {
                            ForEach(ReadingPrompt.all.indices, id: \.self) { i in
                                let line = ReadingPrompt.all[i].spoken
                                Button("\(i + 1). \(line.prefix(50))\(line.count > 50 ? "…" : "")") {
                                    session.prompt = line
                                }
                            }
                        }
                        .fixedSize()
                        Button("Previous", systemImage: "chevron.left") {
                            session.prompt = ReadingPrompt.all[index - 1].spoken
                        }
                        .disabled(index == 0)
                        .help("Previous line")
                        Button("Next", systemImage: "chevron.right") { session.nextReading() }
                            .disabled(index + 1 == ReadingPrompt.all.count)
                            .help("Next line")
                        Spacer()
                        Text("⌘R to record or stop").font(.caption).foregroundStyle(.secondary)
                    }
                    .labelStyle(.iconOnly)
                    .disabled(session.isBusy)
                    Text(ReadingPrompt.all[index].spoken)
                        .font(.body).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack {
                        Text(session.prompt ?? "Speak freely, or read a short script. Each recording stays on this Mac.")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if !ReadingPrompt.all.isEmpty {
                            Button("Read aloud") { session.nextReading() }
                                .disabled(session.isBusy)
                        }
                    }
                }
                if let message = session.message {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout)
                }
            }
            .padding(16)
            Divider()
            if session.samples.isEmpty {
                ContentUnavailableView(
                    "No Samples Yet", systemImage: "waveform",
                    description: Text("Record a sample or import a saved WAV. Only text you confirm is used to measure accuracy.")
                )
            } else {
                HSplitView {
                    sampleList.frame(minWidth: 165, idealWidth: 195, maxWidth: 250)
                    if let sample = session.selected {
                        review(sample)
                            .frame(minWidth: 305)
                            .id(sample.id)
                    } else {
                        Text("Select a sample to review.").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .disabled(session.isBusy)
            }
        }
        .navigationTitle("Voice Samples")
        .onAppear { session.load() }
        .onDisappear { session.close() }
        .alert("Move this sample to Trash?", isPresented: Binding(
            get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }
        ), presenting: pendingTrash) { sample in
            Button("Move to Trash", role: .destructive) { session.trash(sample) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes the saved audio and its text from Voice Samples. Imported originals stay in place.")
        }
    }

    @ViewBuilder
    private var captureControls: some View {
        if session.isRecording {
            TimelineView(.periodic(from: session.startedAt, by: 1)) { context in
                Text(clock(context.date.timeIntervalSince(session.startedAt))).monospacedDigit()
            }
            ProgressView(value: session.level)
                .tint(.red).frame(width: 60).accessibilityLabel("Input level")
            Button("Discard") { session.stop(save: false) }
            Button("Stop & Save", systemImage: "stop.fill") { session.finish(options: settings.snapshot()) }
                .buttonStyle(.borderedProminent).tint(.red)
                .keyboardShortcut("r", modifiers: .command)
                .disabled(session.busyMessage != nil)
        } else if let status = session.busyMessage {
            ProgressView().controlSize(.small)
            Text(status).foregroundStyle(.secondary)
        } else {
            Button("Import WAV…") { session.importWAVs() }
            Button("Record", systemImage: "record.circle") { session.start(device: settings.selectedMicUID) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("r", modifiers: .command)
                .help("Record a sample with the microphone selected in General")
        }
    }

    private var sampleList: some View {
        List(session.samples, selection: $session.selection) { sample in
            HStack(spacing: 6) {
                Image(systemName: sample.reference == nil ? "circle" : "checkmark.circle.fill")
                    .foregroundStyle(sample.reference == nil ? Color.secondary : .accentColor)
                    .accessibilityLabel(sample.reference == nil ? "Needs review" : "Confirmed")
                VStack(alignment: .leading, spacing: 3) {
                    Text(sample.reference ?? sample.reading?.expected ?? sample.draft ?? sample.environment.title)
                        .font(.callout).lineLimit(1)
                    HStack {
                        Text(sample.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                        Spacer(minLength: 3)
                        Text(clock(sample.durationSeconds)).monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.vertical, 4).tag(sample.id)
        }
        .listStyle(.inset)
    }

    private func review(_ sample: VoiceSample) -> some View {
        let reading = sample.reading
        let saved = sample.reference ?? reading?.expected ?? sample.draft ?? ""
        let advance = reading != nil && sample.prompt == session.prompt && sample.reference == nil
            && session.readingIndex != ReadingPrompt.all.indices.last
        let text = Binding(get: { session.edits[sample.id] ?? saved }, set: { session.edits[sample.id] = $0 })
        let trimmed = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { session.playOrPause(sample) } label: {
                    Label(session.isPlaying ? "Pause" : "Play", systemImage: session.isPlaying ? "pause.fill" : "play.fill")
                }
                .labelStyle(.iconOnly)
                .help(session.isPlaying ? "Pause recording" : "Play recording")
                Slider(value: Binding(get: { session.position }, set: session.seek), in: 0...sample.durationSeconds)
                    .accessibilityLabel("Playback position")
                Text("\(clock(session.position)) / \(clock(sample.durationSeconds))").font(.caption.monospacedDigit())
                sampleMenu(sample)
            }
            Text("\(sample.style.title) · \(sample.environment.title)")
                .font(.caption).foregroundStyle(.secondary)
            if let prompt = sample.prompt, prompt != session.prompt, prompt != saved {
                Text(prompt).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(prompt)
            }
            Divider()
            Text(sample.reference != nil ? (sample.reviewNote ?? "Confirmed text") : (reading != nil ? "Script · Unconfirmed" :
                    (sample.draft == nil ? "Expected text" : "Machine draft · Unconfirmed")))
                .font(.headline)
            Text(reading != nil ? "If you said it differently, edit the text before confirming." :
                    "Enter exactly what Koe should paste, including punctuation. Only confirmed text is scored.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: text)
                .font(.body).autocorrectionDisabled()
                .padding(6).scrollContentBackground(.hidden)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                .accessibilityLabel("Expected text")
                .frame(minHeight: 70)
            HStack {
                if text.wrappedValue != saved {
                    Button("Revert") { session.edits[sample.id] = nil }
                } else if session.canTranscribe && reading == nil && sample.draft == nil && sample.reference == nil {
                    Button("Draft with Koe") { session.makeDraft(sample) }
                        .help("Transcribe on this Mac. The result stays unconfirmed until you review it.")
                } else if let next = unreviewed.first(where: { $0.id != sample.id }) {
                    Button("Next to review") { session.selection = next.id }
                }
                Spacer()
                Button(advance ? "Confirm & Next" : (sample.reference == nil ? "Confirm Text" : "Save Changes")) {
                    let saved = session.update(sample) { $0.reference = trimmed; $0.reviewNote = nil }
                    if saved && advance { session.nextReading() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(trimmed.isEmpty || trimmed == sample.reference)
            }
        }
        .padding(16)
    }

    private func sampleMenu(_ sample: VoiceSample) -> some View {
        Menu {
            Picker("Speaking style", selection: Binding(
                get: { sample.style }, set: { style in session.update(sample) { $0.style = style } }
            )) {
                ForEach(VoiceSample.Style.allCases, id: \.self) { style in Text(style.title).tag(style) }
            }
            Picker("Environment", selection: Binding(
                get: { sample.environment }, set: { env in session.update(sample) { $0.environment = env } }
            )) {
                ForEach(VoiceSample.Environment.allCases, id: \.self) { env in Text(env.title).tag(env) }
            }
            Divider()
            if sample.reference != nil {
                Button("Mark for Review") { session.update(sample) { $0.reference = nil; $0.reviewNote = nil } }
            }
            Button("Show in Finder") { session.reveal(sample) }
            Button("Move to Trash…", role: .destructive) { pendingTrash = sample }
        } label: {
            Label("Sample actions", systemImage: "ellipsis.circle")
        }
        .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
        .help("Edit speaking style or environment, reveal files, or move to Trash")
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}
