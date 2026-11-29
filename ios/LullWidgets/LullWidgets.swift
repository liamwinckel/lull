import WidgetKit
import SwiftUI
import ActivityKit
import AppIntents

@main
struct LullWidgetBundle: WidgetBundle {
    var body: some Widget {
        LampWidget()
        QuickCalmWidget()
        SessionLiveActivity()
    }
}

// MARK: - timeline (the lamp's colours, saved by the app)

struct PaletteEntry: TimelineEntry {
    let date: Date
    let palette: LullShared.Palette
}

struct PaletteProvider: TimelineProvider {
    func placeholder(in context: Context) -> PaletteEntry { PaletteEntry(date: .now, palette: .init()) }
    func getSnapshot(in context: Context, completion: @escaping (PaletteEntry) -> Void) {
        completion(PaletteEntry(date: .now, palette: LullShared.palette))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<PaletteEntry>) -> Void) {
        completion(Timeline(entries: [PaletteEntry(date: .now, palette: LullShared.palette)], policy: .never))
    }
}

// MARK: - moving lava
//
// A widget can't run a live animation, so the lamp is given a timeline of frames a few seconds apart.
// Every blob follows its own slow, made-up lava path through time, and each new frame glides the blobs
// to where they've drifted. Result: lava that keeps slowly wandering while the widget is on screen.

/// Where every blob is at a moment in time (positions and sizes as fractions of the space).
enum LavaMotion {
    struct Blob { let x: CGFloat, y: CGFloat, d: CGFloat }
    static func blobs(at t: Double, count: Int) -> [Blob] {
        (0..<count).map { i in
            let fi = Double(i)
            let period = 34 + fi * 7.0                    // seconds for one rise and fall (quicker than before)
            let ph = fi * 1.7
            let a = 2 * .pi * t / period + ph
            // mostly a steady glide (triangle wave) with a little sine for softness, so blobs don't
            // linger at the top and bottom the way a pure sine wave makes them
            let tri = 2 / Double.pi * asin(sin(a))
            let rise = 0.75 * tri + 0.25 * sin(a)
            let y = 0.5 - 0.36 * rise                      // stays between ~15% and ~85% of the height
            let x = 0.5 + (fi.truncatingRemainder(dividingBy: 2) == 0 ? -1 : 1) * (0.08 + 0.05 * fi.truncatingRemainder(dividingBy: 3))
                + 0.1 * sin(2 * .pi * t / (period * 1.7) + ph * 2)
            let d = (0.2 + 0.05 * fi.truncatingRemainder(dividingBy: 3)) * (1 + 0.1 * sin(2 * .pi * t / 17 + ph))
            return Blob(x: x, y: y, d: d)
        }
    }
}

/// The lava itself: soft blobs that melt into each other (and into the pools at the top and bottom).
struct LavaField: View {
    let p: LullShared.Palette
    let t: Double
    var glow = true
    var count = 6          // how many blobs are wandering
    var scale: CGFloat = 1 // blob size
    var topPool = true
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height, u = min(w, h * 0.55)
            let hot = Color(hex: p.hot), cool = Color(hex: p.cool)
            let bl = LavaMotion.blobs(at: t, count: count)
            // white blobs on black, blurred, then contrast pulls them back into sharp, merging shapes
            let goo = ZStack {
                Color.black
                ForEach(0..<bl.count, id: \.self) { i in
                    Circle().fill(.white).frame(width: bl[i].d * u * 1.6 * scale, height: bl[i].d * u * 1.6 * scale)
                        .position(x: bl[i].x * w, y: bl[i].y * h)
                }
                Ellipse().fill(.white).frame(width: w * 0.95 * scale, height: u * 0.45 * scale).position(x: w * 0.5, y: h + u * 0.08)   // the pool at the bottom
                if topPool { Ellipse().fill(.white).frame(width: w * 0.6, height: u * 0.22).position(x: w * 0.5, y: -u * 0.06) }   // a little at the top
            }
            .drawingGroup()          // render the blobs at full screen resolution before softening them
            .blur(radius: u * 0.07)
            .contrast(7)             // gentler threshold: smooth, anti-aliased edges instead of jagged ones
            .luminanceToAlpha()
            ZStack {
                LinearGradient(colors: [Color(hex: p.liqTop), Color(hex: p.liqBot)], startPoint: .top, endPoint: .bottom)
                if glow {
                    LinearGradient(colors: [cool, hot], startPoint: .top, endPoint: .bottom)
                        .mask(goo).blur(radius: u * 0.12).opacity(0.55)
                }
                LinearGradient(colors: [cool, hot], startPoint: .top, endPoint: .bottom)
                    .overlay(RadialGradient(colors: [.white.opacity(0.35), .clear], center: .init(x: 0.35, y: 0.3), startRadius: 0, endRadius: u * 0.5))
                    .mask(goo)
            }
            .animation(.linear(duration: LavaProvider.step), value: t)   // each glide runs straight into the next, so the motion doesn't stop and start
        }
    }
}

