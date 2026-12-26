import SwiftUI
import AVFoundation

@main
struct WristAgentPhone: App {
    @StateObject private var connection = Connection()
    @State private var setupMessage: String?

    init() {
        let tabs = UITabBarAppearance()
        tabs.configureWithOpaqueBackground()
        tabs.backgroundColor = UIColor(Theme.night)
        tabs.shadowColor = UIColor(Theme.stroke)
        UITabBar.appearance().standardAppearance = tabs
        UITabBar.appearance().scrollEdgeAppearance = tabs
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                AskView().tabItem { Label("Ask", systemImage: "sparkles") }
                NotesView().tabItem { Label("Notes", systemImage: "note.text") }
                JobsView().tabItem { Label("Activity", systemImage: "bolt.horizontal.circle") }
                MemoryView().tabItem { Label("Memory", systemImage: "brain") }
                SettingsView(connection: connection).tabItem { Label("Settings", systemImage: "gearshape") }
            }
            .tint(Theme.violet)
            .preferredColorScheme(.dark)
            // The QR code that setup.sh prints is a wristagent://setup?url=…&token=… link.
            .onOpenURL { url in setupMessage = applySetupLink(url) }
            .alert("Wrist Agent", isPresented: Binding(get: { setupMessage != nil }, set: { if !$0 { setupMessage = nil } })) {
                Button("OK") { setupMessage = nil }
            } message: { Text(setupMessage ?? "") }
        }
    }

    private func applySetupLink(_ url: URL) -> String? {
        guard url.host == "setup", let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let base = items.first(where: { $0.name == "url" })?.value,
              let token = items.first(where: { $0.name == "token" })?.value else { return nil }
        do {
            try connection.send(GatewaySettings(baseURL: base, token: token))
            return "Connected! Settings were sent to your Watch — open Wrist Agent there to finish."
        } catch {
            // Saved on the phone even if the Watch isn't reachable yet; Settings › Send can retry.
            if (try? Vault.save(GatewaySettings(baseURL: base, token: token))) != nil {
                return "Connected on iPhone. Open Settings and tap Save and send to Watch once your Watch app is installed."
            }
            return error.localizedDescription
        }
    }
}

struct ErrorText: View {
    let text: String
    var body: some View {
        if !text.isEmpty {
            Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.red).font(.footnote)
        }
    }
}

// MARK: Ask (a chat, for testing or when talking isn't practical)

struct ChatItem: Identifiable, Equatable {
    enum Role { case user, agent, system }
    let id = UUID()
    let role: Role
    var text: String
    var action: PendingAction?
}

struct ChatBubble: View {
    let item: ChatItem
    let deciding: Bool
    let decide: (PendingAction, Bool) -> Void

    var body: some View {
        switch item.role {
        case .user:
            HStack {
                Spacer(minLength: 48)
                Text(item.text)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .foregroundStyle(Color.white)
                    .background(Theme.askGradient, in: UnevenRoundedRectangle(
                        topLeadingRadius: 20, bottomLeadingRadius: 20, bottomTrailingRadius: 6, topTrailingRadius: 20, style: .continuous))
                    .shadow(color: Theme.violet.opacity(0.35), radius: 12, y: 4)
                    .textSelection(.enabled)
            }
        case .agent:
            HStack(alignment: .top, spacing: 8) {
                Swarm(size: 28).padding(.top, 4)
                VStack(alignment: .leading, spacing: 10) {
                    Text(item.text).foregroundStyle(Theme.ink).textSelection(.enabled)
                    if let action = item.action { actionCard(action) }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Theme.card, in: UnevenRoundedRectangle(
                    topLeadingRadius: 6, bottomLeadingRadius: 20, bottomTrailingRadius: 20, topTrailingRadius: 20, style: .continuous))
                .overlay(UnevenRoundedRectangle(
                    topLeadingRadius: 6, bottomLeadingRadius: 20, bottomTrailingRadius: 20, topTrailingRadius: 20, style: .continuous)
                    .strokeBorder(Theme.stroke, lineWidth: 0.5))
                Spacer(minLength: 24)
            }
        case .system:
            Text(item.text).font(.footnote).foregroundStyle(Theme.mist)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Theme.card.opacity(0.6), in: Capsule())
                .frame(maxWidth: .infinity)
        }
    }

    private func actionCard(_ action: PendingAction) -> some View {
        let kind = Theme.kind(action.kind)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Swarm(size: 40, colors: [Theme.violet, Theme.blue], animating: true, symbol: kind.symbol)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                    Text("Waiting for you").font(.caption).foregroundStyle(Theme.blue)
                }
            }
            Text(action.summary).font(.footnote).foregroundStyle(Theme.mist)
            HStack(spacing: 8) {
                Button(role: .destructive) { decide(action, false) } label: { Text("Cancel").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).tint(Theme.coral)
                Button { decide(action, true) } label: { Label("Confirm", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(Theme.mint).foregroundStyle(Theme.night)
            }
            .controlSize(.large)
            .disabled(deciding)
            .overlay { if deciding { ProgressView() } }
        }
        .padding(12)
        .background(Theme.night.opacity(0.6), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.violet.opacity(0.5), lineWidth: 1))
    }
}

