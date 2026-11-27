import SwiftUI
import AVFoundation
import WatchKit

enum Mode: String, Codable { case ask, note }

enum Phase: Equatable {
    case idle
    case recording(Mode, Date)
    case working(String, transcript: String?)
    case reply(transcript: String, message: String, action: PendingAction?)
    case failed(String)
}

@MainActor
final class Agent: NSObject, ObservableObject, AVAudioRecorderDelegate, AVSpeechSynthesizerDelegate {
    @Published var phase: Phase = .idle
    @Published var hasDraft = false
    @Published var deciding = false
    @Published var level: CGFloat = 0      // live microphone level, 0...1
    @Published var speaking = false

    private var meterTimer: Timer?

    private var recorder: AVAudioRecorder?
    private var capTimer: Timer?
    private let speaker = AVSpeechSynthesizer()
    private let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private var audioURL: URL { directory.appendingPathComponent("pending.m4a") }
    private var draftURL: URL { directory.appendingPathComponent("pending.json") }

    /// What is being sent; kept on disk until the gateway accepts it, so nothing is lost.
    private struct Draft: Codable { var mode: Mode; var id: String; var transcript: String? }
    private var draft: Draft?

    override init() {
        super.init()
        speaker.delegate = self
        if FileManager.default.fileExists(atPath: audioURL.path),
           let data = try? Data(contentsOf: draftURL),
           let saved = try? JSONDecoder().decode(Draft.self, from: data) {
            draft = saved
            hasDraft = true
        }
    }

    var speakReplies: Bool { UserDefaults.standard.object(forKey: "speak") as? Bool ?? true }

    // MARK: recording

    private var starting = false

    func start(_ mode: Mode) async {
        guard case .idle = phase, !hasDraft, !starting else { return }
        starting = true
        defer { starting = false }
        guard Vault.load() != nil else { phase = .failed(GatewayError.missingSettings.localizedDescription); return }
        speaker.stopSpeaking(at: .immediate)
        let allowed = await withCheckedContinuation { c in
            AVAudioApplication.requestRecordPermission { c.resume(returning: $0) }
        }
        guard allowed else { phase = .failed("Allow microphone access for Wrist Agent in the Watch app on your iPhone."); return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let newDraft = Draft(mode: mode, id: UUID().uuidString, transcript: nil)
            try saveDraft(newDraft)
            recorder = try AVAudioRecorder(url: audioURL, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32000,
            ])
            recorder?.delegate = self
            recorder?.isMeteringEnabled = true
            guard recorder?.record() == true else { throw GatewayError.server("Could not start recording.") }
            phase = .recording(mode, Date())
            WKInterfaceDevice.current().play(.start)
            meterTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.updateLevel() }
            }
            // Safety cap: 15 minutes, then send what we have.
            capTimer = Timer.scheduledTimer(withTimeInterval: 900, repeats: false) { [weak self] _ in
                Task { @MainActor in await self?.stopAndSend() }
            }
        } catch {
            clearDraft()
            try? AVAudioSession.sharedInstance().setActive(false)
            phase = .failed(error.localizedDescription)
        }
    }

    private func updateLevel() {
        guard let recorder, recorder.isRecording else { return }
        recorder.updateMeters()
        let db = recorder.averagePower(forChannel: 0)          // about -60 (quiet) to 0 (loud)
        let normalised = CGFloat(max(0, min(1, (db + 50) / 45)))
        level = level * 0.5 + normalised * 0.5
    }

    private func stopRecorder() {
        meterTimer?.invalidate(); meterTimer = nil
        level = 0
        capTimer?.invalidate(); capTimer = nil
        recorder?.stop(); recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    func stopAndSend() async {
        guard case .recording = phase else { return }
        stopRecorder()
        WKInterfaceDevice.current().play(.stop)
        await send()
    }

    // MARK: sending

    func send() async {
        guard var current = draft else { phase = .idle; return }
        do {
            let gateway = try Gateway.current()
            if current.transcript == nil {
                phase = .working("Listening back…", transcript: nil)
                let text = try await gateway.transcribe(audioURL)
                current.transcript = text
                try saveDraft(current) // a retry won't transcribe again
            }
            let text = current.transcript ?? ""
            switch current.mode {
            case .note:
                phase = .working("Saving note…", transcript: text)
                let r = try await gateway.saveNote(text, id: current.id)
                clearDraft()
                phase = .reply(transcript: text, message: r.message, action: nil)
                WKInterfaceDevice.current().play(.success)
            case .ask:
                phase = .working("Thinking…", transcript: text)
                let r = try await gateway.ask(text, id: current.id)
                clearDraft()
                phase = .reply(transcript: text, message: r.message, action: r.action)
                WKInterfaceDevice.current().play(r.action == nil ? .success : .notification)
                speak(r.message)
            }
        } catch {
            phase = .failed(error.localizedDescription + "\nYour recording is kept — tap Retry.")
            WKInterfaceDevice.current().play(.failure)
        }
    }

    func decide(_ action: PendingAction, approve: Bool) async {
        guard case .reply(let transcript, _, _) = phase else { return }
        deciding = true
        defer { deciding = false }
        do {
            let r = try await Gateway.current().decide(action, approve: approve)
            phase = .reply(transcript: transcript, message: r.message, action: nil)
            WKInterfaceDevice.current().play(approve ? .success : .click)
        } catch {
            phase = .reply(transcript: transcript, message: error.localizedDescription, action: action)
            WKInterfaceDevice.current().play(.failure)
        }
    }

    /// Stop recording without sending anything.
    func cancelRecording() {
        guard case .recording = phase else { return }
        stopRecorder()
        clearDraft()
        phase = .idle
        WKInterfaceDevice.current().play(.click)
    }

    func stopSpeaking() { speaker.stopSpeaking(at: .immediate) }

    func discard() {
        stopRecorder()
        clearDraft()
        phase = .idle
    }

    func done() {
        speaker.stopSpeaking(at: .immediate)
        phase = .idle
    }

    private func speak(_ text: String) {
        guard speakReplies, !text.isEmpty else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        speaker.speak(AVSpeechUtterance(string: text))
    }

    private func saveDraft(_ d: Draft) throws {
        try JSONEncoder().encode(d).write(to: draftURL, options: .atomic)
        draft = d
        hasDraft = true
    }
    private func clearDraft() {
        try? FileManager.default.removeItem(at: audioURL)
        try? FileManager.default.removeItem(at: draftURL)
        draft = nil
        hasDraft = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = true }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = false }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = false }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            guard case .recording = self.phase else { return }
            self.stopRecorder()
            self.phase = .failed(flag ? "Recording stopped. Tap Retry to send it." : "Recording was interrupted. Tap Retry to send what was captured.")
        }
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            self.stopRecorder()
            self.phase = .failed("Recording error. Tap Retry to send what was captured.")
        }
    }
}

