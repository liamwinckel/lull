import SwiftUI
import WatchConnectivity

/// Lull on Apple Watch: a little lava lamp on your wrist, in the colours you're using on your iPhone.
/// Turn the Digital Crown to change colours; tap to see which look is on.
@main
struct LullWatchApp: App {
    @StateObject private var sync = WatchThemeSync.shared
    var body: some Scene {
        WindowGroup { WatchLampView().environmentObject(sync) }
    }
}

/// The iPhone sends the look it's showing; the watch follows it until you pick another with the crown.
final class WatchThemeSync: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchThemeSync()
    @Published var phoneTheme: LavaTheme?

    override init() {
        super.init()
        if let d = UserDefaults.standard.dictionary(forKey: "phoneTheme") { phoneTheme = LavaTheme(dict: d) }
        if WCSession.isSupported() { WCSession.default.delegate = self; WCSession.default.activate() }
    }
    private func take(_ ctx: [String: Any]) {
        guard let d = ctx["theme"] as? [String: Any], let t = LavaTheme(dict: d) else { return }
        UserDefaults.standard.set(d, forKey: "phoneTheme")
        DispatchQueue.main.async { self.phoneTheme = t }
    }
    func session(_ s: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        take(s.receivedApplicationContext)
    }
    func session(_ s: WCSession, didReceiveApplicationContext ctx: [String: Any]) { take(ctx) }
}

struct WatchLampView: View {
    @EnvironmentObject private var sync: WatchThemeSync
    @AppStorage("watchTheme") private var pick = -1          // -1: follow the iPhone
    @State private var crown = 0.0
    @State private var showName = false
    @State private var lamp = WatchLamp()

    private var theme: LavaTheme {
        if pick < 0, let t = sync.phoneTheme { return t }
        let n = LavaTheme.all.count
        return LavaTheme.all[((pick < 0 ? 0 : pick) % n + n) % n]
    }

    var body: some View {
        TimelineView(.animation) { tl in
            Canvas { ctx, size in
                lamp.draw(&ctx, size: size, now: tl.date.timeIntervalSinceReferenceDate, theme: theme)
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .bottom) {
            Text(pick < 0 && sync.phoneTheme != nil ? "Like your iPhone" : theme.name)
                .font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.black.opacity(0.35), in: Capsule())
                .padding(.bottom, 6)
                .opacity(showName ? 1 : 0)
        }
        .focusable()
        .digitalCrownRotation($crown, from: -1000, through: 1000, by: 1, sensitivity: .low, isContinuous: true, isHapticFeedbackEnabled: true)
        .onChange(of: crown) { old, new in
            let step = Int(new.rounded()) - Int(old.rounded())
            guard step != 0 else { return }
            pick = max(0, pick) + step
            flash()
        }
        .onTapGesture { flash() }
        .onAppear { flash() }
    }

    private func flash() {
        withAnimation(.easeOut(duration: 0.2)) { showName = true }
        Task { try? await Task.sleep(for: .seconds(2)); withAnimation(.easeIn(duration: 0.6)) { showName = false } }
    }
}

/// The wax physics (shared with the TV app), drawn with SwiftUI: lobes blurred together and cut at a threshold,
/// so blobs merge and split like liquid, coloured from cool at the top to hot at the bottom, over the lit liquid.
final class WatchLamp {
    private var sim: LavaSim?
    private var last = 0.0
    private var cur: LavaTheme?
    private var hot = SIMD3<Float>(1, 0.76, 0.29), cool = SIMD3<Float>(1, 0.3, 0.1)
    private var liqTop = SIMD3<Float>(0.07, 0.01, 0.04), liqBot = SIMD3<Float>(0.29, 0.04, 0.07)

    private func color(_ v: SIMD3<Float>, _ k: Float = 1, _ a: Double = 1) -> Color {
        Color(red: Double(min(1, v.x * k)), green: Double(min(1, v.y * k)), blue: Double(min(1, v.z * k))).opacity(a)
    }

