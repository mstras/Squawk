import Foundation
import WatchConnectivity

/// Auto-reconnecting WebSocket for live events from the relay.
final class EventSocket: NSObject, URLSessionWebSocketDelegate {
    var onEvent: ((ServerEvent) -> Void)?
    var onConnectionChange: ((Bool) -> Void)?

    private var request: URLRequest?
    private var task: URLSessionWebSocketTask?
    private var session: URLSession!
    private var retryDelay: TimeInterval = 1
    private var reconnectWork: DispatchWorkItem?
    private var wanted = false

    override init() {
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    }

    func connect(to request: URLRequest) {
        if wanted, self.request?.url == request.url, task != nil { return }
        disconnect()
        self.request = request
        wanted = true
        open()
    }

    func resetBackoff() {
        retryDelay = 1
    }

    func disconnect() {
        wanted = false
        reconnectWork?.cancel()
        reconnectWork = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func open() {
        reconnectWork?.cancel()
        reconnectWork = nil
        guard wanted, let request else { return }
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()
        receive(on: task)
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self, task === self.task else { return }
            switch result {
            case .success(.string(let text)):
                if let data = text.data(using: .utf8), let event = try? JSONDecoder().decode(ServerEvent.self, from: data) {
                    self.onEvent?(event)
                }
                self.receive(on: task)
            case .success:
                self.receive(on: task)
            case .failure:
                self.scheduleReconnect()
            }
        }
    }

    private func scheduleReconnect() {
        task = nil
        onConnectionChange?(false)
        guard wanted, reconnectWork == nil else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        let work = DispatchWorkItem { [weak self] in
            self?.reconnectWork = nil
            self?.open()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        retryDelay = 1
        onConnectionChange?(true)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        if webSocketTask === task { scheduleReconnect() }
    }
}

/// Hands the relay credentials to the paired Apple Watch so it can talk to the relay directly.
final class WatchBridge: NSObject, WCSessionDelegate {
    private var pending: Credentials??

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func send(_ credentials: Credentials?) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { pending = .some(credentials); return }
        var context: [String: Any] = ["updated": Date().timeIntervalSince1970]
        if let credentials {
            context["server"] = credentials.serverURL.absoluteString
            context["token"] = credentials.token
        }
        try? session.updateApplicationContext(context)
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if activationState == .activated, let pending {
            self.pending = nil
            DispatchQueue.main.async { self.send(pending) }
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        // Watch asks for credentials on first launch.
        if let c = CredentialStore.load() {
            replyHandler(["server": c.serverURL.absoluteString, "token": c.token])
        } else {
            replyHandler([:])
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}