/// Records a spoken question on the iPhone. The gateway transcribes it, the same way it does for the watch.
@MainActor
final class PhoneRecorder: NSObject, ObservableObject {
    @Published var recording = false
    @Published var level: CGFloat = 0
    private var recorder: AVAudioRecorder?
    private var meter: Timer?
    private var cap: Timer?
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("phone-ask.m4a")
    var onCapReached: (() -> Void)?

    /// Starts recording; returns a message if it couldn't.
    func start() async -> String? {
        guard await AVAudioApplication.requestRecordPermission() else {
            return "Wrist Agent needs the microphone. Turn it on in Settings › Wrist Agent."
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
            try? FileManager.default.removeItem(at: file)
            let r = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ])
            r.isMeteringEnabled = true
            guard r.record() else { return "Couldn't start recording." }
            recorder = r
            recording = true
            meter = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.updateLevel() }
            }
            cap = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.onCapReached?() }
            }
            return nil
        } catch {
            return "Couldn't start recording: \(error.localizedDescription)"
        }
    }

    private func updateLevel() {
        guard let r = recorder else { return }
        r.updateMeters()
        level = CGFloat(max(0, min(1, (r.averagePower(forChannel: 0) + 50) / 50)))
    }

    /// Stops and returns the recording, or nil if it was too short to be speech.
    func stop() -> URL? {
        let duration = recorder?.currentTime ?? 0
        recorder?.stop()
        recorder = nil
        meter?.invalidate(); cap?.invalidate()
        recording = false
        level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return duration >= 0.6 ? file : nil
    }
}

