import Foundation

/// On-device copy of messages and their audio, so unheard messages survive restarts and play offline.
final class LocalStore {
    private let root: URL
    private let audioDir: URL
    private let indexURL: URL
    private let queue = DispatchQueue(label: "squawk.localstore")
    private let ioQueue = DispatchQueue(label: "squawk.localstore.io", qos: .utility)
    private var messages: [String: VoiceMessage] = [:]
    private var persistGeneration = 0

    init(folderName: String = "Squawk") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = base.appendingPathComponent(folderName, isDirectory: true)
        audioDir = root.appendingPathComponent("Audio", isDirectory: true)
        indexURL = root.appendingPathComponent("messages.json")
        try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([VoiceMessage].self, from: data) {
            messages = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    // MARK: Messages

    func upsert(_ list: [VoiceMessage]) {
        queue.sync {
            for m in list {
                // Never flip a message we already heard locally back to unheard.
                if let existing = messages[m.id], existing.heard, !m.heard {
                    var copy = m; copy.heard = true
                    messages[m.id] = copy
                } else {
                    messages[m.id] = m
                }
            }
            persist()
        }
    }

    /// Replace the server's view of which messages are unheard (anything not in `ids` is heard).
    func reconcileUnheard(_ ids: Set<String>) {
        queue.sync {
            for (id, m) in messages where !m.heard && !ids.contains(id) {
                var copy = m; copy.heard = true
                messages[id] = copy
            }
            persist()
        }
    }

    func markHeard(_ id: String) {
        queue.sync {
            guard var m = messages[id], !m.heard else { return }
            m.heard = true
            messages[id] = m
            persist()
        }
    }

    func message(_ id: String) -> VoiceMessage? { queue.sync { messages[id] } }

    func messages(in channelId: String) -> [VoiceMessage] {
        queue.sync { messages.values.filter { $0.channelId == channelId }.sorted { $0.createdAt < $1.createdAt } }
    }

    func unheard() -> [VoiceMessage] {
        queue.sync { messages.values.filter { !$0.heard }.sorted { $0.createdAt < $1.createdAt } }
    }

    func removeChannel(_ channelId: String) {
        queue.sync {
            for (id, m) in messages where m.channelId == channelId {
                messages[id] = nil
                try? FileManager.default.removeItem(at: audioURL(id))
            }
            persist()
        }
    }

    func wipe() {
        queue.sync {
            messages = [:]
            persistGeneration += 1
        }
        ioQueue.sync {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        }
    }

    /// Drop heard messages older than `days` (unheard ones are kept until heard).
    func prune(olderThanDays days: Int = 30) {
        let cutoff = (Date().timeIntervalSince1970 - Double(days) * 86400) * 1000
        queue.sync {
            var changed = false
            for (id, m) in messages where m.heard && m.createdAt < cutoff {
                messages[id] = nil
                try? FileManager.default.removeItem(at: audioURL(id))
                changed = true
            }
            if changed { persist() }
        }
    }

    private func persist() {
        persistGeneration += 1
        let generation = persistGeneration
        let list = Array(messages.values)
        let indexURL = self.indexURL
        ioQueue.async { [weak self] in
            guard let self else { return }
            let current = self.queue.sync { self.persistGeneration }
            guard generation == current else { return }
            if let data = try? JSONEncoder().encode(list) {
                try? data.write(to: indexURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }

    // MARK: Audio

    func audioURL(_ id: String) -> URL { audioDir.appendingPathComponent("\(id).m4a") }
    func hasAudio(_ id: String) -> Bool { FileManager.default.fileExists(atPath: audioURL(id).path) }

    func saveAudio(_ data: Data, for id: String) throws {
        try data.write(to: audioURL(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func saveAudio(copying file: URL, for id: String) {
        try? FileManager.default.removeItem(at: audioURL(id))
        try? FileManager.default.copyItem(at: file, to: audioURL(id))
    }

    /// Returns a local file for the message, downloading it if needed.
    func ensureAudio(for id: String, api: APIClient) async throws -> URL {
        if hasAudio(id) { return audioURL(id) }
        let data = try await api.audio(messageId: id)
        try saveAudio(data, for: id)
        return audioURL(id)
    }
}
