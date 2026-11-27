import Foundation
import Security
import WatchConnectivity
import Combine

// MARK: - Settings (stored in the Keychain on both devices)

struct GatewaySettings: Codable {
    var baseURL: String
    var token: String
    func validatedURL() throws -> URL {
        guard let url = URL(string: baseURL), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              token.count >= 32 else { throw GatewayError.invalidSettings }
        return url
    }
}

enum GatewayError: LocalizedError {
    case invalidSettings, missingSettings, server(String)
    var errorDescription: String? {
        switch self {
        case .invalidSettings: return "Enter an HTTPS gateway URL and a gateway token (32+ characters)."
        case .missingSettings: return "Open Wrist Agent on your iPhone and tap Send settings to Watch."
        case .server(let message): return message
        }
    }
}

enum Vault {
    static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "WristAgent", kSecAttrAccount as String: "gateway"]
    static func save(_ settings: GatewaySettings) throws {
        _ = try settings.validatedURL()
        let data = try JSONEncoder().encode(settings)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw GatewayError.server("Could not save the gateway settings.")
            }
        } else if status != errSecSuccess {
            throw GatewayError.server("Could not update the gateway settings.")
        }
    }
    static func load() -> GatewaySettings? {
        var item = query
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(GatewaySettings.self, from: data)
    }
}

// MARK: - iPhone -> Watch settings sync

final class Connection: NSObject, ObservableObject, WCSessionDelegate {
    @Published var status = ""
    override init() {
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }
    func send(_ settings: GatewaySettings) throws {
        try Vault.save(settings)
        guard WCSession.default.activationState == .activated else {
            throw GatewayError.server("Watch connection is starting. Try Send again.")
        }
        try WCSession.default.updateApplicationContext(["settings": try JSONEncoder().encode(settings)])
        status = "Settings sent. Open Wrist Agent on the Watch to receive them."
    }
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if let error { DispatchQueue.main.async { self.status = error.localizedDescription } }
        if activationState == .activated {
            self.session(session, didReceiveApplicationContext: session.receivedApplicationContext)
        }
    }
    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let data = applicationContext["settings"] as? Data else { return }
        do {
            let settings = try JSONDecoder().decode(GatewaySettings.self, from: data)
            try Vault.save(settings)
            DispatchQueue.main.async { self.status = "Gateway connected" }
        } catch { DispatchQueue.main.async { self.status = error.localizedDescription } }
    }
    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    #endif
}

// MARK: - API models

struct PendingAction: Decodable, Identifiable, Equatable {
    let id: String
    let kind: String
    let summary: String
}

struct AskReply: Decodable {
    let status: String?
    let message: String
    let action: PendingAction?
}

struct StatusReply: Decodable {
    let status: String?
    let message: String
}

struct Note: Decodable, Identifiable {
    let id: String
    let text: String
    let created_at: String
}

struct Job: Decodable, Identifiable {
    let id: String
    let kind: String
    let summary: String
    let status: String
    let result: String?
    let created_at: String
    let updated_at: String
}

struct MacStatus: Decodable {
    let online: Bool
    let seen: String?
    let projects: [String]
}

struct Fact: Decodable, Identifiable {
    let id: Int
    let fact: String
}

struct HealthReply: Decodable {
    struct Model: Decodable { let provider: String?; let name: String?; let problem: String? }
    let status: String
    let model: Model?
    let transcription: Bool?
    let gmail: Bool?
    let mac_token: Bool?
    let mcp_servers: Int?
    let mcp_problem: String?
}

struct PluginsReply: Decodable {
    struct Tool: Decodable, Identifiable { let name: String; let confirm: Bool; let description: String; var id: String { name } }
    let servers: [String]
    let errors: [String]
    let tools: [Tool]
}

private struct Transcript: Decodable { let transcript: String }
private struct NotesReply: Decodable { let notes: [Note] }
struct JobsReply: Decodable { let jobs: [Job]; let mac: MacStatus }
private struct FactsReply: Decodable { let facts: [Fact] }

func friendlyDate(_ iso: String) -> String {
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let date = parser.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return iso }
    let f = DateFormatter()
    f.doesRelativeDateFormatting = true
    f.dateStyle = .short
    f.timeStyle = .short
    return f.string(from: date)
}

// MARK: - Gateway client

struct Gateway {
    let settings: GatewaySettings

    static func current() throws -> Gateway {
        guard let s = Vault.load() else { throw GatewayError.missingSettings }
        return Gateway(settings: s)
    }

    private func call(_ method: String, _ path: String, body: Data? = nil,
                      type: String = "application/json", timeout: TimeInterval = 60,
                      acceptAnyStatus: Bool = false) async throws -> Data {
        let base = try settings.validatedURL().absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + "/" + path) else { throw GatewayError.invalidSettings }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        let (data, response): (Data, URLResponse)
        do {
            if let body { (data, response) = try await URLSession.shared.upload(for: request, from: body) }
            else { (data, response) = try await URLSession.shared.data(for: request) }
        } catch {
            throw GatewayError.server("Couldn't reach Wrist Agent (\(error.localizedDescription)).")
        }
        guard let http = response as? HTTPURLResponse else { throw GatewayError.server("No response from the gateway.") }
        guard acceptAnyStatus || (200..<300).contains(http.statusCode) else {
            let reply = try? JSONDecoder().decode(StatusReply.self, from: data)
            throw GatewayError.server(reply?.message ?? "Gateway error \(http.statusCode).")
        }
        return data
    }

    private func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw GatewayError.server("Unexpected reply from the gateway.") }
    }

    func transcribe(_ file: URL) async throws -> String {
        let data = try await call("POST", "audio", body: Data(contentsOf: file), type: "audio/mp4", timeout: 120)
        return try decode(Transcript.self, data).transcript
    }
    func ask(_ text: String, id: String) async throws -> AskReply {
        try decode(AskReply.self, try await call("POST", "ask", body: json(["text": text, "request_id": id]), timeout: 150))
    }
    func saveNote(_ text: String, id: String) async throws -> StatusReply {
        try decode(StatusReply.self, try await call("POST", "notes", body: json(["text": text, "request_id": id])))
    }
    func decide(_ action: PendingAction, approve: Bool) async throws -> StatusReply {
        let path = "actions/\(action.id)/\(approve ? "confirm" : "cancel")"
        return try decode(StatusReply.self, try await call("POST", path, body: json([:]), timeout: 60))
    }
    func notes(search: String = "") async throws -> [Note] {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        let q = search.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return try decode(NotesReply.self, try await call("GET", "notes?limit=200&q=\(q)")).notes
    }
    func jobs() async throws -> JobsReply { try decode(JobsReply.self, try await call("GET", "jobs?limit=50")) }
    func facts() async throws -> [Fact] { try decode(FactsReply.self, try await call("GET", "memory")).facts }
    func importFacts(_ text: String) async throws -> String {
        struct R: Decodable { let message: String }
        return try decode(R.self, try await call("POST", "memory", body: json(["text": text]))).message
    }
    func deleteFact(_ id: Int) async throws { _ = try await call("DELETE", "memory/\(id)") }
    /// Server status: which model is live, Gmail, plugins. Answers even when setup is incomplete.
    func health() async throws -> HealthReply {
        try decode(HealthReply.self, try await call("GET", "health", timeout: 20, acceptAnyStatus: true))
    }
    func plugins() async throws -> PluginsReply { try decode(PluginsReply.self, try await call("GET", "mcp", timeout: 40)) }
    func resetConversation() async throws -> String {
        try decode(StatusReply.self, try await call("POST", "conversation/reset", body: json([:]))).message
    }
}