struct AskView: View {
    @StateObject private var mic = PhoneRecorder()
    @State private var transcribing = false
    @State private var text = ""
    @State private var items: [ChatItem] = []
    @State private var conversationID: String?
    @State private var topicTitle = ""
    @State private var showingTopics = false
    @State private var busy = false
    @State private var deciding = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        if items.isEmpty { emptyState }
                        ForEach(items) { item in
                            ChatBubble(item: item, deciding: deciding) { action, approve in
                                Task { await decide(item.id, action, approve) }
                            }
                            .id(item.id)
                        }
                        if busy {
                            HStack(spacing: 10) {
                                Swarm(size: 36, animating: true)
                                Text("Thinking…").foregroundStyle(Theme.mist)
                                Spacer()
                            }
                            .transition(.opacity)
                            .id("busy")
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .background(AuroraBackground())
                .onChange(of: items) { _, newItems in
                    if let last = newItems.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
                .onChange(of: busy) { _, isBusy in if isBusy { withAnimation { proxy.scrollTo("busy", anchor: .bottom) } } }
            }
            .safeAreaInset(edge: .bottom) { inputBar }
            .navigationTitle(topicTitle.isEmpty ? "Wrist Agent" : topicTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.night, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showingTopics = true } label: { Image(systemName: "list.bullet") }
                        .accessibilityLabel("Chats")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { startNewChat() } label: { Image(systemName: "square.and.pencil") }
                        .disabled(items.isEmpty && conversationID == nil)
                        .accessibilityLabel("New chat")
                }
            }
            .sheet(isPresented: $showingTopics) {
                TopicsView(current: conversationID) { topic in
                    showingTopics = false
                    Task { await open(topic) }
                } onDeleted: { id in
                    if id == conversationID { startNewChat() }
                }
            }
        }
    }

    private struct Suggestion: Identifiable {
        let symbol: String, title: String, prompt: String, color: Color
        var id: String { title }
    }
    private let suggestions = [
        Suggestion(symbol: "calendar", title: "Calendar", prompt: "What's on my calendar ", color: Theme.mint),
        Suggestion(symbol: "envelope", title: "Email", prompt: "Any unread emails from ", color: Theme.blue),
        Suggestion(symbol: "checklist", title: "Remind me", prompt: "Remind me to ", color: Theme.violet),
        Suggestion(symbol: "chevron.left.forwardslash.chevron.right", title: "Code task", prompt: "In my project, ", color: Theme.coral),
    ]
    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: return "Good morning"
        case 12..<18: return "Good afternoon"
        default: return "Good evening"
        }
    }

    private var voiceTitle: String {
        if mic.recording { return "Listening… tap to send" }
        if transcribing { return "Transcribing…" }
        return greeting
    }
    private var voiceHint: String {
        mic.recording || transcribing ? " " : "Tap the swarm to talk, or type below."
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Button { Task { await toggleVoice() } } label: {
                Swarm(size: 150, level: mic.level, animating: true)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 6)
            .accessibilityLabel(mic.recording ? "Stop and send" : "Talk to your agent")
            Text(verbatim: voiceTitle)
                .font(.title2.weight(.semibold)).foregroundStyle(Theme.ink)
            Text(verbatim: voiceHint).font(.subheadline).foregroundStyle(Theme.mist)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(suggestions) { s in
                    // Starts the sentence for you to finish; nothing is sent until you tap send.
                    Button { text = s.prompt; focused = true } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: s.symbol).font(.title3).foregroundStyle(s.color)
                            Text(s.title).font(.subheadline.weight(.medium)).foregroundStyle(Theme.ink)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .auroraCard(padding: 14, radius: 16)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 18)
        }
        .padding(.top, 40)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message your agent", text: $text, axis: .vertical)
                .lineLimit(1...5)
                .focused($focused)
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 16).padding(.vertical, 11)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(focused ? Theme.violet.opacity(0.7) : Theme.stroke, lineWidth: focused ? 1 : 0.5))
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || mic.recording {
                Button { Task { await toggleVoice() } } label: {
                    Group {
                        if mic.recording { Swarm(size: 42, level: mic.level, animating: true) }
                        else if transcribing { ProgressView().tint(.white) }
                        else { Image(systemName: "mic.fill").font(.headline).foregroundStyle(Color.white) }
                    }
                    .frame(width: 42, height: 42)
                    .background(mic.recording ? AnyShapeStyle(Theme.card) : AnyShapeStyle(Theme.askGradient), in: Circle())
                    .shadow(color: Theme.violet.opacity(0.5), radius: 10)
                }
                .disabled(busy || transcribing)
                .accessibilityLabel(mic.recording ? "Stop and send" : "Talk")
            } else {
                Button { Task { await send() } } label: {
                    Image(systemName: "arrow.up").font(.headline).foregroundStyle(Color.white)
                        .frame(width: 42, height: 42)
                        .background(Theme.askGradient, in: Circle())
                        .shadow(color: Theme.violet.opacity(0.5), radius: 10)
                }
                .disabled(busy)
                .opacity(busy ? 0.4 : 1)
                .accessibilityLabel("Send")
            }
        }
        .padding(.horizontal).padding(.vertical, 10)
        .background(Theme.night.opacity(0.92))
    }

    private func send() async {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !busy else { return }
        text = ""
        withAnimation(.spring(duration: 0.35)) { items.append(ChatItem(role: .user, text: question)) }
        withAnimation { busy = true }
        defer { withAnimation { busy = false } }
        do {
            let r = try await Gateway.current().ask(question, id: UUID().uuidString,
                                                    conversationID: conversationID, newConversation: conversationID == nil)
            if let id = r.conversation_id { conversationID = id }
            if let title = r.conversation_title { topicTitle = title }
            withAnimation(.spring(duration: 0.35)) { items.append(ChatItem(role: .agent, text: r.message, action: r.action)) }
        } catch {
            items.append(ChatItem(role: .system, text: error.localizedDescription))
        }
    }

    /// Tap once to start talking, again to stop: the recording is transcribed and sent.
    private func toggleVoice() async {
        if mic.recording {
            guard let file = mic.stop() else { return }
            transcribing = true
            defer { transcribing = false }
            do {
                let words = try await Gateway.current().transcribe(file)
                text = words
                await send()
            } catch {
                items.append(ChatItem(role: .system, text: error.localizedDescription))
            }
        } else {
            focused = false
            mic.onCapReached = { Task { await toggleVoice() } }
            if let problem = await mic.start() { items.append(ChatItem(role: .system, text: problem)) }
        }
    }

    private func startNewChat() {
        withAnimation { items.removeAll() }
        conversationID = nil
        topicTitle = ""
    }

    private func open(_ topic: Topic) async {
        do {
            let detail = try await Gateway.current().topic(topic.id)
            conversationID = detail.id
            topicTitle = detail.title
            items = detail.messages.map { ChatItem(role: $0.role == "user" ? .user : .agent, text: $0.content) }
        } catch {
            items.append(ChatItem(role: .system, text: error.localizedDescription))
        }
    }

    private func decide(_ itemID: UUID, _ action: PendingAction, _ approve: Bool) async {
        deciding = true
        defer { deciding = false }
        do {
            let r = try await Gateway.current().decide(action, approve: approve)
            if let i = items.firstIndex(where: { $0.id == itemID }) { items[i].action = nil }
            items.append(ChatItem(role: .system, text: r.message))
        } catch {
            items.append(ChatItem(role: .system, text: error.localizedDescription))
        }
    }
}

// MARK: Topics

