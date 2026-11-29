import Foundation
import SwiftUI
#if canImport(AppIntents)
import AppIntents
#endif
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Things both the app and the widgets need to agree on.
enum LullShared {
    static let appGroup = "group.com.liamwinckel.lull"
    static var defaults: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }

    /// The guided sessions (ids match the lamp's sessions in index.html).
    static let sessions: [(id: String, name: String, minutes: Int)] = [
        ("unwind", "Unwind", 8), ("sleep", "Drift to sleep", 15), ("focus", "Focus reset", 5),
        ("sos", "Quick calm", 2), ("morning", "Morning", 6), ("drift", "Underwater", 10),
    ]

    /// The current lava colours, saved by the app so widgets can draw a matching lamp.
    struct Palette: Codable, Equatable {
        var name = "Classic"
        var hot = "#ff6a3d", cool = "#ffb347", liqTop = "#0b0306", liqBot = "#3a0a12"
    }
    /// Lull Premium (trial or subscription): live widgets unlock with it.
    static var premium: Bool {
        get { defaults.bool(forKey: "premium") }
        set { defaults.set(newValue, forKey: "premium") }
    }
    static var palette: Palette {
        get { (defaults.data(forKey: "palette")).flatMap { try? JSONDecoder().decode(Palette.self, from: $0) } ?? Palette() }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "palette") }
    }
}

extension Color {
    /// "#rrggbb" -> Color
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces); if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0; Scanner(string: s).scanHexInt64(&v)
        self.init(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
    }
}

#if canImport(ActivityKit)
/// The Live Activity: lava in the Dynamic Island and on the Lock Screen while Lull plays,
/// with the session timer when a session is running.
struct SessionActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var endDate: Date?          // set during a session (shows a countdown)
        var hot: String
        var cool: String
        var liq: String = "#3a0a12"
        var t: Double = 0           // lava clock: blob positions are worked out from this
        var title: String = "Lull"
        var playing: Bool = true
        // the lava "breath": the system animates a fill across this time span by itself (smooth, no updates
        // needed in between); the app flips direction at the end of each span
        var cycleStart: Date = .now
        var cycleEnd: Date = .now.addingTimeInterval(4)
        var growing: Bool = true
    }
    var sessionName: String
}
#endif

#if canImport(AppIntents)
/// Play / pause from the Lock Screen or the expanded Dynamic Island.
struct ToggleSoundIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Play or pause Lull"
    static var isDiscoverable = false
    func perform() async throws -> some IntentResult {
        await MainActor.run { LullShared.toggleSound?() }
        return .result()
    }
}
extension LullShared {
    /// Set by the app at launch (intents from the Live Activity run inside the app).
    @MainActor static var toggleSound: (() -> Void)?
}
#endif
