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
                JobsView().tabItem { Label("Jobs", systemImage: "desktopcomputer") }
                MemoryView().tabItem { Label("Memory", systemImage: "brain") }
                SettingsView(connection: connection).tabItem { Label("Settings", systemImage: "gear") }
            }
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
    var body: some View { if !text.isEmpty { Text(text).foregroundStyle(.red).font(.footnote) } }
}

// MARK: Ask (typed, for testing or when talking isn't practical)

struct AskView: View {
    @State private var text = ""
    @State private var reply: AskReply?
    @State private var message = ""
    @State private var busy = false
    @State private var error = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Ask your agent…", text: $text, axis: .vertical).lineLimit(1...6)
                    Button { Task { await send() } } label: { Text(busy ? String("Thinking…") : String("Send")) }
                        .disabled(busy || text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if !message.isEmpty {
                    Section("Reply") {
                        Text(message).textSelection(.enabled)
                        if let action = reply?.action {
                            Text(action.summary).font(.footnote).foregroundStyle(.secondary)
                            HStack {
                                Button("Cancel", role: .destructive) { Task { await decide(action, false) } }
                                Spacer()
                                Button("Confirm") { Task { await decide(action, true) } }.bold()
                            }.buttonStyle(.borderless)
                        }
                    }
                }
                ErrorText(text: error)
            }
            .navigationTitle("Wrist Agent")
        }
    }
    private func send() async {
        busy = true; error = ""
        defer { busy = false }
        do {
            let r = try await Gateway.current().ask(text, id: UUID().uuidString)
            reply = r; message = r.message; text = ""
        } catch { self.error = error.localizedDescription }
    }
    private func decide(_ action: PendingAction, _ approve: Bool) async {
        do {
            let r = try await Gateway.current().decide(action, approve: approve)
            message = r.message; reply = nil
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: Notes

struct NotesView: View {
    @State private var notes: [Note] = []
    @State private var search = ""
    @State private var error = ""
    var body: some View {
        NavigationStack {
            List {
                ErrorText(text: error)
                if notes.isEmpty && error.isEmpty { Text("No notes yet. Tap Make a note on your watch.").foregroundStyle(.secondary) }
                ForEach(notes) { note in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(note.text).textSelection(.enabled)
                        Text(friendlyDate(note.created_at)).font(.caption).foregroundStyle(.secondary)
                    }
                    .contextMenu {
                        Button("Copy") { UIPasteboard.general.string = note.text }
                        ShareLink(item: note.text)
                    }
                }
            }
            .searchable(text: $search)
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
    }
}

// MARK: Jobs (Mac tasks and emails)

struct JobsView: View {
    @State private var reply: JobsReply?
    @State private var error = ""
    var body: some View {
        NavigationStack {
            List {
                ErrorText(text: error)
                if let mac = reply?.mac {
                    Section {
                        Label(mac.online ? String("Mac online") : String("Mac asleep or offline"),
                              systemImage: mac.online ? "checkmark.circle.fill" : "moon.zzz.fill")
                            .foregroundStyle(mac.online ? Color.green : Color.secondary)
                        if !mac.projects.isEmpty {
                            Text("Projects: " + mac.projects.joined(separator: ", ")).font(.footnote)
                        }
                    }
                }
                Section("Recent") {
                    ForEach(reply?.jobs ?? []) { job in
                        NavigationLink {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(job.summary).font(.headline)
                                    Text(job.status.replacingOccurrences(of: "_", with: " ").capitalized).foregroundStyle(.secondary)
                                    if let result = job.result { Text(result).font(.system(.footnote, design: .monospaced)).textSelection(.enabled) }
                                }.padding()
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(job.summary).lineLimit(2)
                                Text("\(job.status.replacingOccurrences(of: "_", with: " ")) · \(friendlyDate(job.updated_at))")
                                    .font(.caption).foregroundStyle(color(job.status))
                            }
                        }
                    }
                }
            }
            .refreshable { await load() }
            .task { await load() }
            .navigationTitle("Jobs")
        }
    }
    private func color(_ status: String) -> Color {
        switch status { case "done": .green; case "failed": .red; case "running", "queued": .orange; default: .secondary }
    }
    private func load() async {
        do { reply = try await Gateway.current().jobs(); error = "" }
        catch { self.error = error.localizedDescription }
    }
}

// MARK: Memory

struct MemoryView: View {
    @State private var facts: [Fact] = []
    @State private var importing = false
    @State private var importText = ""
    @State private var status = ""
    @State private var error = ""
    var body: some View {
        NavigationStack {
            List {
                ErrorText(text: error)
                if !status.isEmpty { Text(status).font(.footnote) }
                Section("What your agent knows (\(facts.count))") {
                    ForEach(facts) { Text($0.fact) }
                        .onDelete { idx in
                            let doomed = idx.map { facts[$0] }
                            facts.remove(atOffsets: idx)
                            Task { for f in doomed { try? await Gateway.current().deleteFact(f.id) } }
                        }
                }
                Section {
                    Button("Import from ChatGPT…") { importing = true }
                    Button("Clear conversation history", role: .destructive) {
                        Task {
                            do { status = try await Gateway.current().resetConversation() }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                } footer: {
                    Text("Clearing history keeps these facts; it just starts a fresh conversation.")
                }
            }
            .refreshable { await load() }
            .task { await load() }
            .navigationTitle("Memory")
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
    var body: some View {
        NavigationStack {
            Form {
                Section("Gateway") {
                    TextField("https://wrist-agent.<you>.workers.dev", text: $endpoint)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField("Gateway token", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Save and send to Watch") {
                        do {
                            try connection.send(GatewaySettings(
                                baseURL: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                                token: token.trimmingCharacters(in: .whitespacesAndNewlines)))
                            error = ""
                        } catch { self.error = error.localizedDescription }
                    }
                    if !connection.status.isEmpty { Text(connection.status).font(.footnote) }
                    ErrorText(text: error)
                }
                Section {
                    Text("Easiest: scan the QR code that setup.sh shows on your Mac with the iPhone Camera.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("How it works") {
                    Text("Watch: tap Ask agent or Make a note, speak, tap stop. Emails and coding tasks wait for you to tap Confirm.")
                    Text("Your Mac handles Claude Code, music, Calendar and Reminders whenever it's awake. Everything else works anytime.")
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                if let saved = Vault.load() { endpoint = saved.baseURL; token = saved.token }
            }
        }
    }
}