struct TopicsView: View {
    let current: String?
    let onPick: (Topic) -> Void
    let onDeleted: (String) -> Void
    @State private var topics: [Topic] = []
    @State private var error = ""
    @State private var loaded = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ErrorText(text: error)
                ForEach(topics) { topic in
                    Button { onPick(topic) } label: {
                        HStack(spacing: 12) {
                            Swarm(size: 34, colors: topic.id == current ? Theme.askColors : [Theme.violet, Theme.blue])
                            VStack(alignment: .leading, spacing: 3) {
                                Text(topic.title).font(.headline).foregroundStyle(Theme.ink).lineLimit(1)
                                if let preview = topic.preview, !preview.isEmpty {
                                    Text(preview).font(.footnote).foregroundStyle(Theme.mist).lineLimit(2)
                                }
                                Text(friendlyDate(topic.updated_at)).font(.caption2).foregroundStyle(Theme.mist)
                            }
                            Spacer()
                            if topic.id == current {
                                Image(systemName: "checkmark").foregroundStyle(Theme.mint)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowBackground(Theme.card)
                    .listRowSeparatorTint(Theme.stroke)
                }
                .onDelete { idx in
                    let doomed = idx.map { topics[$0] }
                    topics.remove(atOffsets: idx)
                    Task {
                        for t in doomed {
                            do { try await Gateway.current().deleteTopic(t.id); onDeleted(t.id) }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                }
            }
            .overlay {
                if loaded && topics.isEmpty && error.isEmpty {
                    ContentUnavailableView("No chats yet", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Each topic you start on the phone or watch shows up here."))
                }
            }
            .auroraList()
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .refreshable { await load() }
            .task { await load() }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }

    private func load() async {
        do { topics = try await Gateway.current().topics(); error = "" }
        catch { self.error = error.localizedDescription }
        loaded = true
    }
}

// MARK: Notes

struct NotesView: View {
    @State private var notes: [Note] = []
    @State private var search = ""
    @State private var error = ""
    @State private var loaded = false
    var body: some View {
        NavigationStack {
            List {
                ErrorText(text: error)
                ForEach(Array(notes.enumerated()), id: \.element.id) { index, note in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 2).fill(Theme.noteColors[index % Theme.noteColors.count]).frame(width: 3)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(note.text).foregroundStyle(Theme.ink).lineLimit(6).textSelection(.enabled)
                            Label(friendlyDate(note.created_at), systemImage: "waveform")
                                .font(.caption).foregroundStyle(Theme.mist)
                        }
                    }
                    .padding(.vertical, 6)
                    .listRowBackground(Theme.card)
                    .listRowSeparatorTint(Theme.stroke)
                    .swipeActions {
                        ShareLink(item: note.text) { Label("Share", systemImage: "square.and.arrow.up") }.tint(Theme.accent)
                        Button { UIPasteboard.general.string = note.text } label: { Label("Copy", systemImage: "doc.on.doc") }.tint(Theme.violet)
                    }
                    .contextMenu {
                        Button { UIPasteboard.general.string = note.text } label: { Label("Copy", systemImage: "doc.on.doc") }
                        ShareLink(item: note.text)
                    }
                }
            }
            .overlay {
                if loaded && notes.isEmpty && error.isEmpty {
                    ContentUnavailableView(search.isEmpty ? "No notes yet" : "No matches",
                                           systemImage: "mic.badge.plus",
                                           description: Text(search.isEmpty ? "Tap Make a note on your watch and start talking." : "Try different words."))
                }
            }
            .auroraList()
            .searchable(text: $search, prompt: "Search notes")
            .onSubmit(of: .search) { Task { await load() } }
            .onChange(of: search) { _, new in if new.isEmpty { Task { await load() } } }
            .refreshable { await load() }
            .task { await load() }
            .navigationTitle("Notes")
        }
    }
    private func load() async {
        do { notes = try await Gateway.current().notes(search: search); error = "" }
        catch { self.error = error.localizedDescription }
        loaded = true
    }
}

// MARK: Activity (emails, Mac tasks, plugin actions)

struct StatusPill: View {
    let status: String
    var body: some View {
        Text(status.replacingOccurrences(of: "_", with: " ").capitalized)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(Theme.statusColor(status))
            .background(Theme.statusColor(status).opacity(0.15), in: Capsule())
    }
}

struct JobsView: View {
    @State private var reply: JobsReply?
    @State private var error = ""
    var body: some View {
        NavigationStack {
            List {
                ErrorText(text: error)
                if let mac = reply?.mac {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: mac.online ? "desktopcomputer" : "moon.zzz.fill")
                                .font(.title3).foregroundStyle(mac.online ? Theme.mint : Theme.mist)
                                .frame(width: 40, height: 40)
                                .background((mac.online ? Theme.mint : Theme.mist).opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mac.online ? "Mac online" : "Mac asleep or offline").font(.headline).foregroundStyle(Theme.ink)
                                Text(mac.projects.isEmpty ? "No code projects set up" : "Projects: " + mac.projects.joined(separator: ", "))
                                    .font(.footnote).foregroundStyle(Theme.mist)
                            }
                            Spacer()
                            Circle().fill(mac.online ? Theme.mint : Theme.mist).frame(width: 8, height: 8)
                                .shadow(color: mac.online ? Theme.mint : .clear, radius: 4)
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(Theme.card)
                    }
                }
                Section("Recent") {
                    ForEach(reply?.jobs ?? []) { job in
                        NavigationLink { JobDetail(job: job) } label: { JobRow(job: job) }
                            .listRowBackground(Theme.card)
                            .listRowSeparatorTint(Theme.stroke)
                    }
                }
            }
            .overlay {
                if let reply, reply.jobs.isEmpty {
                    ContentUnavailableView("Nothing yet", systemImage: "bolt.horizontal.circle",
                                           description: Text("Emails, Mac tasks and plugin actions show up here."))
                }
            }
            .refreshable { await load() }
            .task { await load() }
            .auroraList()
            .navigationTitle("Activity")
        }
    }
    private func load() async {
        do { reply = try await Gateway.current().jobs(); error = "" }
        catch { self.error = error.localizedDescription }
    }
}

