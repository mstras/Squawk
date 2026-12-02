import Foundation

enum APIError: LocalizedError {
    case server(status: Int, message: String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .server(_, let message): return message
        case .badResponse: return "Unexpected response from the server."
        }
    }

    var isUnauthorized: Bool {
        if case .server(401, _) = self { return true }
        return false
    }
}

/// Thin async wrapper around the Squawk relay's HTTP API.
struct APIClient {
    let baseURL: URL
    let token: String?

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private static let decoder = JSONDecoder()

    // MARK: Core

    private func makeRequest(_ method: String, _ path: String, query: [URLQueryItem] = []) -> URLRequest {
        var url = baseURL.appendingPathComponent(path)
        if !query.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = query
            url = components.url ?? url
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    @discardableResult
    private func perform(_ request: URLRequest, body: Data? = nil) async throws -> Data {
        let (data, response): (Data, URLResponse)
        if let body {
            (data, response) = try await Self.session.upload(for: request, from: body)
        } else {
            (data, response) = try await Self.session.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw APIError.server(status: http.statusCode, message: message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
        return data
    }

    private func json<T: Decodable>(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> T {
        let data = try await raw(method, path, body)
        return try Self.decoder.decode(T.self, from: data)
    }

    @discardableResult
    private func raw(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> Data {
        var request = makeRequest(method, path)
        var payload: Data?
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            payload = try JSONSerialization.data(withJSONObject: body)
        }
        return try await perform(request, body: payload)
    }

    // MARK: Account

    static func register(server: URL, name: String, secret: String) async throws -> RegisterResponse {
        try await APIClient(baseURL: server, token: nil).json("POST", "api/register", ["name": name, "secret": secret])
    }

    static func recover(server: URL, inviteCode: String, recoveryCode: String, secret: String) async throws -> RegisterResponse {
        try await APIClient(baseURL: server, token: nil).json("POST", "api/recover", [
            "inviteCode": inviteCode,
            "recoveryCode": recoveryCode,
            "secret": secret,
        ])
    }

    func me() async throws -> User { try await json("GET", "api/me") }
    func rename(_ name: String) async throws -> User { try await json("PATCH", "api/me", ["name": name]) }
    func createRecoveryCode() async throws -> String {
        let r: RecoveryResponse = try await json("POST", "api/me/recovery")
        return r.recoveryCode
    }
    func deleteAccount() async throws { try await raw("DELETE", "api/me") }

    func registerDevice(id: String, platform: String, apnsToken: String?, pttToken: String?, pttChannelId: String?, clearPTT: Bool = false, sandbox: Bool) async throws {
        var body: [String: Any] = ["deviceId": id, "platform": platform, "sandbox": sandbox]
        if let apnsToken { body["apnsToken"] = apnsToken }
        if clearPTT {
            body["pttToken"] = NSNull()
            body["pttChannelId"] = NSNull()
        } else {
            if let pttToken { body["pttToken"] = pttToken }
            if let pttChannelId { body["pttChannelId"] = pttChannelId }
        }
        try await raw("POST", "api/devices", body)
    }

    // MARK: Channels

    func channels() async throws -> [Channel] { try await json("GET", "api/channels") }
    func addContact(inviteCode: String) async throws -> Channel { try await json("POST", "api/contacts", ["inviteCode": inviteCode]) }
    func createGroup(name: String) async throws -> Channel { try await json("POST", "api/channels", ["name": name]) }
    func joinGroup(code: String) async throws -> Channel { try await json("POST", "api/channels/join", ["joinCode": code]) }
    func leave(channelId: String) async throws { try await raw("DELETE", "api/channels/\(channelId)") }

    // MARK: Messages

    func messages(channelId: String, limit: Int = 100) async throws -> [VoiceMessage] {
        let request = makeRequest("GET", "api/channels/\(channelId)/messages", query: [URLQueryItem(name: "limit", value: String(limit))])
        return try Self.decoder.decode([VoiceMessage].self, from: try await perform(request))
    }

    func unheard() async throws -> [VoiceMessage] { try await json("GET", "api/messages/unheard") }

    @discardableResult
    func markHeard(messageId: String) async throws -> Int {
        let r: UnheardCount = try await json("POST", "api/messages/\(messageId)/heard")
        return r.unheard
    }

    @discardableResult
    func markChannelHeard(channelId: String) async throws -> Int {
        let r: UnheardCount = try await json("POST", "api/channels/\(channelId)/heard")
        return r.unheard
    }

    func audio(messageId: String) async throws -> Data {
        try await perform(makeRequest("GET", "api/messages/\(messageId)/audio"))
    }

    func upload(channelId: String, file: URL, durationMs: Int, messageId: String, waveform: [Int] = []) async throws -> VoiceMessage {
        var request = makeRequest("POST", "api/channels/\(channelId)/messages")
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        request.setValue(String(durationMs), forHTTPHeaderField: "X-Duration-Ms")
        request.setValue(messageId, forHTTPHeaderField: "X-Message-Id")
        if !waveform.isEmpty {
            request.setValue(waveform.map(String.init).joined(separator: ","), forHTTPHeaderField: "X-Waveform")
        }
        request.timeoutInterval = 60
        let data = try await perform(request, body: try Data(contentsOf: file))
        return try Self.decoder.decode(VoiceMessage.self, from: data)
    }

    var webSocketRequest: URLRequest? {
        guard var components = URLComponents(url: baseURL.appendingPathComponent("ws"), resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }
}
