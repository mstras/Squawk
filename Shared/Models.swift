import Foundation

struct User: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    let inviteCode: String
}

struct Member: Codable, Identifiable, Hashable {
    let id: String
    let name: String
}

struct Channel: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case direct, group }

    let id: String
    let kind: Kind
    var name: String
    let joinCode: String?
    var members: [Member]
    var unheard: Int
    var lastMessageAt: Double?
    let createdAt: Double

    /// Server channel ids are upper-case UUIDs, which double as the PushToTalk channel UUID.
    var uuid: UUID { UUID(uuidString: id) ?? UUID() }
    var lastActivity: Date { Date(timeIntervalSince1970: (lastMessageAt ?? createdAt) / 1000) }
}

struct VoiceMessage: Codable, Identifiable, Hashable {
    let id: String
    let channelId: String
    let senderId: String
    let senderName: String
    let durationMs: Int
    let mime: String
    let size: Int
    var waveform: [Int]?
    let createdAt: Double
    var heard: Bool

    var date: Date { Date(timeIntervalSince1970: createdAt / 1000) }
    var seconds: Int { max(1, Int((Double(durationMs) / 1000).rounded())) }
}

struct PendingUpload: Codable, Identifiable, Hashable {
    let id: String
    let channelId: String
    let durationMs: Int
    let waveform: [Int]
    let createdAt: Double
    var error: String?

    var date: Date { Date(timeIntervalSince1970: createdAt / 1000) }
    var seconds: Int { max(1, Int((Double(durationMs) / 1000).rounded())) }
}

struct RegisterResponse: Codable {
    let token: String
    let user: User
}

struct RecoveryResponse: Codable {
    let recoveryCode: String
}

struct UnheardCount: Codable {
    let unheard: Int
}

/// Events pushed by the relay over the WebSocket.
struct ServerEvent: Decodable {
    let type: String          // hello | message | heard | listened | channels
    let message: VoiceMessage?
    let messageId: String?
    let channelId: String?
    let unheard: Int?
    let name: String?
}

struct Credentials: Codable, Equatable {
    var serverURL: URL
    var token: String
}

extension Int {
    var durationLabel: String {
        let s = Swift.max(1, self)
        return s >= 60 ? String(format: "%d:%02d", s / 60, s % 60) : "\(s)s"
    }
}

extension String {
    /// Extracts a 6-character Squawk invite/join code from typed input or pasted share text.
    var squawkCode: String {
        let upper = uppercased()
        if let range = upper.range(of: #"\b[A-HJ-NP-Z2-9]{6}\b"#, options: [.regularExpression, .backwards]) {
            return String(upper[range])
        }
        return upper.filter { $0.isLetter || $0.isNumber }
    }
}