struct JobRow: View {
    let job: Job
    var body: some View {
        let kind = Theme.kind(job.kind)
        HStack(spacing: 12) {
            Image(systemName: kind.symbol)
                .foregroundStyle(Theme.statusColor(job.status))
                .frame(width: 36, height: 36)
                .background(Theme.statusColor(job.status).opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(job.summary).foregroundStyle(Theme.ink).lineLimit(2)
                HStack(spacing: 6) {
                    StatusPill(status: job.status)
                    Text(friendlyDate(job.updated_at)).font(.caption).foregroundStyle(Theme.mist)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct JobDetail: View {
    let job: Job
    var body: some View {
        List {
            Section {
                Label(Theme.kind(job.kind).title, systemImage: Theme.kind(job.kind).symbol)
                HStack { Text("Status"); Spacer(); StatusPill(status: job.status) }
                HStack { Text("Updated"); Spacer(); Text(friendlyDate(job.updated_at)).foregroundStyle(.secondary) }
            }
            Section("Request") { Text(job.summary).textSelection(.enabled) }
            if let result = job.result, !result.isEmpty {
                Section("Result") {
                    Text(result).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
        .auroraList()
        .navigationTitle(Theme.kind(job.kind).title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Memory

struct MemoryView: View {
    @State private var facts: [Fact] = []
    @State private var importing = false
    @State private var importText = ""
    @State private var status = ""
    @State private var error = ""
    @State private var confirmReset = false
    var body: some View {
        NavigationStack {
            List {
                ErrorText(text: error)
                if !status.isEmpty { Label(status, systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(Color.green) }
                Section {
                    HStack(spacing: 14) {
                        Swarm(size: 56, colors: [Theme.violet, Theme.mint, Theme.blue])
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(facts.count) fact\(facts.count == 1 ? "" : "s")").font(.title3.weight(.semibold)).foregroundStyle(Theme.ink)
                            Text("What your agent knows about you").font(.footnote).foregroundStyle(Theme.mist)
                        }
                    }
                    .padding(.vertical, 6)
                    .listRowBackground(Color.clear)
                }
                Section {
                    if facts.isEmpty {
                        Text("Nothing yet. Tell your agent \"remember that…\" or import from ChatGPT.").foregroundStyle(Theme.mist)
                            .listRowBackground(Theme.card)
                    }
                    ForEach(facts) { fact in
                        Label { Text(fact.fact).foregroundStyle(Theme.ink) } icon: {
                            Image(systemName: "sparkle").foregroundStyle(Theme.violet)
                        }
                        .listRowBackground(Theme.card)
                        .listRowSeparatorTint(Theme.stroke)
                    }
                        .onDelete { idx in
                            let doomed = idx.map { facts[$0] }
                            facts.remove(atOffsets: idx)
                            Task { for f in doomed { try? await Gateway.current().deleteFact(f.id) } }
                        }
                } header: {
                    Text("Facts")
                } footer: {
                    if !facts.isEmpty { Text("Swipe left to forget something.") }
                }
                Section {
                    Button { importing = true } label: { Label("Import from ChatGPT…", systemImage: "square.and.arrow.down") }
                        .tint(Theme.violet).listRowBackground(Theme.card)
                    Button(role: .destructive) { confirmReset = true } label: { Label("Clear conversation history", systemImage: "trash") }
                        .listRowBackground(Theme.card)
                } footer: {
                    Text("Clearing history keeps these facts; it just starts a fresh conversation.")
                }
            }
            .refreshable { await load() }
            .task { await load() }
            .auroraList()
            .navigationTitle("Memory")
            .confirmationDialog("Start a fresh conversation?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Clear history", role: .destructive) {
                    Task {
                        do { status = try await Gateway.current().resetConversation() }
                        catch { self.error = error.localizedDescription }
                    }
                }
            }
            .sheet(isPresented: $importing) {
                NavigationStack {
                    Form {
                        Section {
                            TextEditor(text: $importText).frame(minHeight: 260)
                        } footer: {
                            Text("In ChatGPT: Settings › Personalization › Memory › Manage — copy the list and paste it here, one fact per line. Or ask ChatGPT: \"List everything you remember about me, one fact per line.\"")
                        }
                    }
                    .navigationTitle("Import memory")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { importing = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Import") {
                                Task {
                                    do { status = try await Gateway.current().importFacts(importText); importText = ""; importing = false; await load() }
                                    catch { self.error = error.localizedDescription; importing = false }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    private func load() async {
        do { facts = try await Gateway.current().facts(); error = "" }
        catch { self.error = error.localizedDescription }
    }
}

// MARK: Settings

struct SettingsView: View {
    @ObservedObject var connection: Connection
    @State private var endpoint = ""
    @State private var token = ""
    @State private var error = ""
    @State private var health: HealthReply?
    @State private var healthError = ""
    @State private var vocab = ""
    @State private var vocabStatus = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 6) {
                        Swarm(size: 110, colors: health?.status == "configured" ? Theme.askColors : [Theme.amber, Theme.coral],
                              animating: true)
                        Text(statusTitle).font(.title3.weight(.semibold)).foregroundStyle(Theme.ink)
                        Text(statusSubtitle).font(.footnote).foregroundStyle(Theme.mist)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                }
                Section {
                    if let h = health {
                        if let problem = h.model?.problem { ErrorText(text: problem) }
                        row("Model", value: modelText(h), symbol: "cpu", ok: h.model?.problem == nil)
                        row("Speech-to-text", value: h.transcription == true ? "Ready" : "Needs a key", symbol: "waveform", ok: h.transcription == true)
                        row("Gmail", value: h.gmail == true ? "Connected" : "Not connected", symbol: "envelope", ok: h.gmail == true)
                        if h.gmail == true {
                            let g = h.google
                            row("Calendar", value: g?.calendar == true ? "Google" : "Via Mac", symbol: "calendar", ok: g?.calendar == true)
                            row("Tasks", value: g?.tasks == true ? "Google" : "Via Mac", symbol: "checklist", ok: g?.tasks == true)
                            row("Drive", value: g?.drive == true ? "Connected" : "Not connected", symbol: "doc.text", ok: g?.drive == true)
                        }
                        NavigationLink { PluginsView() } label: {
                            row("Plugins", value: pluginText(h), symbol: "puzzlepiece.extension", ok: h.mcp_problem == nil)
                        }
                        if let p = h.mcp_problem { ErrorText(text: p) }
                    }
                    ErrorText(text: healthError)
                    NavigationLink { AgentSettingsView() } label: {
                        Label("Agent settings", systemImage: "slider.horizontal.3")
                    }
                } header: { Text("Agent") } footer: {
                    Text("Change the model, your own instructions, plugins and cloud coding in Agent settings. No redeploy needed.")
                }

                Section {
                    TextField("Acme, Atlas, Sam", text: $vocab, axis: .vertical)
                        .lineLimit(2...6)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                    Button {
                        Task {
                            do {
                                let words = try await Gateway.current().saveVocabulary(vocab)
                                vocab = words.joined(separator: ", ")
                                vocabStatus = "Saved \(words.count) word\(words.count == 1 ? "" : "s")."
                            } catch { vocabStatus = error.localizedDescription }
                        }
                    } label: { Label("Save words", systemImage: "text.badge.checkmark") }
                    if !vocabStatus.isEmpty { Text(vocabStatus).font(.footnote).foregroundStyle(Theme.mist) }
                } header: { Text("Speech recognition") } footer: {
                    Text("Names and terms the transcriber should expect, separated by commas. Your own name is included automatically.")
                }

                Section("Connection") {
                    TextField("https://wrist-agent.<you>.workers.dev", text: $endpoint)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField("Gateway token", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button {
                        do {
                            try connection.send(GatewaySettings(
                                baseURL: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                                token: token.trimmingCharacters(in: .whitespacesAndNewlines)))
                            error = ""
                            Task { await loadHealth() }
                        } catch { self.error = error.localizedDescription }
                    } label: { Label("Save and send to Watch", systemImage: "applewatch") }
                    if !connection.status.isEmpty { Text(connection.status).font(.footnote) }
                    ErrorText(text: error)
                    Text("Easiest: scan the QR code that setup.sh shows on your Mac with the iPhone Camera.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("How it works") {
                    Label("On your watch, tap the orb, speak, then tap it again to send.", systemImage: "applewatch")
                    Label("Emails, code tasks and plugin actions that change things wait for your Confirm tap.", systemImage: "checkmark.shield")
                    Label("Your Mac handles Claude Code, music, Calendar and Reminders whenever it's awake.", systemImage: "desktopcomputer")
                }
                .font(.subheadline)
            }
            .auroraList()
            .navigationTitle("Settings")
            .refreshable { await loadHealth() }
            .task {
                await loadHealth()
                if let words = try? await Gateway.current().vocabulary() { vocab = words.joined(separator: ", ") }
            }
            .onAppear {
                if let saved = Vault.load() { endpoint = saved.baseURL; token = saved.token }
            }
        }
    }

    private var statusTitle: String {
        guard let h = health else { return healthError.isEmpty ? "Checking…" : "Not connected" }
        return h.status == "configured" ? "Ready" : "Setup needed"
    }
    private var statusSubtitle: String {
        guard let h = health else { return "Your agent's server" }
        return h.status == "configured" ? "Your agent is online." : "Something on the server needs setting up."
    }
    private func modelText(_ h: HealthReply) -> String {
        let provider: String
        switch h.model?.provider ?? "" {
        case "openai": provider = "OpenAI"
        case "anthropic": provider = "Claude"
        case "openai-compatible": provider = "Custom"
        default: provider = h.model?.provider ?? "?"
        }
        let name = h.model?.name ?? ""
        return name.isEmpty ? provider : "\(provider) · \(name)"
    }
    private func pluginText(_ h: HealthReply) -> String {
        let n = h.mcp_servers ?? 0
        return n == 0 ? "None" : "\(n) server\(n == 1 ? "" : "s")"
    }
    private func row(_ title: String, value: String, symbol: String, ok: Bool) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            Text(value).foregroundStyle(.secondary).lineLimit(1)
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? Theme.mint : Theme.amber)
        }
    }
    private func loadHealth() async {
        do { health = try await Gateway.current().health(); healthError = "" }
        catch { health = nil; healthError = error.localizedDescription }
    }
}

// MARK: Agent settings (model, instructions, plugins, cloud coding)

struct AgentSettingsView: View {
    private struct PluginRow: Identifiable { let id = UUID(); var name = ""; var url = ""; var token = ""; var confirm = "writes" }
    private struct RepoRow: Identifiable { let id = UUID(); var project = ""; var repo = "" }

    @State private var loaded: AppSettings?
    @State private var provider = ""          // "" = the server's default
    @State private var model = ""
    @State private var instructions = ""
    @State private var plugins: [PluginRow] = []
    @State private var repos: [RepoRow] = []
    @State private var error = ""
    @State private var status = ""
    @State private var saving = false

    var body: some View {
        Form {
            if loaded == nil && error.isEmpty {
                HStack { Spacer(); Swarm(size: 60, animating: true); Spacer() }.listRowBackground(Color.clear)
            }
            ErrorText(text: error)
            if let s = loaded {
                modelSection(s)
                instructionsSection
                pluginsSection(s)
                reposSection(s)
            }
        }
        .auroraList()
        .navigationTitle("Agent settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button { Task { await save() } } label: { saving ? AnyView(ProgressView()) : AnyView(Text("Save").bold()) }
                    .disabled(loaded == nil || saving)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !status.isEmpty {
                Label(status, systemImage: "checkmark.circle.fill")
                    .font(.footnote).foregroundStyle(Theme.mint)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Theme.card, in: Capsule())
                    .padding(.bottom, 8)
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    // Each section is its own small view so Xcode can type-check this screen quickly.

    private func modelSection(_ s: AppSettings) -> some View {
        let ready: [AppSettings.Provider] = s.providers.filter { $0.ready }
        let now: String = Theme.providerLabel(s.effective.provider ?? "?") + " · " + s.effective.model
        let footer: String = "Now using " + now + ". Leave the model blank for the provider's default. Only providers whose key is set on the gateway are listed."
        return Section {
            Picker("Provider", selection: $provider) {
                Text(verbatim: "Server default").tag("")
                ForEach(ready) { (p: AppSettings.Provider) in
                    Text(verbatim: Theme.providerLabel(p.id)).tag(p.id)
                }
            }
            TextField("Model", text: $model, prompt: Text(verbatim: defaultModel(s)))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text(verbatim: "Model")
        } footer: {
            Text(verbatim: footer)
        }
    }

    private var instructionsSection: some View {
        Section {
            TextEditor(text: $instructions)
                .frame(minHeight: 120)
                .scrollContentBackground(.hidden)
        } header: {
            Text(verbatim: "Your instructions")
        } footer: {
            Text(verbatim: "Standing instructions the agent follows in every chat, e.g. \u{201C}Use British English\u{201D} or \u{201C}Keep replies under 40 words\u{201D}.")
        }
    }

    private func pluginsSection(_ s: AppSettings) -> some View {
        let base: String = "Remote MCP servers the agent can use. Swipe left to remove one."
        let footer: String = s.server_plugins.isEmpty ? base : base + " Also set on the server: " + s.server_plugins.joined(separator: ", ") + "."
        return Section {
            ForEach($plugins) { $p in
                PluginEditor(name: $p.name, url: $p.url, token: $p.token, confirm: $p.confirm)
            }
            .onDelete { plugins.remove(atOffsets: $0) }
            Button { plugins.append(PluginRow()) } label: { Label("Add plugin", systemImage: "plus") }
        } header: {
            Text(verbatim: "Plugins")
        } footer: {
            Text(verbatim: footer)
        }
    }

    private func reposSection(_ s: AppSettings) -> some View {
        let footer: String = s.github
            ? "Coding tasks for these projects run as Claude Code on GitHub, on your Claude plan, and come back as a pull request. Other projects run on your Mac."
            : "Add a GITHUB_TOKEN secret on the gateway first (README › Coding from your watch)."
        return Section {
            ForEach($repos) { $r in
                RepoEditor(project: $r.project, repo: $r.repo)
            }
            .onDelete { repos.remove(atOffsets: $0) }
            Button { repos.append(RepoRow()) } label: { Label("Link a repo", systemImage: "plus") }
        } header: {
            Text(verbatim: "Cloud coding")
        } footer: {
            Text(verbatim: footer)
        }
    }

    private func defaultModel(_ s: AppSettings) -> String {
        let id = provider.isEmpty ? (s.effective.provider ?? "") : provider
        let d = s.providers.first { $0.id == id }?.default_model ?? ""
        return d.isEmpty ? "Model name" : d
    }

    private func apply(_ s: AppSettings) {
        loaded = s
        provider = s.provider ?? ""
        model = s.model ?? ""
        instructions = s.instructions
        plugins = s.plugins.map { PluginRow(name: $0.name, url: $0.url, token: $0.token, confirm: $0.confirm) }
        repos = s.code_repos.sorted { $0.key < $1.key }.map { RepoRow(project: $0.key, repo: $0.value) }
    }

    private func load() async {
        do { apply(try await Gateway.current().settings()); error = "" }
        catch { self.error = error.localizedDescription }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        var repoMap: [String: String] = [:]
        for r in repos where !r.project.trimmingCharacters(in: .whitespaces).isEmpty { repoMap[r.project] = r.repo }
        let changes: [String: Any] = [
            "provider": provider, "model": model, "instructions": instructions,
            "plugins": plugins.filter { !$0.name.isEmpty || !$0.url.isEmpty }
                .map { ["name": $0.name, "url": $0.url, "token": $0.token, "confirm": $0.confirm] },
            "code_repos": repoMap,
        ]
        do {
            apply(try await Gateway.current().saveSettings(changes))
            error = ""
            status = "Saved. Applies from your next request."
            try? await Task.sleep(for: .seconds(3))
            status = ""
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct PluginEditor: View {
    @Binding var name: String
    @Binding var url: String
    @Binding var token: String
    @Binding var confirm: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Name, e.g. notion", text: $name)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.headline)
            TextField("https://…/mcp", text: $url)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField("Token (if it needs one)", text: $token)
            Picker("Ask before", selection: $confirm) {
                Text(verbatim: "Changes").tag("writes")
                Text(verbatim: "Everything").tag("all")
                Text(verbatim: "Nothing").tag("none")
            }
        }
        .padding(.vertical, 4)
    }
}

private struct RepoEditor: View {
    @Binding var project: String
    @Binding var repo: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Project, e.g. blog", text: $project)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.headline)
            TextField("you/repo", text: $repo)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.vertical, 4)
    }
}

struct PluginsView: View {
    @State private var reply: PluginsReply?
    @State private var error = ""
    var body: some View {
        List {
            ErrorText(text: error)
            if let reply {
                ForEach(reply.errors, id: \.self) { ErrorText(text: $0) }
                ForEach(reply.servers, id: \.self) { server in
                    Section(server) {
                        let tools = reply.tools.filter { $0.name.hasPrefix(server + "__") }
                        if tools.isEmpty { Text("No tools available right now.").foregroundStyle(.secondary) }
                        ForEach(tools) { tool in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(String(tool.name.dropFirst(server.count + 2))).font(.body.monospaced())
                                    Spacer()
                                    if tool.confirm {
                                        Label("Asks first", systemImage: "hand.raised.fill").labelStyle(.iconOnly)
                                            .foregroundStyle(Theme.amber)
                                    }
                                }
                                Text(tool.description.replacingOccurrences(of: "[\(server)] ", with: ""))
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                    }
                }
            }
        }
        .overlay {
            if let reply, reply.servers.isEmpty, reply.errors.isEmpty {
                ContentUnavailableView("No plugins yet", systemImage: "puzzlepiece.extension",
                                       description: Text("Add MCP servers with the MCP_SERVERS secret. See Plugins in the README."))
            }
        }
        .refreshable { await load() }
        .task { await load() }
        .auroraList()
        .navigationTitle("Plugins")
    }
    private func load() async {
        do { reply = try await Gateway.current().plugins(); error = "" }
        catch { self.error = error.localizedDescription }
    }
}
