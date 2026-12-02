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
        let waveform: [Int]
    }

    private var recorder: AVAudioRecorder?
    private var samples: [Float] = []
    private let sampleLock = NSLock()
    private var sampleTimer: Timer?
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
        sampleLock.lock(); samples = []; sampleLock.unlock()
        isRecording = true
        startSampling()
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
        stopSampling()
        guard let recorder else { return nil }
        let duration = recorder.currentTime
        recorder.stop()
        self.recorder = nil
        isRecording = false
        sampleLock.lock()
        let captured = samples
        samples = []
        sampleLock.unlock()
        guard duration >= 0.4 else {
            try? FileManager.default.removeItem(at: recorder.url)
            return nil
        }
        return Clip(file: recorder.url, durationMs: Int(duration * 1000), waveform: Self.downsample(captured))
    }

    func stopAndDiscard() {
        stopSampling()
        guard let recorder else { return }
        recorder.stop()
        try? FileManager.default.removeItem(at: recorder.url)
        self.recorder = nil
        isRecording = false
        sampleLock.lock(); samples = []; sampleLock.unlock()
    }

    private func startSampling() {
        DispatchQueue.main.async { [weak self] in
            self?.sampleTimer?.invalidate()
            guard let self, self.isRecording else { return }
            let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
                guard let self, self.isRecording else { return }
                let value = self.level
                self.sampleLock.lock()
                self.samples.append(value)
                self.sampleLock.unlock()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.sampleTimer = timer
        }
    }

    private func stopSampling() {
        DispatchQueue.main.async { [weak self] in
            self?.sampleTimer?.invalidate()
            self?.sampleTimer = nil
        }
    }

    static func downsample(_ samples: [Float], count: Int = 18) -> [Int] {
        guard !samples.isEmpty else { return Array(repeating: 35, count: count) }
        return (0..<count).map { idx in
            let start = idx * samples.count / count
            let end = max(start + 1, (idx + 1) * samples.count / count)
            let peak = samples[start..<min(end, samples.count)].max() ?? 0
            return Int((max(0.08, min(1.0, peak)) * 100).rounded())
        }
    }
}

/// Plays voice messages one after another.
final class VoicePlayer: NSObject, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var queue: [(id: String, url: URL)] = []
    private var manageSession = true
    private var progressTimer: Timer?
    private(set) var currentId: String?

    /// Called on the main thread when a message finishes playing all the way through.
    var onFinished: ((String) -> Void)?
    /// Called on the main thread whenever the current message changes (nil when idle).
    var onChange: ((String?) -> Void)?
    /// Called on the main thread with playback progress (0...1) for the current message.
    var onProgress: ((String, Double) -> Void)?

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
        stopProgressTimer()
        let shouldDeactivate = manageSession && (player != nil || currentId != nil)
        player?.stop()
        player = nil
        queue = []
        currentId = nil
        if shouldDeactivate { AudioSessionConfig.deactivate() }
        if notify { DispatchQueue.main.async { self.onChange?(nil) } }
    }

    private func next() {
        stopProgressTimer()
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
            DispatchQueue.main.async {
                self.onChange?(item.id)
                self.onProgress?(item.id, 0)
            }
            if !p.play() {
                next()
            } else {
                startProgressTimer(for: item.id)
            }
        } catch {
            next()
        }
    }

    private func startProgressTimer(for id: String) {
        DispatchQueue.main.async { [weak self] in
            self?.progressTimer?.invalidate()
            guard let self, self.currentId == id else { return }
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                guard let self, let player = self.player, self.currentId == id, player.duration > 0 else { return }
                let ratio = max(0, min(1, player.currentTime / player.duration))
                self.onProgress?(id, ratio)
            }
            RunLoop.main.add(timer, forMode: .common)
            self.progressTimer = timer
        }
    }

    private func stopProgressTimer() {
        DispatchQueue.main.async { [weak self] in
            self?.progressTimer?.invalidate()
            self?.progressTimer = nil
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        stopProgressTimer()
        let id = currentId
        DispatchQueue.main.async {
            if flag, let id {
                self.onProgress?(id, 1)
                self.onFinished?(id)
            }
            self.next()
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        stopProgressTimer()
        DispatchQueue.main.async { self.next() }
    }
}
