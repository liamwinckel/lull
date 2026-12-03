import WatchConnectivity

/// Sends the look on screen to Lull on Apple Watch, so the little lamp on your wrist matches.
final class WatchSync: NSObject, WCSessionDelegate {
    static let shared = WatchSync()
    private var pending: [String: Any]?

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }
    func send(name: String, hot: String, cool: String, liqTop: String, liqBot: String) {
        let ctx: [String: Any] = ["theme": ["name": name, "hot": hot, "cool": cool, "liqTop": liqTop, "liqBot": liqBot]]
        guard WCSession.isSupported() else { return }
        let s = WCSession.default
        guard s.activationState == .activated else { pending = ctx; return }
        guard s.isPaired, s.isWatchAppInstalled else { return }
        try? s.updateApplicationContext(ctx)
    }
    func session(_ s: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        if state == .activated, let p = pending, s.isPaired, s.isWatchAppInstalled { pending = nil; try? s.updateApplicationContext(p) }
    }
    func sessionDidBecomeInactive(_ s: WCSession) {}
    func sessionDidDeactivate(_ s: WCSession) { s.activate() }
}