// MARK: - drawing a little lava lamp

struct MiniLamp: View {
    let p: LullShared.Palette
    let t: Double
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let hot = Color(hex: p.hot)
            let lw = min(w, h * 0.42)            // the lamp keeps its proportions in any widget shape
            ZStack {
                // glow behind the lamp
                Circle().fill(hot.opacity(0.35)).frame(width: lw * 1.6).blur(radius: lw * 0.35).offset(y: h * 0.06)
                VStack(spacing: 0) {
                    // cap
                    Trapezoid(topRatio: 0.45).fill(LinearGradient(colors: [.gray.opacity(0.9), .white.opacity(0.8), .gray.opacity(0.6)], startPoint: .leading, endPoint: .trailing))
                        .frame(width: lw * 0.42, height: h * 0.14)
                    // glass with moving lava
                    ZStack {
                        LavaField(p: p, t: t, glow: false, count: 5)
                        Trapezoid(topRatio: 0.62, flip: true).stroke(.white.opacity(0.18), lineWidth: 1)
                    }
                    .clipShape(Trapezoid(topRatio: 0.62, flip: true))
                    .frame(width: lw * 0.68, height: h * 0.52)
                    // base
                    Trapezoid(topRatio: 0.6).fill(LinearGradient(colors: [.gray.opacity(0.7), .white.opacity(0.85), .gray.opacity(0.5)], startPoint: .leading, endPoint: .trailing))
                        .frame(width: lw * 0.74, height: h * 0.22)
                }
            }
            .frame(width: w, height: h)
        }
    }
}

/// A trapezoid; `topRatio` is the top width relative to the bottom (or the reverse when flipped).
struct Trapezoid: Shape {
    var topRatio: CGFloat
    var flip = false
    func path(in r: CGRect) -> Path {
        var p = Path()
        let narrow = r.width * topRatio, inset = (r.width - narrow) / 2
        p.move(to: CGPoint(x: r.minX + inset, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX - inset, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath(); return p
    }
}

// MARK: - Home Screen / StandBy lamp (choose the look with Edit Widget)

enum LampStyle: String, AppEnum {
    case lava, lamp
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Style"
    static var caseDisplayRepresentations: [LampStyle: DisplayRepresentation] = [
        .lava: "Full screen lava",
        .lamp: "Lamp",
    ]
}

struct LampWidgetIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Lava lamp"
    static var description = IntentDescription("Choose how the lamp looks.")
    @Parameter(title: "Style", default: .lava) var style: LampStyle
    @Parameter(title: "Session buttons", default: false) var buttons: Bool
}

struct LavaEntry: TimelineEntry {
    let date: Date
    let palette: LullShared.Palette
    let style: LampStyle
    let buttons: Bool
}

struct LavaProvider: AppIntentTimelineProvider {
    static let step: TimeInterval = 2, frames = 300     // a new frame every 2 s, for 10 minutes, then iOS refreshes it
    func placeholder(in context: Context) -> LavaEntry { LavaEntry(date: .now, palette: .init(), style: .lava, buttons: false) }
    func snapshot(for c: LampWidgetIntent, in context: Context) async -> LavaEntry {
        LavaEntry(date: .now, palette: LullShared.palette, style: c.style, buttons: c.buttons)
    }
    func timeline(for c: LampWidgetIntent, in context: Context) async -> Timeline<LavaEntry> {
        let now = Date(), p = LullShared.palette
        let entries = (0..<Self.frames).map {
            LavaEntry(date: now.addingTimeInterval(Double($0) * Self.step), palette: p, style: c.style, buttons: c.buttons)
        }
        return Timeline(entries: entries, policy: .atEnd)
    }
}

struct LampWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "LullLamp", intent: LampWidgetIntent.self, provider: LavaProvider()) { entry in
            LampWidgetView(entry: entry)
                .containerBackground(for: .widget) {
                    LinearGradient(colors: [Color(hex: entry.palette.liqTop), .black], startPoint: .top, endPoint: .bottom)
                }
                .widgetURL(URL(string: "lull://open"))
        }
        .configurationDisplayName("Lava lamp")
        .description("Slowly moving lava in your lamp's colours. Long-press and choose Edit Widget for full screen or lamp.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

struct LampWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: LavaEntry
    private var t: Double { entry.date.timeIntervalSince1970 }
    var body: some View {
        let showButtons = entry.buttons && family != .systemSmall
        ZStack(alignment: .bottomLeading) {
            if entry.style == .lava {
                LavaField(p: entry.palette, t: t, count: 4, scale: 0.8, topPool: false)   // calmer: fewer, smaller blobs
                if showButtons { buttons(vertical: false).padding(12) }
            } else if showButtons && family == .systemMedium {
                HStack(spacing: 14) {
                    MiniLamp(p: entry.palette, t: t).frame(width: 100)
                    buttons(vertical: true)
                    Spacer(minLength: 0)
                }.padding(12)
            } else {
                VStack(spacing: 10) {
                    MiniLamp(p: entry.palette, t: t)
                    if showButtons { buttons(vertical: false) }
                }.padding(family == .systemSmall ? 10 : 16)
            }
        }
    }
    @ViewBuilder private func buttons(vertical: Bool) -> some View {
        let hot = Color(hex: entry.palette.hot)
        let a = Link(destination: URL(string: "lull://session/sos")!) {
            Label("Quick calm", systemImage: "wind").font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(hot.opacity(0.45), in: Capsule()).foregroundStyle(.white)
        }
        let b = Link(destination: URL(string: "lull://session/sleep")!) {
            Label("Drift to sleep", systemImage: "moon.zzz").font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.black.opacity(0.35), in: Capsule()).foregroundStyle(.white)
        }
        if vertical { VStack(alignment: .leading, spacing: 8) { a; b } } else { HStack(spacing: 8) { a; b } }
    }
}

