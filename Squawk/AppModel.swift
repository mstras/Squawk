import AVFoundation
import Foundation
import SwiftUI
import UIKit
import UserNotifications

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    // MARK: Published state

    @Published private(set) var credentials: Credentials?
    @Published private(set) var me: User?
    @Published private(set) var channels: [Channel] = []
    @Published private(set) var messagesByChannel: [String: [VoiceMessage]] = [:]
    @Published private(set) var pendingByChannel: [String: [PendingUpload]] = [:]
    @Published private(set) var sendingPendingIds: Set<String> = []
    @Published private(set) var unheard: [VoiceMessage] = []
    @Published private(set) var tunedChannelId: String?
    @Published private(set) var isTransmitting = false
    @Published private(set) var playingMessageId: String?
    @Published private(set) var playingProgress: Double = 0
    @Published private(set) var isConnected = false
    @Published private(set) var uploadingCount = 0
    @Published var openChannelId: String?
    /// The conversation currently on screen (used for auto-play), not published to avoid view churn.
    var visibleChannelId: String?
    @Published var errorMessage: String?

    var pttAvailable: Bool { ptt.isAvailable || Demo.enabled }

    // MARK: Services

    let store = LocalStore(folderName: Demo.enabled ? "SquawkDemo" : "Squawk")
    let ptt = PTTController()
    private let socket = EventSocket()
    private let player = VoicePlayer()
    private let recorder = VoiceRecorder()
    private let watch = WatchBridge()

    private var api: APIClient? { credentials.map { APIClient(baseURL: $0.serverURL, token: $0.token) } }
    private var apnsToken: String?
    private var pttToken: String?
    private var started = false
    private var isRegisteringDevice = false
    private var needsDeviceReregister = false
    private var pendingClearPTT = false

    private let deviceId: String = {
        if let id = UserDefaults.standard.string(forKey: "deviceId") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "deviceId")
        return id
    }()

    private var isSandbox: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    private init() {
        credentials = CredentialStore.load()
        tunedChannelId = UserDefaults.standard.string(forKey: "tunedChannelId")
        unheard = store.unheard()
        pendingByChannel = Dictionary(grouping: store.pendingUploads(), by: \.channelId)

        ptt.delegate = self
        player.onChange = { [weak self] id in
            self?.playingMessageId = id
            if id == nil { self?.playingProgress = 0 }
        }
        player.onProgress = { [weak self] id, ratio in
            guard let self, self.playingMessageId == id else { return }
            self.playingProgress = ratio
        }
        player.onFinished = { [weak self] id in self?.didHear(id) }
        socket.onConnectionChange = { [weak self] up in
            self?.isConnected = up
            if up { Task { await self?.refresh() } }
        }
        socket.onEvent = { [weak self] event in self?.handle(event) }
    }

    /// Called from the app delegate at launch.
    func start() async {
        guard !started else { return }
        started = true
        if Demo.enabled { seedDemo(); return }
        AudioSessionConfig.configure()
        watch.start()
        watch.send(credentials)
        await ptt.setUp()
        if credentials != nil { await afterSignIn() }
    }

    // MARK: Account

    func signIn(server: String, name: String, secret: String) async throws {
        let url = try normalizedServerURL(server)
        let result = try await APIClient.register(server: url, name: name, secret: secret)
        try await finishAuth(url: url, result: result)
    }

    func recover(server: String, inviteCode: String, recoveryCode: String, secret: String) async throws {
        let url = try normalizedServerURL(server)
        let result = try await APIClient.recover(server: url, inviteCode: inviteCode, recoveryCode: recoveryCode, secret: secret)
        try await finishAuth(url: url, result: result)
    }

    private func normalizedServerURL(_ server: String) throws -> URL {
        var text = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), url.host != nil else {
            throw APIError.server(status: 0, message: "That server address doesn't look right.")
        }
        return url
    }

    private func finishAuth(url: URL, result: RegisterResponse) async throws {
        let creds = Credentials(serverURL: url, token: result.token)
        CredentialStore.save(creds)
        credentials = creds
        me = result.user
        watch.send(creds)
        await afterSignIn()
    }

    func generateRecoveryCode() async -> String? {
        await runReturning { try await self.api?.createRecoveryCode() }
    }

    func signOut(deleteAccount: Bool = false) async {
        if deleteAccount { try? await api?.deleteAccount() }
        ptt.leave()
        socket.disconnect()
        player.stop()
        CredentialStore.save(nil)
        watch.send(nil)
        store.wipe()
        credentials = nil
        me = nil
        channels = []
        messagesByChannel = [:]
        pendingByChannel = [:]
        sendingPendingIds = []
        unheard = []
        playingProgress = 0
        tunedChannelId = nil
        UserDefaults.standard.removeObject(forKey: "tunedChannelId")
        updateBadge()
    }

    func rename(_ name: String) async {
        await run { self.me = try await self.api?.rename(name) }
    }

    private func afterSignIn() async {
        await requestPermissions()
        connect()
        await refresh()
        await registerDevice()
    }

    private func requestPermissions() async {
        _ = await AudioSessionConfig.requestMicrophone()
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        if granted { UIApplication.shared.registerForRemoteNotifications() }
    }

    // MARK: Lifecycle

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            socket.resetBackoff()
            connect()
            Task { await refresh() }
        case .background:
            if fallbackChannelId != nil { releaseTalk() }
            socket.disconnect()
            store.prune()
        default: break
        }
    }

    private func connect() {
        guard !Demo.enabled, let request = api?.webSocketRequest else { return }
        socket.connect(to: request)
    }

    func didRegisterForRemoteNotifications(token: Data) {
        apnsToken = token.map { String(format: "%02x", $0) }.joined()
        Task { await registerDevice() }
    }

    private func registerDevice(clearPTT: Bool = false) async {
        if clearPTT { pendingClearPTT = true }
        if isRegisteringDevice {
            needsReregisterFlag()
            return
        }
        guard let api else { return }
        isRegisteringDevice = true
        defer { isRegisteringDevice = false }
        repeat {
            needsDeviceReregister = false
            let shouldClear = pendingClearPTT
            pendingClearPTT = false
            try? await api.registerDevice(
                id: deviceId,
                platform: "ios",
                apnsToken: apnsToken,
                pttToken: pttToken,
                pttChannelId: pttToken == nil ? nil : tunedChannelId,
                clearPTT: shouldClear,
                sandbox: isSandbox
            )
        } while needsDeviceReregister
    }

    private func needsReregisterFlag() {
        needsDeviceReregister = true
    }

    // MARK: Data

    func refresh() async {
        guard !Demo.enabled, let api else { return }
        do {
            async let meTask = api.me()
            async let channelsTask = api.channels()
            async let unheardTask = api.unheard()
            let (me, channels, unheard) = try await (meTask, channelsTask, unheardTask)
            self.me = me
            self.channels = channels
            store.upsert(unheard)
            store.reconcileUnheard(Set(unheard.map(\.id)))
            reloadLocal()
            for c in channels where c.id == tunedChannelId { ptt.updateName(c.name, channelId: c.id) }
            if let tuned = tunedChannelId, !channels.contains(where: { $0.id == tuned }) { untune() }
            await prefetch(unheard)
        } catch let error as APIError where error.isUnauthorized {
            errorMessage = "Your account no longer exists on this server. Sign in again."
            await signOut()
        } catch {
            // Offline: keep showing what we have locally.
        }
    }

    func loadMessages(for channelId: String) async {
        messagesByChannel[channelId] = store.messages(in: channelId)
        guard !Demo.enabled, let api, let list = try? await api.messages(channelId: channelId) else { return }
        store.upsert(list)
        reloadLocal()
    }

    private func prefetch(_ messages: [VoiceMessage]) async {
        guard let api else { return }
        for m in messages where !store.hasAudio(m.id) {
            _ = try? await store.ensureAudio(for: m.id, api: api)
        }
    }

    private func reloadLocal() {
        unheard = store.unheard()
        var byChannel: [String: [VoiceMessage]] = [:]
        for id in Set(messagesByChannel.keys).union(channels.map(\.id)) { byChannel[id] = store.messages(in: id) }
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
        updateBadge()
    }

    private func updateBadge() {
        UNUserNotificationCenter.current().setBadgeCount(unheard.count)
    }

    func channel(_ id: String) -> Channel? { channels.first { $0.id == id } }
    func unheardCount(in channelId: String) -> Int { unheard.filter { $0.channelId == channelId }.count }

    // MARK: Contacts & channels

    func addContact(code: String) async -> Channel? {
        await runReturning { try await self.api?.addContact(inviteCode: code) }.map { added($0) }
    }

    func createGroup(name: String) async -> Channel? {
        await runReturning { try await self.api?.createGroup(name: name) }.map { added($0) }
    }

    func joinGroup(code: String) async -> Channel? {
        await runReturning { try await self.api?.joinGroup(code: code) }.map { added($0) }
    }

    private func added(_ channel: Channel) -> Channel {
        if !channels.contains(where: { $0.id == channel.id }) { channels.insert(channel, at: 0) }
        return channel
    }

    func leave(_ channel: Channel) async {
        await run {
            try await self.api?.leave(channelId: channel.id)
            if self.tunedChannelId == channel.id { self.untune() }
            self.store.removeChannel(channel.id)
            self.channels.removeAll { $0.id == channel.id }
            self.reloadLocal()
        }
    }

    // MARK: Walkie-talkie (PushToTalk channel)

    /// "Tune in" makes this conversation the one the system talk button and lock-screen use,
    /// and makes incoming messages auto-play hands-free.
    func tune(to channel: Channel) {
        if Demo.enabled { tunedChannelId = channel.id; return }
        guard ptt.isAvailable else { errorMessage = "Push-to-talk isn't available on this device. You can still hold the button to talk while the app is open."; return }
        ptt.join(channelId: channel.id, name: channel.name)
    }

    func untune() { ptt.leave() }

    // MARK: Talking

    func pressTalk(in channel: Channel) {
        guard !isTransmitting else { return }
        if ptt.isAvailable && tunedChannelId == channel.id {
            ptt.beginTransmitting()
            return
        }
        // In-app fallback when not tuned in (or PushToTalk is unavailable).
        player.stop()
        do {
            try AudioSessionConfig.activate()
            try recorder.start()
            isTransmitting = true
            fallbackChannelId = channel.id
        } catch {
            errorMessage = "Couldn't use the microphone. Check Settings › Squawk › Microphone."
        }
    }

    func releaseTalk() {
        if let channelId = fallbackChannelId {
            fallbackChannelId = nil
            isTransmitting = false
            let clip = recorder.stop()
            AudioSessionConfig.deactivate()
            if let clip { send(clip, to: channelId) }
            return
        }
        if ptt.isAvailable { ptt.stopTransmitting() }
    }

    var inputLevel: Float { Demo.enabled && isTransmitting ? 0.7 : fallbackChannelId != nil ? recorder.level : ptt.inputLevel }

    private var fallbackChannelId: String?

    private func send(_ clip: VoiceRecorder.Clip, to channelId: String) {
        let messageId = UUID().uuidString
        let pending = PendingUpload(
            id: messageId,
            channelId: channelId,
            durationMs: clip.durationMs,
            waveform: clip.waveform,
            createdAt: Date().timeIntervalSince1970 * 1000,
            error: nil
        )
        store.savePending(pending, copying: clip.file)
        try? FileManager.default.removeItem(at: clip.file)
        reloadLocal()
        uploadPending(pending, retries: 4)
    }

    func retryUpload(_ item: PendingUpload) {
        guard !sendingPendingIds.contains(item.id) else { return }
        store.updatePendingError(item.id, error: nil)
        reloadLocal()
        uploadPending(item, retries: 2)
    }

    func discardPending(_ item: PendingUpload) {
        store.removePending(item.id)
        reloadLocal()
    }

    private func uploadPending(_ item: PendingUpload, retries: Int) {
        guard let api else {
            store.updatePendingError(item.id, error: "Not signed in.")
            reloadLocal()
            return
        }
        let file = store.pendingAudioURL(item.id)
        uploadingCount += 1
        sendingPendingIds.insert(item.id)
        Task {
            defer {
                uploadingCount -= 1
                sendingPendingIds.remove(item.id)
            }
            var lastError: Error?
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
                    reloadLocal()
                    return
                } catch {
                    lastError = error
                    if attempt + 1 < retries {
                        try? await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 1_000_000_000)
                    }
                }
            }
            store.updatePendingError(item.id, error: lastError?.localizedDescription ?? "Upload failed")
            reloadLocal()
        }
    }

    // MARK: Listening

    func play(_ message: VoiceMessage) {
        if playingMessageId == message.id { player.stop(); return }
        Task { await play([message]) }
    }

    func playUnheard(in channelId: String? = nil) {
        let list = unheard.filter { channelId == nil || $0.channelId == channelId }
        Task { await play(list) }
    }

    func stopPlayback() { player.stop() }

    private func play(_ messages: [VoiceMessage]) async {
        guard let api, !messages.isEmpty else { return }
        ptt.stopPlayback()
        var items: [(id: String, url: URL)] = []
        for m in messages {
            do { items.append((m.id, try await store.ensureAudio(for: m.id, api: api))) } catch {
                errorMessage = "Couldn't load a message from \(m.senderName): \(error.localizedDescription)"
            }
        }
        if !items.isEmpty { player.play(items) }
    }

    func markAllHeard(in channelId: String) {
        for m in unheard where m.channelId == channelId { store.markHeard(m.id) }
        reloadLocal()
        Task { try? await api?.markChannelHeard(channelId: channelId) }
    }

    private func didHear(_ id: String) {
        guard store.message(id)?.heard == false else { return }
        store.markHeard(id)
        reloadLocal()
        Task { try? await api?.markHeard(messageId: id) }
    }

    // MARK: Live events

    private func handle(_ event: ServerEvent) {
        switch event.type {
        case "message":
            guard let m = event.message else { return }
            store.upsert([m])
            if !channels.contains(where: { $0.id == m.channelId }) {
                Task { await refresh() }
            }
            reloadLocal()
            if !m.heard {
                Task { await prefetch([m]) }
                // Messages in the tuned channel are played by PushToTalk; others get a gentle tap.
                if m.channelId != tunedChannelId || !ptt.isAvailable {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    if visibleChannelId == m.channelId && AutoPlay.inOpenChannel { Task { await play([m]) } }
                }
            }
        case "heard":
            if let id = event.messageId { store.markHeard(id); reloadLocal() }
        case "channels":
            Task { await refresh() }
        default:
            break
        }
    }

    // MARK: Demo (Debug builds launched with -demo, used for README screenshots)

    private func seedDemo() {
        guard Demo.screen != "onboarding" else { credentials = nil; return }
        credentials = Demo.credentials
        me = Demo.me
        store.wipe()
        store.upsert(Demo.messages)
        channels = Demo.channels
        isConnected = true
        tunedChannelId = Demo.familyId
        reloadLocal()
        switch Demo.screen {
        case "channel":
            openChannelId = Demo.familyId
            // Show the newer states in screenshots: a message mid-playback and one waiting in the outbox.
            playingMessageId = "D3E0D3E0-0000-4000-9000-000000000003"
            playingProgress = 0.45
            store.savePending(PendingUpload(id: "D3E0D3E0-0000-4000-9000-0000000000FF", channelId: Demo.familyId,
                                            durationMs: 5000, waveform: [20, 45, 70, 55, 85, 60, 35, 50, 75, 40, 25, 60, 80, 45, 30, 55, 40, 20],
                                            createdAt: Date().timeIntervalSince1970 * 1000, error: "Offline"),
                              copying: FileManager.default.temporaryDirectory.appendingPathComponent("none.m4a"))
            reloadLocal()
        case "talking": openChannelId = Demo.momId; isTransmitting = true
        default: break
        }
    }

    // MARK: Helpers

    private func run(_ work: @escaping () async throws -> Void) async {
        do { try await work() } catch { errorMessage = error.localizedDescription }
    }

    private func runReturning<T>(_ work: @escaping () async throws -> T?) async -> T? {
        do { return try await work() } catch { errorMessage = error.localizedDescription; return nil }
    }
}