    func draw(_ ctx: inout GraphicsContext, size: CGSize, now: Double, theme: LavaTheme) {
        if sim == nil || abs(sim!.W - size.width) > 1 || abs(sim!.H - size.height) > 1 {
            sim = LavaSim(W: size.width, H: size.height, payload: ["amount": 0.4, "speed": 0.4, "wobble": 0.5], absorb: 0.35)
            last = now
        }
        guard let sim else { return }
        let dt = min(0.1, max(0, now - last)); last = now
        sim.frame(dt)
        let k = Float(cur == nil ? 1 : 1 - exp(-dt * 1.5)); cur = theme
        hot += (theme.hot - hot) * k; cool += (theme.cool - cool) * k
        liqTop += (theme.liqTop - liqTop) * k; liqBot += (theme.liqBot - liqBot) * k

        let rect = CGRect(origin: .zero, size: size)
        // the liquid, lit from a bulb under the glass
        ctx.fill(Path(rect), with: .linearGradient(Gradient(colors: [color(liqTop), color(liqBot)]),
                                                   startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        let bulb = simd_mix(hot, SIMD3<Float>(1, 0.85, 0.6), SIMD3(repeating: 0.25))
        ctx.fill(Path(rect), with: .radialGradient(Gradient(colors: [color(bulb, 1, 0.45), color(bulb, 1, 0)]),
                                                   center: CGPoint(x: size.width / 2, y: size.height * 1.05),
                                                   startRadius: 0, endRadius: size.height * 0.75))

        let lobes = sim.lobes(scale: 1)
        let blur = size.width * 0.05
        // a soft glow of the wax colour around each blob
        ctx.drawLayer { g in
            g.addFilter(.blur(radius: blur * 2.2))
            g.opacity = 0.3
            for l in lobes {
                let r = CGFloat(l.z) * 1.25, x = CGFloat(l.x), y = size.height - CGFloat(l.y)
                g.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)), with: .color(color(simd_mix(cool, hot, SIMD3(repeating: 0.5)))))
            }
        }
        // a slightly bigger, darker copy under the wax: its rounded edge
        ctx.drawLayer { e in
            e.addFilter(.alphaThreshold(min: 0.5, color: color(simd_mix(cool, liqBot, SIMD3(repeating: 0.4)), 0.32)))
            e.addFilter(.blur(radius: blur))
            for l in lobes {
                let r = CGFloat(l.z) * 1.16, x = CGFloat(l.x), y = size.height - CGFloat(l.y) + CGFloat(l.z) * 0.05
                e.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)), with: .color(.white))
            }
        }
        // the wax itself: blurred lobes cut at a threshold melt together, then take a cool-to-hot colour
        ctx.drawLayer { w in
            w.drawLayer { m in
                m.addFilter(.alphaThreshold(min: 0.5, color: .white))
                m.addFilter(.blur(radius: blur))
                for l in lobes {
                    let r = CGFloat(l.z) * 1.12, x = CGFloat(l.x), y = size.height - CGFloat(l.y)
                    m.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)), with: .color(.white))
                }
            }
            w.blendMode = .sourceIn
            w.fill(Path(rect), with: .linearGradient(Gradient(colors: [color(cool, 1.05), color(simd_mix(cool, hot, SIMD3(repeating: 0.6)), 1.1), color(hot, 1.15)]),
                                                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            // a soft sheen up and to the left on each lobe, only on the wax
            w.blendMode = .sourceAtop
            w.drawLayer { h in
                h.addFilter(.blur(radius: blur * 1.1))
                for l in lobes {
                    let r = CGFloat(l.z), x = CGFloat(l.x) - r * 0.28, y = size.height - CGFloat(l.y) - r * 0.32
                    h.fill(Path(ellipseIn: CGRect(x: x - r * 0.42, y: y - r * 0.34, width: r * 0.84, height: r * 0.68)), with: .color(.white.opacity(0.22)))
                }
            }
            // and the light from the bulb below
            w.blendMode = .plusLighter
            w.fill(Path(rect), with: .radialGradient(Gradient(colors: [color(bulb, 1, 0.35), color(bulb, 1, 0)]),
                                                     center: CGPoint(x: size.width / 2, y: size.height), startRadius: 0, endRadius: size.height * 0.6))
        }
    }
}
