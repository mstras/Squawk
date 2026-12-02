import Foundation
import SwiftUI
import WatchConnectivity
import WatchKit

@MainActor
final class WatchModel: NSObject, ObservableObject {
    @Published private(set) var credentials: Credentials?
    @Published private(set) var channels: [Channel] = []
    @Published private(set) var messagesByChannel: [String: [VoiceMessage]] = [:]
    @Published private(set) var pendingByChannel: [String: [PendingUpload]] = [:]
    @Published private(set) var sendingPendingIds: Set<String> = []
    @Published private(set) var unheard: [VoiceMessage] = []
    @Published private(set) var playingMessageId: String?
    @Published private(set) var isRecording = false
    @Published private(set) var sending = false
    @Published private(set) var myId: String?
    @Published var errorMessage: String?
    var visibleChannelId: String?

    private let store = LocalStore(folderName: Demo.enabled ? "SquawkDemo" : "Squawk")
    private let player = VoicePlayer()
    private let recorder = VoiceRecorder()
    private var pollTask: Task<Void, Never>?
    private var holding = false
    private var hasLoadedOnce = false
    private var api: APIClient? { credentials.map { APIClient(baseURL: $0.serverURL, token: $0.token) } }

    private static let credsKey = "credentials"

    override init() {
        super.init()
        if let legacyData = UserDefaults.standard.data(forKey: Self.credsKey),
           let legacy = try? JSONDecoder().decode(Credentials.self, from: legacyData) {
            CredentialStore.save(legacy)
            UserDefaults.standard.removeObject(forKey: Self.credsKey)
        }
        credentials = CredentialStore.load()
        unheard = store.unheard()
        pendingByChannel = Dictionary(grouping: store.pendingUploads(), by: \.channelId)
        if Demo.enabled { seedDemo() }
        player.onChange = { [weak self] id in self?.playingMessageId = id }
        player.onFinished = { [weak self] id in self?.didHear(id) }
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    // MARK: Credentials from the iPhone

    nonisolated private func apply(context: [String: Any]) {
        let creds: Credentials?
        if let server = context["server"] as? String, let token = context["token"] as? String, let url = URL(string: server) {
            creds = Credentials(serverURL: url, token: token)
        } else {
            creds = nil
        }
        Task { @MainActor in self.setCredentials(creds) }
    }

    private func setCredentials(_ creds: Credentials?) {
        guard creds != credentials else { return }
        credentials = creds
        CredentialStore.save(creds)
        if creds != nil {
            Task { await refresh() }
        } else {
            store.wipe()
            channels = []; unheard = []; messagesByChannel = [:]; pendingByChannel = [:]; sendingPendingIds = []
        }
    }

    func requestCredentialsFromPhone() {
        guard WCSession.default.activationState == .activated, WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(["request": "credentials"], replyHandler: { [weak self] reply in
            self?.apply(context: reply)
        }, errorHandler: nil)
    }

    // MARK: Polling (watchOS doesn't allow long-lived sockets for most apps)

    func becameActive() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    func becameInactive() {
        pollTask?.cancel()
        pollTask = nil
        if holding || isRecording {
            holding = false
            isRecording = false
            recorder.stopAndDiscard()
            AudioSessionConfig.deactivate()
        }
        store.prune()
    }

    func refresh() async {
        guard !Demo.enabled else { return }
        guard let api else { requestCredentialsFromPhone(); return }
        do {
            async let c = api.channels()
            async let u = api.unheard()
            async let me = api.me()
            let (channels, unheard, user) = try await (c, u, me)
            myId = user.id
            let previous = Set(self.unheard.map(\.id))
            store.upsert(unheard)
            store.reconcileUnheard(Set(unheard.map(\.id)))
            self.channels = channels.sorted { $0.lastActivity > $1.lastActivity }
            reload()

            let fresh = unheard.filter { !previous.contains($0.id) }
            if hasLoadedOnce, !fresh.isEmpty { WKInterfaceDevice.current().play(.notification) }
            hasLoadedOnce = true
            if let open = visibleChannelId {
                let arrivals = fresh.filter { $0.channelId == open }
                if !arrivals.isEmpty, playingMessageId == nil, !isRecording { await play(arrivals) }
            }
            for m in unheard where !store.hasAudio(m.id) { _ = try? await store.ensureAudio(for: m.id, api: api) }
        } catch let error as APIError where error.isUnauthorized {
            setCredentials(nil)
        } catch {
            // Offline; keep cached state.
        }
    }

    func loadMessages(for channelId: String) async {
        messagesByChannel[channelId] = store.messages(in: channelId)
        guard !Demo.enabled, let api, let list = try? await api.messages(channelId: channelId, limit: 30) else { return }
        store.upsert(list)
        reload()
    }

    private func reload() {
        unheard = store.unheard()
        var byChannel: [String: [VoiceMessage]] = [:]
        for c in channels { byChannel[c.id] = store.messages(in: c.id) }
        messagesByChannel = byChannel
        pendingByChannel = Dictionary(grouping: store.pendingUploads(), by: \.channelId)
        let counts = Dictionary(grouping: unheard, by: \.channelId).mapValues(\.count)
        channels = channels.map {
            var c = $0
            c.unheard = counts[c.id] ?? 0
            if let latest = byChannel[c.id]?.last?.createdAt {
                c.lastMessageAt = max(c.lastMessageAt ?? 0, latest)
            }
            return c
        }
        .sorted { $0.lastActivity > $1.lastActivity }
    }

    func unheardCount(in channelId: String) -> Int { unheard.filter { $0.channelId == channelId }.count }

    // MARK: Demo

    private func seedDemo() {
        credentials = Demo.credentials
        myId = Demo.meId
        store.wipe()
        store.upsert(Demo.messages)
        channels = Demo.channels
        reload()
        if Demo.screen == "talking" { isRecording = true }
    }

    // MARK: Talk

    func startTalking() {
        guard !isRecording, !holding else { return }
        holding = true
        player.stop()
        Task {
            guard await AudioSessionConfig.requestMicrophone() else {
                holding = false
                errorMessage = "Allow microphone access in the Watch app on iPhone."
                return
            }
            do {
                try AudioSessionConfig.activate()
                try recorder.start()
                guard holding else {
                    recorder.stopAndDiscard()
                    AudioSessionConfig.deactivate()
                    return
                } // released before the mic was ready
                isRecording = true
                WKInterfaceDevice.current().play(.start)
            } catch {
                holding = false
                AudioSessionConfig.deactivate()
                errorMessage = "Couldn't start the microphone."
            }
        }
    }

    func stopTalking(channelId: String) {
        holding = false
        guard isRecording else { return }
        isRecording = false
        WKInterfaceDevice.current().play(.stop)
        let clip = recorder.stop()
        AudioSessionConfig.deactivate()
        guard let clip else { return }
        let pending = PendingUpload(
            id: UUID().uuidString,
            channelId: channelId,
            durationMs: clip.durationMs,
            waveform: clip.waveform,
            createdAt: Date().timeIntervalSince1970 * 1000,
            error: nil
        )
        store.savePending(pending, copying: clip.file)
        try? FileManager.default.removeItem(at: clip.file)
        reload()
        uploadPending(pending, retries: 3)
    }

    func retryUpload(_ item: PendingUpload) {
        guard !sendingPendingIds.contains(item.id) else { return }
        store.updatePendingError(item.id, error: nil)
        reload()
        uploadPending(item, retries: 2)
    }

    func discardPending(_ item: PendingUpload) {
        store.removePending(item.id)
        reload()
    }

    private func uploadPending(_ item: PendingUpload, retries: Int) {
        guard let api else {
            store.updatePendingError(item.id, error: "Not signed in.")
            reload()
            return
        }
        let file = store.pendingAudioURL(item.id)
        sending = true
        sendingPendingIds.insert(item.id)
        Task {
            defer {
                sendingPendingIds.remove(item.id)
                sending = !sendingPendingIds.isEmpty
            }
            for attempt in 0..<retries {
                do {
                    let message = try await api.upload(
                        channelId: item.channelId,
                        file: file,
                        durationMs: item.durationMs,
                        messageId: item.id,
                        waveform: item.waveform
                    )
                    store.saveAudio(copying: file, for: message.id)
                    store.upsert([message])
                    store.removePending(item.id)
                    reload()
                    WKInterfaceDevice.current().play(.success)
                    return
                } catch {
                    if attempt + 1 < retries {
                        try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_500_000_000)
                    }
                }
            }
            store.updatePendingError(item.id, error: "Message didn't send.")
            reload()
            WKInterfaceDevice.current().play(.failure)
        }
    }

    // MARK: Listen

    func play(_ message: VoiceMessage) {
        if playingMessageId == message.id { player.stop(); return }
        Task { await play([message]) }
    }

    func playUnheard(in channelId: String? = nil) {
        Task { await play(unheard.filter { channelId == nil || $0.channelId == channelId }) }
    }

    private func play(_ messages: [VoiceMessage]) async {
        guard let api else { return }
        var items: [(id: String, url: URL)] = []
        for m in messages {
            if let url = try? await store.ensureAudio(for: m.id, api: api) { items.append((m.id, url)) }
        }
        if !items.isEmpty { player.play(items) }
    }

    func stopPlayback() { player.stop() }

    private func didHear(_ id: String) {
        guard store.message(id)?.heard == false else { return }
        store.markHeard(id)
        reload()
        Task { try? await api?.markHeard(messageId: id) }
    }
}

extension WatchModel: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let context = session.receivedApplicationContext
        if !context.isEmpty { apply(context: context) }
        Task { @MainActor in if self.credentials == nil { self.requestCredentialsFromPhone() } }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        apply(context: applicationContext)
    }
}
