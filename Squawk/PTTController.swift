import AVFoundation
import Foundation
import PushToTalk
import UIKit

/// Callbacks from the PushToTalk system into the app model. All are invoked on the main actor.
@MainActor
protocol PTTControllerDelegate: AnyObject {
    func pttJoined(channelId: String)
    func pttLeft(channelId: String)
    func pttReceivedToken(_ token: String)
    func pttTransmissionChanged(_ isTransmitting: Bool)
    func pttRecorded(clip: VoiceRecorder.Clip, channelId: String)
    func pttIncoming(messageId: String, channelId: String) async -> URL?
    func pttFallbackNotification(messageId: String, channelId: String, senderName: String)
    func pttWillUseAudio()
    func pttPlayed(messageId: String)
    func pttError(_ message: String)
}

/// Wraps Apple's PushToTalk framework: the system talk button, lock-screen UI, and
/// hands-free playback when a PTT push wakes the app.
final class PTTController: NSObject, PTChannelManagerDelegate, PTChannelRestorationDelegate {
    weak var delegate: PTTControllerDelegate?

    private(set) var manager: PTChannelManager?
    private(set) var activeChannelUUID: UUID?
    private let recorder = VoiceRecorder()
    private let player = VoicePlayer()
    private var isTransmitting = false
    private var pendingIncoming: [(messageId: String, channelId: String, senderName: String)] = []
    private var pendingJoin: (uuid: UUID, name: String)?
    private var audioSessionActive = false
    private let lock = NSLock()

    private static let namesKey = "ptt.channelNames"

    var isAvailable: Bool { manager != nil }

    override init() {
        super.init()
        player.onFinished = { [weak self] id in
            guard let self else { return }
            Task { @MainActor in self.delegate?.pttPlayed(messageId: id) }
        }
        player.onChange = { [weak self] id in
            guard let self, id == nil else { return }
            self.finishRemoteParticipant()
        }
    }

    /// Must run early at launch so PTT pushes are delivered to us after a cold start.
    func setUp() async {
        guard manager == nil else { return }
        do {
            let m = try await PTChannelManager.channelManager(delegate: self, restorationDelegate: self)
            manager = m
            activeChannelUUID = m.activeChannelUUID
        } catch {
            // Not available (e.g. simulator, missing entitlement). The app falls back to in-app recording.
            await report("Push-to-talk unavailable: \(error.localizedDescription)")
        }
    }

    // MARK: Commands

    func join(channelId: String, name: String) {
        guard let manager, let uuid = UUID(uuidString: channelId) else { return }
        rememberName(name, for: channelId)
        if let current = activeChannelUUID {
            if current == uuid { return }
            pendingJoin = (uuid, name)
            manager.leaveChannel(channelUUID: current)
            return
        }
        pendingJoin = nil
        manager.requestJoinChannel(channelUUID: uuid, descriptor: PTChannelDescriptor(name: name, image: Self.icon))
    }

    func leave() {
        pendingJoin = nil
        guard let manager, let uuid = activeChannelUUID else { return }
        manager.leaveChannel(channelUUID: uuid)
    }

    func stopPlayback() {
        player.stop(notify: false)
    }

    func updateName(_ name: String, channelId: String) {
        rememberName(name, for: channelId)
        guard let manager, let uuid = activeChannelUUID, uuid.uuidString == channelId else { return }
        Task { try? await manager.setChannelDescriptor(PTChannelDescriptor(name: name, image: Self.icon), channelUUID: uuid) }
    }

    func beginTransmitting() {
        guard let manager, let uuid = activeChannelUUID else { return }
        manager.requestBeginTransmitting(channelUUID: uuid)
    }

    func stopTransmitting() {
        guard let manager, let uuid = activeChannelUUID else { return }
        manager.stopTransmitting(channelUUID: uuid)
    }

    var inputLevel: Float { recorder.level }

    // MARK: PTChannelManagerDelegate

    func channelManager(_ channelManager: PTChannelManager, didJoinChannel channelUUID: UUID, reason: PTChannelJoinReason) {
        activeChannelUUID = channelUUID
        Task { @MainActor in delegate?.pttJoined(channelId: channelUUID.uuidString) }
        Task { try? await channelManager.setTransmissionMode(.halfDuplex, channelUUID: channelUUID) }
    }

    func channelManager(_ channelManager: PTChannelManager, didLeaveChannel channelUUID: UUID, reason: PTChannelLeaveReason) {
        if activeChannelUUID == channelUUID { activeChannelUUID = nil }
        let next = pendingJoin
        pendingJoin = nil
        Task { @MainActor in delegate?.pttLeft(channelId: channelUUID.uuidString) }
        if let next {
            channelManager.requestJoinChannel(channelUUID: next.uuid, descriptor: PTChannelDescriptor(name: next.name, image: Self.icon))
        }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToJoinChannel channelUUID: UUID, error: Error) {
        Task { await report("Couldn't tune in: \(error.localizedDescription)") }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToBeginTransmittingInChannel channelUUID: UUID, error: Error) {
        Task { await report("Couldn't start talking: \(error.localizedDescription)") }
    }

