import Foundation

/// A notification, independent of where it is delivered (macOS banner, ntfy).
struct Alert: Equatable, Sendable {
    var title: String
    var body: String
    /// ntfy scale: 1 min … 5 max. 3 is the default.
    var priority = 3
    var tags: [String] = []
}

struct NtfyConfig: Equatable, Sendable {
    var server: String
    var topic: String
    var token: String?
}

enum NtfyError: Error, Equatable, Sendable {
    case invalidConfig
    case http(Int)
    case transport(String)

    var message: String {
        switch self {
        case .invalidConfig: return "Check the server address and topic."
        case .http(401), .http(403): return "The server rejected the request (HTTP \(self.code)). Check the access token."
        case .http(let c): return "The server answered HTTP \(c)."
        case .transport(let m): return m
        }
    }

    private var code: Int { if case .http(let c) = self { return c } else { return 0 } }
}

/// Publishes to ntfy.sh (or a self-hosted server) with its JSON API.
struct NtfyClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    var transport: Transport = { try await URLSession.shared.data(for: $0) }

    static func isValidTopic(_ t: String) -> Bool {
        !t.isEmpty && t.count <= 64 && t.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    static func request(_ config: NtfyConfig, _ alert: Alert) -> URLRequest? {
        var server = config.server.trimmingCharacters(in: .whitespacesAndNewlines)
        while server.hasSuffix("/") { server.removeLast() }
        guard let url = URL(string: server + "/"), let scheme = url.scheme, ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, isValidTopic(config.topic) else { return nil }
        var r = URLRequest(url: url, timeoutInterval: 15)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = config.token, !token.isEmpty { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = ["topic": config.topic, "title": alert.title, "message": alert.body,
                                   "priority": alert.priority, "tags": alert.tags]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return r
    }

    func send(_ alert: Alert, to config: NtfyConfig) async -> Result<Void, NtfyError> {
        guard let req = Self.request(config, alert) else { return .failure(.invalidConfig) }
        do {
            let (_, response) = try await transport(req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(code) ? .success(()) : .failure(.http(code))
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
    }
}