// MARK: - UI

struct HomeView: View {
    @ObservedObject var agent: Agent
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            Group {
                if agent.hasDraft { DraftView(agent: agent) } else { launcher }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape.fill") }
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSettings) { WatchSettingsView() }
            .containerBackground(LinearGradient(colors: [Theme.violet.opacity(0.35), Color.black],
                                                startPoint: .top, endPoint: .bottom), for: .navigation)
        }
    }

    private var launcher: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Button { Task { await agent.start(.ask) } } label: {
                Orb(size: 88)   // still on the home screen to save battery
                    .overlay(Image(systemName: "waveform").font(.system(size: 30, weight: .semibold)).foregroundStyle(Color.white))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Ask agent")
            Text("Tap to ask").font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button { Task { await agent.start(.note) } } label: {
                Label("Make a note", systemImage: "mic.fill").font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(Theme.amber)
        }
    }
}

struct DraftView: View {
    @ObservedObject var agent: Agent
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "tray.and.arrow.up.fill").font(.title2).foregroundStyle(Theme.amber)
            Text("A recording is waiting to send.").font(.footnote).multilineTextAlignment(.center)
            Button { Task { await agent.send() } } label: { Label("Send now", systemImage: "arrow.up.circle.fill").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).tint(Theme.blue)
            Button("Discard", role: .destructive) { agent.discard() }
        }
    }
}

