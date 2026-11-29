import UIKit
import CoreHaptics

/// Soft taps that match what the lava is doing, played with Core Haptics
/// (precise, and independent of the app's sound). Falls back to simple taps if needed.
@MainActor
final class Haptics {
    static let shared = Haptics()
    private var engine: CHHapticEngine?
    private var running = false, starting = false
    private var waiting: [(Float, Float)] = []
    private let supported = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    private let fallback = UIImpactFeedbackGenerator(style: .light)

    private init() {
        // iOS stops the haptic engine whenever the app steps away; wake it again on return
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Haptics.shared.wake() }
        }
        wake()
    }

    /// Make sure the engine is running. Starts in the background, so it never holds up the app.
    private func wake() {
        guard supported, !running, !starting else { return }
        if engine == nil {
            guard let e = try? CHHapticEngine() else { return }
            e.playsHapticsOnly = true            // haptics only: never touches the app's audio
            e.isAutoShutdownEnabled = false      // we track stops ourselves (auto shutdown could leave it silently off)
            // iOS stopped it (an interruption, the app stepping away...): mark it, and the next tap restarts it
            e.stoppedHandler = { _ in Task { @MainActor in Haptics.shared.running = false } }
            e.resetHandler = { Task { @MainActor in let h = Haptics.shared; h.running = false; h.starting = false; h.wake() } }
            engine = e
        }
        starting = true
        engine?.start { err in
            Task { @MainActor in
                let h = Haptics.shared
                h.starting = false
                h.running = (err == nil)
                if err != nil { h.engine = nil }      // build a fresh one next time
                let q = h.waiting; h.waiting = []
                for (i, s) in q { h.tap(i, s) }
            }
        }
    }

    /// Restart the engine from scratch (after anything that may have quietly stopped it, like a preset
    /// changing the sound). Cheap, and it's what keeps haptics from going silent.
    func refresh() {
        guard supported else { return }
        let old = engine
        engine = nil; running = false; starting = false
        old?.stop(completionHandler: nil)
        wake()                                    // a fresh engine, so nothing about the old one can linger
    }

    /// intensity and sharpness for each kind of moment (0...1)
    private func feel(_ kind: String) -> (Float, Float) {
        switch kind {
        case "light": return (0.75, 0.9)       // a bubble pops: a crisp little tick
        case "soft": return (0.7, 0.15)        // two blobs merge: a soft squish
        case "rigid": return (0.6, 0.55)       // a blob splits under your finger
        case "breathIn": return (0.45, 0.1)    // start of an in-breath
        case "breathOut": return (0.3, 0.05)   // start of an out-breath
        default: return (0.6, 0.5)
        }
    }

    func play(_ kind: String) {
        let (i, s) = feel(kind)
        guard supported else { fallback.impactOccurred(intensity: CGFloat(i)); return }
        if running { tap(i, s) }
        else { if waiting.count < 2 { waiting.append((i, s)) }; wake() }
    }

    private func tap(_ i: Float, _ s: Float) {
        guard let engine, running else { fallback.impactOccurred(intensity: CGFloat(i)); return }
        let ev = CHHapticEvent(eventType: .hapticTransient, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: i),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: s),
        ], relativeTime: 0)
        do {
            let player = try engine.makePlayer(with: CHHapticPattern(events: [ev], parameters: []))
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            // something stopped it: tap the simple way now, and restart the engine for next time
            fallback.impactOccurred(intensity: CGFloat(i))
            running = false; wake()
        }
    }
}
