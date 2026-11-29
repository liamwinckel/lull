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

/// Lava as true vector outlines (metaballs): each blob adds to a smooth field, and the outline is traced
/// where that field crosses a threshold. Blobs that come close grow real necks and melt together, and
/// because it's a vector path it stays razor-sharp at any size (no blur tricks, nothing pixelated).
struct Metaballs: Shape {
    struct Ball { var x: CGFloat; var y: CGFloat; var r: CGFloat }    // in points
    var balls: [Ball]
    var cell: CGFloat = 3                                               // tracing grid, in points

    func path(in rect: CGRect) -> Path {
        // the grid reaches a little past the edges, with an empty border, so every outline closes
        let pad = cell * 2
        let ox = rect.minX - pad, oy = rect.minY - pad
        let cols = max(2, Int((rect.width + pad * 2) / cell)), rows = max(2, Int((rect.height + pad * 2) / cell))
        let n = cols + 1
        var f = [Float](repeating: 0, count: n * (rows + 1))
        for j in 1..<rows {
            let y = oy + CGFloat(j) * cell
            for i in 1..<cols {
                let x = ox + CGFloat(i) * cell
                var v: CGFloat = 0
                // a compact falloff: blobs only reach for each other when they're close (like real wax)
                for b in balls { let ex = x - b.x, ey = y - b.y, q = (ex * ex + ey * ey) / (2.56 * b.r * b.r); if q < 1 { v += (1 - q) * (1 - q) } }
                f[j * n + i] = Float(v)
            }
        }
        let T: Float = 0.371                       // the outline: a lone blob's edge lands exactly on its radius
        @inline(__always) func val(_ i: Int, _ j: Int) -> Float { f[j * n + i] }
        // where the outline crosses each grid edge (keys: horizontal edges even, vertical odd)
        func point(_ key: Int) -> CGPoint {
            let e = key >> 1, i = e % n, j = e / n
            if key & 1 == 0 {   // horizontal edge from (i,j) to (i+1,j)
                let a = val(i, j), b = val(i + 1, j), t = CGFloat((T - a) / (b - a))
                return CGPoint(x: ox + (CGFloat(i) + t) * cell, y: oy + CGFloat(j) * cell)
            } else {            // vertical edge from (i,j) to (i,j+1)
                let a = val(i, j), b = val(i, j + 1), t = CGFloat((T - a) / (b - a))
                return CGPoint(x: ox + CGFloat(i) * cell, y: oy + (CGFloat(j) + t) * cell)
            }
        }
        // marching squares: one or two outline segments per cell, joined by the edges they share
        var link = [Int: [Int]]()
        for j in 0..<rows {
            for i in 0..<cols {
                let tl = val(i, j) >= T, tr = val(i + 1, j) >= T, br = val(i + 1, j + 1) >= T, bl = val(i, j + 1) >= T
                let c = (tl ? 1 : 0) | (tr ? 2 : 0) | (br ? 4 : 0) | (bl ? 8 : 0)
                if c == 0 || c == 15 { continue }
                let top = (j * n + i) << 1, bottom = ((j + 1) * n + i) << 1, left = ((j * n + i) << 1) | 1, right = ((j * n + i + 1) << 1) | 1
                var segs: [(Int, Int)] = []
                switch c {
                case 1, 14: segs = [(left, top)]
                case 2, 13: segs = [(top, right)]
                case 4, 11: segs = [(right, bottom)]
                case 8, 7: segs = [(bottom, left)]
                case 3, 12: segs = [(left, right)]
                case 6, 9: segs = [(top, bottom)]
                case 5, 10:
                    // a saddle: decide from the middle of the cell whether the two insides join
                    let mid = (val(i, j) + val(i + 1, j) + val(i + 1, j + 1) + val(i, j + 1)) / 4 >= T
                    segs = (c == 5) == mid ? [(top, right), (bottom, left)] : [(left, top), (right, bottom)]
                default: break
                }
                for (a, b) in segs { link[a, default: []].append(b); link[b, default: []].append(a) }
            }
        }
        // walk each loop, then draw it with smooth curves through the midpoints (no corners, no facets)
        var p = Path(), used = Set<Int>()
        for start in link.keys where !used.contains(start) {
            var loop: [CGPoint] = [], prev = -1, cur = start
            repeat {
                used.insert(cur); loop.append(point(cur))
                let nb = link[cur] ?? []
                let next = nb.first(where: { $0 != prev }) ?? -1
                prev = cur; cur = next
            } while cur != -1 && cur != start && !used.contains(cur)
            guard loop.count >= 3 else { continue }
            let m = loop.count
            let mid = { (k: Int) -> CGPoint in let a = loop[k % m], b = loop[(k + 1) % m]; return CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
            p.move(to: mid(0))
            for k in 1...m { p.addQuadCurve(to: mid(k), control: loop[k % m]) }
            p.closeSubpath()
        }
        return p
    }
}

/// The lava itself: crisp, glossy blobs that melt into each other and into the pool at the bottom.
struct LavaField: View {
    static func balls(_ bl: [LavaMotion.Blob], w: CGFloat, h: CGFloat, u: CGFloat, scale: CGFloat, topPool: Bool) -> [Metaballs.Ball] {
        var out: [Metaballs.Ball] = []
        for b in bl { out.append(.init(x: b.x * w, y: b.y * h, r: b.d * u * 0.62 * scale)) }
        // the pool along the bottom (and a little at the top): a row of big, mostly hidden blobs
        for k in 0..<4 { out.append(.init(x: w * (0.12 + 0.25 * CGFloat(k)), y: h + u * 0.16, r: u * 0.3 * scale)) }
        if topPool { for k in 0..<3 { out.append(.init(x: w * (0.25 + 0.25 * CGFloat(k)), y: -u * 0.12, r: u * 0.17)) } }
        return out
    }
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
            let shape = Metaballs(balls: Self.balls(bl, w: w, h: h, u: u, scale: scale, topPool: topPool))
            ZStack {
                LinearGradient(colors: [Color(hex: p.liqTop), Color(hex: p.liqBot)], startPoint: .top, endPoint: .bottom)
                if glow {
                    shape.fill(hot, style: FillStyle(eoFill: true)).blur(radius: u * 0.12).opacity(0.45)
                }
                ZStack {
                    LinearGradient(colors: [cool, hot], startPoint: .top, endPoint: .bottom)
                    // depth: lit from above, darker underneath
                    LinearGradient(colors: [.white.opacity(0.16), .clear, .black.opacity(0.26)], startPoint: .top, endPoint: .bottom)
                    // a glossy highlight riding on each blob
                    ForEach(0..<bl.count, id: \.self) { i in
                        let d = bl[i].d * u * 1.24 * scale
                        Ellipse().fill(RadialGradient(colors: [.white.opacity(0.5), .white.opacity(0)], center: .center, startRadius: 0, endRadius: d * 0.24))
                            .frame(width: d * 0.52, height: d * 0.36)
                            .position(x: bl[i].x * w - d * 0.13, y: bl[i].y * h - d * 0.19)
                    }
                }
                .clipShape(shape, style: FillStyle(eoFill: true, antialiased: true))
                // a fine rim of light around the edge of the wax
                shape.stroke(cool.opacity(0.35), lineWidth: 0.6)
            }
            // each new frame melts into the next (outlines can't glide, so they cross-fade)
            .id(Int(t))
            .transition(.opacity)
            .animation(.easeInOut(duration: 1.6), value: Int(t))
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
//
// The island fills with the lamp's lava. Next to the camera the fill stretches and shrinks, so the
// black around the camera seems to swell and pull back. The stretch is a fill iOS animates by itself,
// so it stays smooth; the app only turns it around every few seconds.

/// The lava's breath: a fill the system animates smoothly by itself across the state's time span
/// (growing or shrinking). `towardLeft` flips it so it can stretch toward the camera from either side.
struct LavaBreath: View {
    let st: SessionActivityAttributes.ContentState
    var towardLeft = false
    var thickness: CGFloat = 1
    var opposite = false          // breathe the other way (one lobe reaches while another pulls back)
    var color: Color? = nil
    var body: some View {
        ProgressView(timerInterval: st.cycleStart...st.cycleEnd, countsDown: opposite ? st.growing : !st.growing,
                     label: { EmptyView() }, currentValueLabel: { EmptyView() })
            .progressViewStyle(.linear)
            .tint(color ?? Color(hex: st.hot))
            .scaleEffect(x: towardLeft ? -1 : 1, y: thickness, anchor: .center)
    }
}

/// Idea A, "Meniscus": one side of the compact island, filled with lava right out to the island's edge.
/// Where it meets the black middle, the black is drawn as soft, sharp-edged lobes (vector metaballs) that
/// reach into the lava and pull back each time the lava breathes, melting from one shape to the next.
struct IslandSide: View {
    let st: SessionActivityAttributes.ContentState
    let cameraOnRight: Bool
    static func lobes(w: CGFloat, h: CGFloat, cameraOnRight: Bool, k: CGFloat, v: CGFloat) -> [Metaballs.Ball] {
        let inner: CGFloat = cameraOnRight ? w : 0, into: CGFloat = cameraOnRight ? -1 : 1
        return [
            .init(x: inner + into * h * 0.05, y: h * 0.5, r: h * 0.5),                                        // the black middle's edge
            .init(x: inner + into * h * (0.55 + 0.3 * k), y: h * (0.3 + 0.08 * v), r: h * (0.2 + 0.08 * k)),     // a lobe reaching in
            .init(x: inner + into * h * (0.5 + 0.3 * (1 - k)), y: h * (0.74 - 0.06 * v), r: h * (0.17 + 0.07 * (1 - k))),
            .init(x: inner + into * h * (1.05 + 0.25 * k), y: h * (0.52 + 0.12 * v), r: h * 0.08),             // a little bubble breaking free
        ]
    }
    var body: some View {
        let hot = Color(hex: st.hot), cool = Color(hex: st.cool)
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            // the black edge keeps one steady shape (swapping shapes meant a fade); all the motion comes
            // from the swells below, which iOS animates continuously
            let k: CGFloat = 0.5, v: CGFloat = 0
            ZStack {
                LinearGradient(colors: [cool, hot], startPoint: cameraOnRight ? .leading : .trailing, endPoint: cameraOnRight ? .trailing : .leading)
                LinearGradient(colors: [.white.opacity(0.28), .clear, .black.opacity(0.2)], startPoint: .top, endPoint: .bottom)
                Metaballs(balls: Self.lobes(w: w, h: h, cameraOnRight: cameraOnRight, k: k, v: v), cell: 1)
                    .fill(.black, style: FillStyle(eoFill: true))
                // the breath: a soft swell of black that reaches into the lava and draws back. iOS animates
                // this one itself, so it keeps moving smoothly between the app's (occasional) updates
                LavaBreath(st: st, towardLeft: cameraOnRight, thickness: h / 4.5, color: .black)
                    .frame(width: w * 0.6)
                    .position(x: (cameraOnRight ? w : 0) + (cameraOnRight ? -1 : 1) * w * 0.3, y: h * 0.5)
                    .blur(radius: h * 0.14)
                // a second, smaller swell lower down that breathes the other way
                LavaBreath(st: st, towardLeft: cameraOnRight, thickness: h / 7, opposite: true, color: .black)
                    .frame(width: w * 0.5)
                    .position(x: (cameraOnRight ? w : 0) + (cameraOnRight ? -1 : 1) * w * 0.25, y: h * 0.76)
                    .blur(radius: h * 0.1)
            }
        }
    }
}

struct SessionLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SessionActivityAttributes.self) { ctx in
            LockScreenLava(st: ctx.state)
                .activityBackgroundTint(Color(hex: ctx.state.liq).opacity(0.9))
        } dynamicIsland: { ctx in
            let st = ctx.state, hot = Color(hex: st.hot), cool = Color(hex: st.cool)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Circle().fill(RadialGradient(colors: [cool, hot], center: .init(x: 0.35, y: 0.3), startRadius: 0, endRadius: 22))
                        .frame(width: 40, height: 40).shadow(color: hot.opacity(0.7), radius: 8)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Button(intent: ToggleSoundIntent()) {
                        Image(systemName: st.playing ? "pause.fill" : "play.fill").font(.title3).foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(hot.opacity(0.35), in: Circle())
                    }.buttonStyle(.plain)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(st.title).font(.headline).foregroundStyle(.white)
                        if let end = st.endDate {
                            Text(timerInterval: Date.now...max(end, Date.now), countsDown: true).font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                        } else {
                            Text("Lull").font(.caption).foregroundStyle(.white.opacity(0.6))
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ZStack {
                        Capsule().fill(LinearGradient(colors: [cool, hot], startPoint: .leading, endPoint: .trailing)).opacity(0.3)
                        LavaBreath(st: st, thickness: 3.5)
                    }
                    .frame(height: 14).padding(.horizontal, 6)
                }
            } compactLeading: {
                IslandSide(st: st, cameraOnRight: true).frame(width: 52).frame(maxHeight: .infinity)
            } compactTrailing: {
                if let end = st.endDate {
                    Text(timerInterval: Date.now...max(end, Date.now), countsDown: true)
                        .monospacedDigit().font(.caption2.weight(.semibold)).foregroundStyle(cool).frame(width: 40)
                } else {
                    IslandSide(st: st, cameraOnRight: false).frame(width: 52).frame(maxHeight: .infinity)
                }
            } minimal: {
                ZStack {
                    Circle().fill(hot).blur(radius: 4).opacity(0.7)
                    Circle().fill(RadialGradient(colors: [cool, hot], center: .init(x: 0.35, y: 0.3), startRadius: 0, endRadius: 12))
                        .overlay(Circle().fill(cool).frame(width: 9, height: 9).offset(x: 6, y: -6))
                }
            }
            .keylineTint(hot)
            .contentMargins(.all, 0, for: .compactLeading)     // let the lava run right to the island's edge
            .contentMargins(.all, 0, for: .compactTrailing)
        }
    }
}

