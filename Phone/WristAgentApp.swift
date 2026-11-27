import SwiftUI

@main
struct WristAgentPhone: App {
    @StateObject private var connection = Connection()
    @State private var setupMessage: String?
    var body: some Scene {
        WindowGroup {
            TabView {
                AskView().tabItem { Label("Ask", systemImage: "sparkles") }
                NotesView().tabItem { Label("Notes", systemImage: "note.text") }
                JobsView().tabItem { Label("Activity", systemImage: "bolt.horizontal.circle") }
                MemoryView().tabItem { Label("Memory", systemImage: "brain") }
                SettingsView(connection: connection).tabItem { Label("Settings", systemImage: "gearshape") }
            }
            .tint(Theme.accent)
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
                    .background(Theme.askGradient, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .textSelection(.enabled)
            }
        case .agent:
            HStack(alignment: .top, spacing: 8) {
                Orb(size: 22).padding(.top, 6)
                VStack(alignment: .leading, spacing: 10) {
                    Text(item.text).textSelection(.enabled)
                    if let action = item.action { actionCard(action) }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                Spacer(minLength: 24)
            }
        case .system:
            Text(item.text).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }
    }

    private func actionCard(_ action: PendingAction) -> some View {
        let kind = Theme.kind(action.kind)
        return VStack(alignment: .leading, spacing: 8) {
            Label(kind.title, systemImage: kind.symbol).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
            Text(action.summary).font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button("Cancel", role: .destructive) { decide(action, false) }.buttonStyle(.bordered)
                Button { decide(action, true) } label: { Label("Confirm", systemImage: "checkmark") }
                    .buttonStyle(.borderedProminent).tint(.green)
                if deciding { ProgressView() }
            }
            .disabled(deciding)
        }
        .padding(10)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct AskView: View {
    @State private var text = ""
    @State private var items: [ChatItem] = []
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
                            HStack(spacing: 8) {
                                Orb(size: 22, animating: true)
                                Text("Thinking…").foregroundStyle(.secondary)
                                Spacer()
                            }
                            .id("busy")
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: items) { _, newItems in
                    if let last = newItems.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
                .onChange(of: busy) { _, isBusy in if isBusy { withAnimation { proxy.scrollTo("busy", anchor: .bottom) } } }
            }
            .safeAreaInset(edge: .bottom) { inputBar }
            .navigationTitle("Wrist Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { items.removeAll() } label: { Image(systemName: "square.and.pencil") }
                        .disabled(items.isEmpty)
                        .accessibilityLabel("New chat")
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Orb(size: 110)
            Text("Ask your agent").font(.title2.weight(.semibold))
            Text("Same agent, memory and tools as your watch.").foregroundStyle(.secondary)
            VStack(spacing: 8) {
                ForEach(["What's on my calendar tomorrow?", "Any unread emails?", "Remind me to call mum at 6"], id: \.self) { s in
                    Button { text = s; Task { await send() } } label: {
                        Text(s).font(.subheadline).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.top, 8)
        }
        .padding(.top, 60)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message", text: $text, axis: .vertical)
                .lineLimit(1...5)
                .focused($focused)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            Button { Task { await send() } } label: {
                Image(systemName: "arrow.up").font(.headline).foregroundStyle(Color.white)
                    .frame(width: 40, height: 40)
                    .background(Theme.askGradient, in: Circle())
            }
            .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
    }

    private func send() async {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !busy else { return }
        text = ""
        items.append(ChatItem(role: .user, text: question))
        busy = true
        defer { busy = false }
        do {
            let r = try await Gateway.current().ask(question, id: UUID().uuidString)
            items.append(ChatItem(role: .agent, text: r.message, action: r.action))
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
                ForEach(notes) { note in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(note.text).lineLimit(6).textSelection(.enabled)
                        Label(friendlyDate(note.created_at), systemImage: "waveform")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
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
                                .font(.title2).foregroundStyle(mac.online ? Color.green : Color.secondary)
                                .frame(width: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mac.online ? "Mac online" : "Mac asleep or offline").font(.headline)
                                Text(mac.projects.isEmpty ? "No code projects set up" : "Projects: " + mac.projects.joined(separator: ", "))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                Section("Recent") {
                    ForEach(reply?.jobs ?? []) { job in
                        NavigationLink { JobDetail(job: job) } label: { JobRow(job: job) }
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
                .foregroundStyle(Color.white)
                .frame(width: 32, height: 32)
                .background(Theme.statusColor(job.status).gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(job.summary).lineLimit(2)
                HStack(spacing: 6) {
                    StatusPill(status: job.status)
                    Text(friendlyDate(job.updated_at)).font(.caption).foregroundStyle(.secondary)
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
                    if facts.isEmpty {
                        Text("Nothing yet. Tell your agent \"remember that…\" or import from ChatGPT.").foregroundStyle(.secondary)
                    }
                    ForEach(facts) { Text($0.fact) }
                        .onDelete { idx in
                            let doomed = idx.map { facts[$0] }
                            facts.remove(atOffsets: idx)
                            Task { for f in doomed { try? await Gateway.current().deleteFact(f.id) } }
                        }
                } header: {
                    Text("What your agent knows (\(facts.count))")
                } footer: {
                    if !facts.isEmpty { Text("Swipe left to forget something.") }
                }
                Section {
                    Button { importing = true } label: { Label("Import from ChatGPT…", systemImage: "square.and.arrow.down") }
                    Button(role: .destructive) { confirmReset = true } label: { Label("Clear conversation history", systemImage: "trash") }
                } footer: {
                    Text("Clearing history keeps these facts; it just starts a fresh conversation.")
                }
            }
            .refreshable { await load() }
            .task { await load() }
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

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Orb(size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(statusTitle).font(.headline)
                            Text(statusSubtitle).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    if let h = health {
                        if let problem = h.model?.problem { ErrorText(text: problem) }
                        row("Model", value: modelText(h), symbol: "cpu", ok: h.model?.problem == nil)
                        row("Speech-to-text", value: h.transcription == true ? "Ready" : "Needs a key", symbol: "waveform", ok: h.transcription == true)
                        row("Gmail", value: h.gmail == true ? "Connected" : "Not connected", symbol: "envelope", ok: h.gmail == true)
                        NavigationLink { PluginsView() } label: {
                            row("Plugins", value: pluginText(h), symbol: "puzzlepiece.extension", ok: h.mcp_problem == nil)
                        }
                        if let p = h.mcp_problem { ErrorText(text: p) }
                    }
                    ErrorText(text: healthError)
                } header: { Text("Agent") } footer: {
                    Text("To change the model or add plugins, see Choosing a model and Plugins in the README.")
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
            .navigationTitle("Settings")
            .refreshable { await loadHealth() }
            .task { await loadHealth() }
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
                .foregroundStyle(ok ? Color.green : Theme.amber)
        }
    }
    private func loadHealth() async {
        do { health = try await Gateway.current().health(); healthError = "" }
        catch { health = nil; healthError = error.localizedDescription }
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
        .navigationTitle("Plugins")
    }
    private func load() async {
        do { reply = try await Gateway.current().plugins(); error = "" }
        catch { self.error = error.localizedDescription }
    }
}