enum AutoPlay {
    /// When the conversation is open on screen, new messages play immediately (like the original Walkie-Talkie).
    static var inOpenChannel: Bool {
        get { UserDefaults.standard.object(forKey: "autoPlayOpen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoPlayOpen") }
    }
}

// MARK: - PushToTalk callbacks

extension AppModel: PTTControllerDelegate {
    func pttJoined(channelId: String) {
        tunedChannelId = channelId
        UserDefaults.standard.set(channelId, forKey: "tunedChannelId")
        Task { await registerDevice() }
    }

    func pttLeft(channelId: String) {
        guard tunedChannelId == channelId else { return }
        tunedChannelId = nil
        pttToken = nil
        UserDefaults.standard.removeObject(forKey: "tunedChannelId")
        Task { await registerDevice(clearPTT: true) }
    }

    func pttReceivedToken(_ token: String) {
        pttToken = token
        pendingClearPTT = false
        Task { await registerDevice() }
    }

    func pttTransmissionChanged(_ transmitting: Bool) {
        isTransmitting = transmitting
        if transmitting { player.stop() }
    }

    func pttRecorded(clip: VoiceRecorder.Clip, channelId: String) {
        send(clip, to: channelId)
    }

    func pttIncoming(messageId: String, channelId: String) async -> URL? {
        if credentials == nil { credentials = CredentialStore.load() }
        guard let api else { return nil }
        return try? await store.ensureAudio(for: messageId, api: api)
    }

    func pttFallbackNotification(messageId: String, channelId: String, senderName: String) {
        let content = UNMutableNotificationContent()
        content.title = senderName
        content.body = "Missed voice message (saved in Unheard)"
        content.sound = .default
        content.userInfo = ["channelId": channelId]
        let req = UNNotificationRequest(identifier: "ptt-fallback-\(messageId)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func pttWillUseAudio() {
        player.stop()
    }

    func pttPlayed(messageId: String) {
        // Make sure the message is in the local store before marking it.
        if store.message(messageId) == nil {
            Task {
                await refresh()
                didHear(messageId)
            }
        } else {
            didHear(messageId)
        }
    }

    func pttError(_ message: String) {
        // Unavailability at launch is expected on the simulator; only surface errors once signed in.
        if credentials != nil && !message.hasPrefix("Push-to-talk unavailable") { errorMessage = message }
    }
}
