import ActivityKit
import Foundation
import UIKit

/// Lava in the Dynamic Island and on the Lock Screen.
/// It appears when you leave the app while Lull is playing (or during a session), and while the app
/// keeps playing in the background it nudges the lava clock every 2 seconds so the blobs keep flowing.
@MainActor
final class LiveSession {
    static let shared = LiveSession()
    private var activity: Activity<SessionActivityAttributes>?
    private var ticker: Task<Void, Never>?
    private var session: (name: String, end: Date)?
    private var inBackground = false
    private static let cycle: TimeInterval = 6     // one stretch or shrink of the lava (fewer updates: iOS throttles frequent ones)
    private var cycleStart = Date(), growing = true
    var playing = false { didSet { if playing != oldValue { refresh() } } }
    var palette = LullShared.palette { didSet { if palette != oldValue { push() } } }

    private init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { let s = LiveSession.shared; s.inBackground = true; s.refresh() }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { let s = LiveSession.shared; s.inBackground = false; s.refresh() }
        }
    }

    /// End every lava Live Activity right away, including any left over from an earlier run.
    /// `wait` blocks briefly so it finishes before the app is gone (used when the app is quit).
    nonisolated static func endAll(wait: Bool) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            for a in Activity<SessionActivityAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
            done.signal()
        }
        if wait { _ = done.wait(timeout: .now() + 2) }
    }

    func start(name: String, end: Date) { session = (name, end); refresh(force: true) }
    func end() { session = nil; refresh() }

    /// Show it when there's something to show, hide it otherwise.
    private func refresh(force: Bool = false) {
        let want = session != nil || (inBackground && (playing || activity != nil))   // paused stays up, with a play button
        if want {
            if activity == nil || force { request() } else { push() }
            startTicker()
        } else {
            stopTicker(); endNow()
        }
    }

    private func state() -> SessionActivityAttributes.ContentState {
        // paused: the lava rests, stretched out
        let span = playing ? cycleStart...cycleStart.addingTimeInterval(Self.cycle) : Date.distantPast...Date.distantPast.addingTimeInterval(1)
        return .init(endDate: session?.end, hot: palette.hot, cool: palette.cool, liq: palette.liqBot,
              t: Date().timeIntervalSince1970, title: session?.name ?? NowPlaying.shared.scapeName, playing: playing,
              cycleStart: span.lowerBound, cycleEnd: span.upperBound, growing: playing ? growing : true)
    }

    private func request() {
        endNow()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(attributes: SessionActivityAttributes(sessionName: session?.name ?? "Lull"),
                                         content: .init(state: state(), staleDate: nil))
    }
    private func push() {
        guard let a = activity else { return }
        let st = state()
        Task { await a.update(.init(state: st, staleDate: nil)) }
    }
    private func endNow() {
        guard let a = activity else { return }
        activity = nil
        Task { await a.end(nil, dismissalPolicy: .immediate) }
    }

    // the lava only needs to move while it's on screen elsewhere, i.e. while the app is in the background
    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // wait out the rest of this stretch, then turn around (so the motion never breaks)
                let left = self.cycleStart.addingTimeInterval(Self.cycle).timeIntervalSinceNow
                let ticking = self.inBackground && self.playing
                try? await Task.sleep(nanoseconds: UInt64((ticking ? max(0.5, left) : 2) * 1_000_000_000))   // idle: check gently
                if self.inBackground && self.playing {
                    self.growing.toggle(); self.cycleStart = Date(); self.push()
                }
                if let s = self.session, Date() > s.end.addingTimeInterval(5) { self.session = nil; self.refresh() }
            }
        }
    }
    private func stopTicker() { ticker?.cancel(); ticker = nil }
}