    func channelManager(_ channelManager: PTChannelManager, receivedEphemeralPushToken pushToken: Data) {
        let hex = pushToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in delegate?.pttReceivedToken(hex) }
    }

    func channelManager(_ channelManager: PTChannelManager, channelUUID: UUID, didBeginTransmittingFrom source: PTChannelTransmitRequestSource) {
        isTransmitting = true
        player.stop(notify: false)
        Task { @MainActor in delegate?.pttTransmissionChanged(true) }
        // Recording starts once the system hands us the audio session (didActivate).
        lock.lock(); let active = audioSessionActive; lock.unlock()
        if active { try? recorder.start() }
    }

    func channelManager(_ channelManager: PTChannelManager, channelUUID: UUID, didEndTransmittingFrom source: PTChannelTransmitRequestSource) {
        isTransmitting = false
        let clip = recorder.stop()
        Task { @MainActor in
            delegate?.pttTransmissionChanged(false)
            if let clip { delegate?.pttRecorded(clip: clip, channelId: channelUUID.uuidString) }
        }
    }

    /// Called when a `pushtotalk` APNs push arrives. Must return quickly and synchronously.
    func incomingPushResult(channelManager: PTChannelManager, channelUUID: UUID, pushPayload: [String: Any]) -> PTPushResult {
        guard let messageId = pushPayload["messageId"] as? String else {
            if pushPayload["leave"] as? Bool == true { return .leaveChannel }
            return .activeRemoteParticipant(PTParticipant(name: "Squawk", image: nil))
        }
        let sender = pushPayload["activeSpeaker"] as? String ?? pushPayload["senderName"] as? String ?? "Someone"
        let channelId = pushPayload["channelId"] as? String ?? channelUUID.uuidString
        lock.lock()
        pendingIncoming.append((messageId, channelId, sender))
        let active = audioSessionActive
        lock.unlock()
        if active { playPending() }
        return .activeRemoteParticipant(PTParticipant(name: sender, image: Self.icon))
    }

    func channelManager(_ channelManager: PTChannelManager, didActivate audioSession: AVAudioSession) {
        lock.lock(); audioSessionActive = true; lock.unlock()
        Task { @MainActor in delegate?.pttWillUseAudio() }
        if isTransmitting {
            do { try recorder.start() } catch { Task { await report(error.localizedDescription) } }
        } else {
            playPending()
        }
    }

    func channelManager(_ channelManager: PTChannelManager, didDeactivate audioSession: AVAudioSession) {
        lock.lock(); audioSessionActive = false; lock.unlock()
        if recorder.isRecording, !isTransmitting { recorder.stopAndDiscard() }
    }

    // MARK: PTChannelRestorationDelegate

    func channelDescriptor(restoredChannelUUID channelUUID: UUID) -> PTChannelDescriptor {
        activeChannelUUID = channelUUID
        let names = UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        return PTChannelDescriptor(name: names[channelUUID.uuidString] ?? "Squawk", image: Self.icon)
    }

    // MARK: Helpers

    private func playPending() {
        lock.lock()
        let items = pendingIncoming
        pendingIncoming.removeAll()
        lock.unlock()
        guard !items.isEmpty else { return }
        Task { @MainActor in
            let bgTask = BackgroundTaskGuard()
            bgTask.begin("SquawkPTT")
            defer { bgTask.end() }

            delegate?.pttWillUseAudio()
            for item in items {
                if let url = await delegate?.pttIncoming(messageId: item.messageId, channelId: item.channelId) {
                    // The PTT framework owns the audio session here, so don't activate it ourselves.
                    if player.currentId == nil {
                        player.play([(item.messageId, url)], manageSession: false)
                    } else {
                        player.enqueue(id: item.messageId, url: url)
                    }
                } else if UIApplication.shared.applicationState != .active {
                    delegate?.pttFallbackNotification(messageId: item.messageId, channelId: item.channelId, senderName: item.senderName)
                }
            }
            if player.currentId == nil { finishRemoteParticipant() }
        }
    }

    private func finishRemoteParticipant() {
        guard let manager, let uuid = activeChannelUUID, !isTransmitting else { return }
        lock.lock(); let more = !pendingIncoming.isEmpty; lock.unlock()
        guard !more else { return }
        Task { try? await manager.setActiveRemoteParticipant(nil, channelUUID: uuid) }
    }

    private func rememberName(_ name: String, for channelId: String) {
        var names = UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        names[channelId] = name
        UserDefaults.standard.set(names, forKey: Self.namesKey)
    }

    @MainActor private func report(_ message: String) { delegate?.pttError(message) }

    private static let icon: UIImage? = UIImage(systemName: "antenna.radiowaves.left.and.right")
}

private final class BackgroundTaskGuard: @unchecked Sendable {
    private var id: UIBackgroundTaskIdentifier = .invalid
    private let lock = NSLock()

    @MainActor func begin(_ name: String) {
        let taskId = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
        lock.lock()
        id = taskId
        lock.unlock()
    }

    func end() {
        lock.lock()
        let current = id
        id = .invalid
        lock.unlock()
        guard current != .invalid else { return }
        Task { @MainActor in UIApplication.shared.endBackgroundTask(current) }
    }
}