struct WatchSettingsView: View {
    @AppStorage("speak") private var speak = true
    @AppStorage("autoListen") private var autoListen = false
    var body: some View {
        List {
            Toggle(isOn: $speak) { Label("Speak replies", systemImage: "speaker.wave.2.fill") }
            Toggle(isOn: $autoListen) { Label("Listen on open", systemImage: "ear") }
            Text("Change your server, model and plugins from the iPhone app.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .navigationTitle("Settings")
    }
}

struct RecordingView: View {
    @ObservedObject var agent: Agent
    let mode: Mode
    let started: Date
    private var colors: [Color] { mode == .ask ? Theme.askColors : Theme.noteColors }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(mode == .ask ? "Listening" : "Note").font(.headline)
                Spacer()
                Text(started, style: .timer).font(.system(.footnote, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { Task { await agent.stopAndSend() } } label: {
                Orb(size: 92, colors: colors, level: agent.level, animating: true)
                    .overlay(Image(systemName: "stop.fill").font(.system(size: 26, weight: .bold)).foregroundStyle(Color.white))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop and send")
            Spacer(minLength: 0)
            HStack {
                Button(role: .cancel) { agent.cancelRecording() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Cancel recording")
                Text("Tap the orb to send").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct WorkingView: View {
    let stage: String
    let transcript: String?
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Orb(size: 64, animating: true)
                Text(stage).font(.headline)
                if let transcript, !transcript.isEmpty {
                    Text("\u{201C}\(transcript)\u{201D}")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(5)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

struct ActionCard: View {
    @ObservedObject var agent: Agent
    let action: PendingAction
    var body: some View {
        let kind = Theme.kind(action.kind)
        VStack(alignment: .leading, spacing: 8) {
            Label(kind.title, systemImage: kind.symbol).font(.headline).foregroundStyle(Theme.blue)
            Text(action.summary).font(.footnote).lineLimit(8)
            Button { Task { await agent.decide(action, approve: true) } } label: {
                Label("Confirm", systemImage: "checkmark").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.green)
            Button("Cancel", role: .cancel) { Task { await agent.decide(action, approve: false) } }
                .buttonStyle(.bordered)
            if agent.deciding { ProgressView().frame(maxWidth: .infinity) }
        }
        .disabled(agent.deciding)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.08)))
    }
}

struct ReplyView: View {
    @ObservedObject var agent: Agent
    let transcript: String
    let message: String
    let action: PendingAction?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(transcript)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                HStack(alignment: .top, spacing: 6) {
                    Orb(size: 14, animating: agent.speaking).padding(.top, 3)
                    Text(message).font(.body)
                }
                if let action { ActionCard(agent: agent, action: action) }
                HStack {
                    if agent.speaking {
                        Button { agent.stopSpeaking() } label: { Image(systemName: "speaker.slash.fill") }
                            .accessibilityLabel("Stop speaking")
                    }
                    Button("Done") { agent.done() }
                    if action == nil {
                        Button { agent.done(); Task { await agent.start(.ask) } } label: { Image(systemName: "mic.fill") }
                            .tint(Theme.blue)
                            .accessibilityLabel("Ask a follow-up")
                    }
                }
            }
        }
    }
}

struct FailedView: View {
    @ObservedObject var agent: Agent
    let error: String
    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(Theme.amber)
                Text(error).font(.footnote).multilineTextAlignment(.center)
                if agent.hasDraft {
                    Button { Task { await agent.send() } } label: { Label("Retry", systemImage: "arrow.clockwise").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).tint(Theme.blue)
                }
                Button("Back") { agent.phase = .idle }
            }
        }
    }
}

struct RootView: View {
    @StateObject private var agent = Agent()
    @StateObject private var connection = Connection()
    @AppStorage("autoListen") private var autoListen = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var openedFromFace = false

    var body: some View {
        Group {
            switch agent.phase {
            case .idle: HomeView(agent: agent)
            case .recording(let mode, let started): RecordingView(agent: agent, mode: mode, started: started)
            case .working(let stage, let transcript): WorkingView(stage: stage, transcript: transcript)
            case .reply(let t, let m, let a): ReplyView(agent: agent, transcript: t, message: m, action: a)
            case .failed(let error): FailedView(agent: agent, error: error)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: agent.phase)
        .tint(Theme.blue)
        .onAppear { listenIfWanted() }
        .onOpenURL { url in
            // Watch-face complication: wristagent://ask
            openedFromFace = true
            switch url.host {
            case "ask": Task { await startFromComplication(.ask) }
            case "note": Task { await startFromComplication(.note) }
            default: Task { await startFromComplication(nil) }  // just show Ask / Note
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active { listenIfWanted() }
        }
    }

    private func startFromComplication(_ mode: Mode?) async {
        switch agent.phase {
        case .recording, .working: return          // already busy
        case .reply, .failed: agent.done()
        case .idle: break
        }
        if let mode, !agent.hasDraft { await agent.start(mode) }
    }

    private func listenIfWanted() {
        // Give a complication's own URL a moment to arrive first.
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            defer { openedFromFace = false }
            if autoListen, !openedFromFace, agent.phase == .idle, !agent.hasDraft {
                await agent.start(.ask)
            }
        }
    }
}

@main
struct WristAgentWatch: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}