struct LockScreenLava: View {
    let st: SessionActivityAttributes.ContentState
    var body: some View {
        let hot = Color(hex: st.hot), cool = Color(hex: st.cool)
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Circle().fill(RadialGradient(colors: [cool, hot], center: .init(x: 0.35, y: 0.3), startRadius: 0, endRadius: 20))
                    .frame(width: 36, height: 36).shadow(color: hot.opacity(0.7), radius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(st.title).font(.headline).foregroundStyle(.white)
                    if let end = st.endDate {
                        Text(timerInterval: Date.now...max(end, Date.now), countsDown: true).font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
                    } else {
                        Text(st.playing ? "Lull is playing" : "Paused").font(.subheadline).foregroundStyle(.white.opacity(0.7))
                    }
                }
                Spacer()
                Button(intent: ToggleSoundIntent()) {
                    Image(systemName: st.playing ? "pause.fill" : "play.fill").font(.title3).foregroundStyle(.white)
                        .frame(width: 44, height: 44).background(.white.opacity(0.15), in: Circle())
                }.buttonStyle(.plain)
            }
            ZStack {
                Capsule().fill(LinearGradient(colors: [cool, hot], startPoint: .leading, endPoint: .trailing)).opacity(0.3)
                LavaBreath(st: st, thickness: 2.5)
            }.frame(height: 10)
        }
        .padding(16)
    }
}
