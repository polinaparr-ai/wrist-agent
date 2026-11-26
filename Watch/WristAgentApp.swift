import SwiftUI
import AVFoundation
import WatchKit

enum Mode: String, Codable { case ask, note }

enum Phase: Equatable {
    case idle
    case recording(Mode, Date)
    case working(String)
    case reply(transcript: String, message: String, action: PendingAction?)
    case failed(String)
}

@MainActor
final class Agent: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published var phase: Phase = .idle
    @Published var hasDraft = false
    @Published var deciding = false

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
            guard recorder?.record() == true else { throw GatewayError.server("Could not start recording.") }
            phase = .recording(mode, Date())
            WKInterfaceDevice.current().play(.start)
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

    private func stopRecorder() {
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
                phase = .working("Transcribing…")
                let text = try await gateway.transcribe(audioURL)
                current.transcript = text
                try saveDraft(current) // a retry won't transcribe again
            }
            let text = current.transcript ?? ""
            switch current.mode {
            case .note:
                phase = .working("Saving note…")
                let r = try await gateway.saveNote(text, id: current.id)
                clearDraft()
                phase = .reply(transcript: text, message: r.message, action: nil)
                WKInterfaceDevice.current().play(.success)
            case .ask:
                phase = .working("Thinking…")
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

struct BigButton: View {
    let title: String
    let symbol: String
    let color: Color
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 26, weight: .semibold))
                Text(title).font(.headline)
            }
            .frame(maxWidth: .infinity, minHeight: 70)
        }
        .tint(color)
        .buttonStyle(.borderedProminent)
    }
}

struct HomeView: View {
    @ObservedObject var agent: Agent
    @AppStorage("speak") private var speak = true
    @AppStorage("autoListen") private var autoListen = false
    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                if agent.hasDraft {
                    Text("An unsent recording is saved.").font(.footnote)
                    Button("Retry") { Task { await agent.send() } }.tint(.blue)
                    Button("Discard", role: .destructive) { agent.discard() }
                } else {
                    BigButton(title: "Ask agent", symbol: "sparkles", color: .green) { Task { await agent.start(.ask) } }
                    BigButton(title: "Make a note", symbol: "mic.fill", color: .orange) { Task { await agent.start(.note) } }
                }
                Toggle("Speak replies", isOn: $speak).font(.footnote)
                Toggle("Listen on open", isOn: $autoListen).font(.footnote)
            }
        }
    }
}

struct RecordingView: View {
    @ObservedObject var agent: Agent
    let mode: Mode
    let started: Date
    var body: some View {
        VStack(spacing: 8) {
            Text(mode == .ask ? "Listening…" : "Recording note…").font(.headline)
            Text(started, style: .timer).font(.system(.title3, design: .monospaced)).foregroundStyle(.secondary)
            Button { Task { await agent.stopAndSend() } } label: {
                Image(systemName: "stop.fill").font(.system(size: 34)).frame(maxWidth: .infinity, minHeight: 70)
            }
            .tint(.red).buttonStyle(.borderedProminent)
            Text("Tap to stop and send").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

struct ReplyView: View {
    @ObservedObject var agent: Agent
    let transcript: String
    let message: String
    let action: PendingAction?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(message).font(.body)
                if let action {
                    Divider()
                    Text(action.summary).font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        Button("Cancel") { Task { await agent.decide(action, approve: false) } }
                        Button("Confirm") { Task { await agent.decide(action, approve: true) } }.tint(.green)
                    }
                    .disabled(agent.deciding)
                    if agent.deciding { ProgressView() }
                }
                Divider()
                Text("You said: " + transcript).font(.caption2).foregroundStyle(.secondary)
                HStack {
                    Button("Done") { agent.done() }
                    if action == nil {
                        Button { agent.done(); Task { await agent.start(.ask) } } label: { Image(systemName: "mic.fill") }
                            .tint(.green)
                    }
                }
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
            case .working(let text): VStack(spacing: 10) { ProgressView(); Text(text).font(.footnote) }
            case .reply(let t, let m, let a): ReplyView(agent: agent, transcript: t, message: m, action: a)
            case .failed(let error):
                ScrollView {
                    VStack(spacing: 8) {
                        Text(error).font(.footnote)
                        if agent.hasDraft { Button("Retry") { Task { await agent.send() } }.tint(.blue) }
                        Button("Back") { agent.phase = .idle }
                    }
                }
            }
        }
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
