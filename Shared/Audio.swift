import AVFoundation
import Foundation

enum AudioSessionConfig {
    /// Category used for both talking and listening.
    static func configure() {
        let session = AVAudioSession.sharedInstance()
        #if os(iOS)
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
        #else
        try? session.setCategory(.playAndRecord, mode: .default, options: [])
        #endif
    }

    static func activate() throws {
        configure()
        try AVAudioSession.sharedInstance().setActive(true)
    }

    static func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    static func requestMicrophone() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplication.requestRecordPermission { cont.resume(returning: $0) }
        }
    }
}

/// Records short AAC voice clips.
final class VoiceRecorder: NSObject {
    struct Clip {
        let file: URL
        let durationMs: Int
    }

    private var recorder: AVAudioRecorder?
    private(set) var isRecording = false

    /// Starts recording. The audio session must already be active.
    func start() throws {
        stopAndDiscard()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 22050,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32000,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record(forDuration: 120) else { throw NSError(domain: "Squawk", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't start the microphone."]) }
        self.recorder = recorder
        isRecording = true
    }

    /// Normalised 0...1 input level for UI.
    var level: Float {
        guard let recorder, recorder.isRecording else { return 0 }
        recorder.updateMeters()
        let db = recorder.averagePower(forChannel: 0) // -160...0
        return max(0, min(1, (db + 50) / 50))
    }

    /// Stops and returns the clip, or nil if it was too short to be intentional.
    func stop() -> Clip? {
        guard let recorder else { return nil }
        let duration = recorder.currentTime
        recorder.stop()
        self.recorder = nil
        isRecording = false
        guard duration >= 0.4 else {
            try? FileManager.default.removeItem(at: recorder.url)
            return nil
        }
        return Clip(file: recorder.url, durationMs: Int(duration * 1000))
    }

    func stopAndDiscard() {
        guard let recorder else { return }
        recorder.stop()
        try? FileManager.default.removeItem(at: recorder.url)
        self.recorder = nil
        isRecording = false
    }
}

/// Plays voice messages one after another.
final class VoicePlayer: NSObject, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var queue: [(id: String, url: URL)] = []
    private var manageSession = true
    private(set) var currentId: String?

    /// Called on the main thread when a message finishes playing all the way through.
    var onFinished: ((String) -> Void)?
    /// Called on the main thread whenever the current message changes (nil when idle).
    var onChange: ((String?) -> Void)?

    var isPlaying: Bool { player?.isPlaying ?? false }

    func play(_ items: [(id: String, url: URL)], manageSession: Bool = true) {
        stop(notify: false)
        self.manageSession = manageSession
        queue = items
        if manageSession { try? AudioSessionConfig.activate() }
        next()
    }

    func enqueue(id: String, url: URL) {
        if currentId == nil {
            play([(id, url)], manageSession: manageSession)
        } else if !queue.contains(where: { $0.id == id }) && currentId != id {
            queue.append((id, url))
        }
    }

    func stop(notify: Bool = true) {
        let shouldDeactivate = manageSession && (player != nil || currentId != nil)
        player?.stop()
        player = nil
        queue = []
        currentId = nil
        if shouldDeactivate { AudioSessionConfig.deactivate() }
        if notify { DispatchQueue.main.async { self.onChange?(nil) } }
    }

    private func next() {
        guard !queue.isEmpty else {
            let shouldDeactivate = manageSession
            currentId = nil
            player = nil
            if shouldDeactivate { AudioSessionConfig.deactivate() }
            DispatchQueue.main.async { self.onChange?(nil) }
            return
        }
        let item = queue.removeFirst()
        do {
            let p = try AVAudioPlayer(contentsOf: item.url)
            p.delegate = self
            p.prepareToPlay()
            player = p
            currentId = item.id
            DispatchQueue.main.async { self.onChange?(item.id) }
            if !p.play() { next() }
        } catch {
            next()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = currentId
        DispatchQueue.main.async {
            if flag, let id { self.onFinished?(id) }
            self.next()
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async { self.next() }
    }
}