// MARK: - Lock Screen "Quick calm"

struct QuickCalmWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "LullQuickCalm", provider: PaletteProvider()) { entry in
            QuickCalmView(entry: entry)
                .containerBackground(for: .widget) { Color.clear }
                .widgetURL(URL(string: "lull://session/sos"))
        }
        .configurationDisplayName("Quick calm")
        .description("One tap to a two-minute breathing session.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}

struct QuickCalmView: View {
    @Environment(\.widgetFamily) private var family
    let entry: PaletteEntry
    var body: some View {
        if family == .accessoryCircular {
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "drop.fill").font(.title3)
            }
        } else {
            HStack {
                Image(systemName: "drop.fill")
                VStack(alignment: .leading) {
                    Text("Quick calm").font(.headline)
                    Text("2 min · breathe with the lamp").font(.caption)
                }
            }
        }
    }
}

// MARK: - Live Activity (Lock Screen + Dynamic Island)

struct SessionLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SessionActivityAttributes.self) { ctx in
            HStack(spacing: 14) {
                Circle()
                    .fill(RadialGradient(colors: [Color(hex: ctx.state.hot), Color(hex: ctx.state.cool)], center: .init(x: 0.4, y: 0.35), startRadius: 0, endRadius: 22))
                    .frame(width: 36, height: 36)
                    .shadow(color: Color(hex: ctx.state.hot).opacity(0.7), radius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ctx.attributes.sessionName).font(.headline)
                    Text("Breathe with the lamp").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(timerInterval: Date.now...max(ctx.state.endDate, Date.now), countsDown: true)
                    .font(.title3.monospacedDigit()).frame(width: 64)
            }
            .padding()
            .activityBackgroundTint(Color.black.opacity(0.6))
        } dynamicIsland: { ctx in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Circle().fill(Color(hex: ctx.state.hot)).frame(width: 28, height: 28)
                }
                DynamicIslandExpandedRegion(.center) { Text(ctx.attributes.sessionName).font(.headline) }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(timerInterval: Date.now...max(ctx.state.endDate, Date.now), countsDown: true)
                        .monospacedDigit().frame(width: 56)
                }
            } compactLeading: {
                Circle().fill(Color(hex: ctx.state.hot)).frame(width: 14, height: 14)
            } compactTrailing: {
                Text(timerInterval: Date.now...max(ctx.state.endDate, Date.now), countsDown: true)
                    .monospacedDigit().frame(width: 40)
            } minimal: {
                Circle().fill(Color(hex: ctx.state.hot)).frame(width: 12, height: 12)
            }
        }
    }
}
