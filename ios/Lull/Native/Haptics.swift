import UIKit
import CoreHaptics

/// Soft taps that match what the lava is doing, played with Core Haptics
/// (precise and reliable, and fine alongside the app's sound). Falls back to simple taps if needed.
@MainActor
final class Haptics {
    static let shared = Haptics()
    private var engine: CHHapticEngine?
    private let supported = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    private let fallback = UIImpactFeedbackGenerator(style: .light)

    private init() { start() }

    private func start() {
        guard supported else { return }
        do {
            let e = try CHHapticEngine()
            e.playsHapticsOnly = true                 // haptics only: never touches the app's audio
            e.isAutoShutdownEnabled = true            // sleeps when idle, wakes on the next tap
            e.resetHandler = { [weak self] in Task { @MainActor in self?.engine = nil; self?.start() } }
            e.stoppedHandler = { _ in }
            engine = e
            e.start { _ in }                          // starts in the background; never holds up the app
        } catch { engine = nil }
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
        guard supported else { return }
        if engine == nil { start() }
        guard let engine else { fallback.impactOccurred(intensity: CGFloat(i)); return }
        let ev = CHHapticEvent(eventType: .hapticTransient, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: i),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: s),
        ], relativeTime: 0)
        guard let player = try? engine.makePlayer(with: CHHapticPattern(events: [ev], parameters: [])) else {
            fallback.impactOccurred(intensity: CGFloat(i)); return
        }
        do { try player.start(atTime: CHHapticTimeImmediate) }
        catch {
            // the engine was resting: wake it in the background, then tap
            engine.start { err in if err == nil { try? player.start(atTime: CHHapticTimeImmediate) } }
        }
    }
}
