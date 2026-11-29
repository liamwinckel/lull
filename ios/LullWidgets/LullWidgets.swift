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
    // a mix of big, slow blobs and small, quicker ones; their paths cross, so they meet, melt together
    // and pull apart again (diameter as a fraction of the space, seconds per rise and fall, lane across)
    private static let cast: [(d: Double, period: Double, lane: Double)] = [
        (0.36, 52, -0.10), (0.14, 23, 0.06), (0.30, 44, 0.12), (0.12, 19, -0.04),
        (0.26, 38, -0.16), (0.16, 27, 0.16), (0.13, 21, 0.0),
    ]
    static func blobs(at t: Double, count: Int) -> [Blob] {
        (0..<min(count, cast.count)).map { i in
            let c = cast[i], fi = Double(i), ph = fi * 1.9
            let a = 2 * .pi * t / c.period + ph
            // mostly a steady glide (triangle wave) with a little sine for softness
            let rise = 0.75 * (2 / Double.pi * asin(sin(a))) + 0.25 * sin(a)
            let y = 0.5 - 0.41 * rise
            let x = 0.5 + c.lane + 0.09 * sin(2 * .pi * t / (c.period * 1.6) + ph * 2)
            let d = c.d * (1 + 0.08 * sin(2 * .pi * t / 13 + ph))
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

/// The lava itself: crisp, glossy blobs that glide continuously. Widgets can only animate simple things
/// like position, so each blob is a crisp vector circle that glides from frame to frame (every glide runs
/// straight into the next, so the motion never stops). Overlapping blobs read as one melted mass.
struct LavaField: View {
    static func balls(_ bl: [LavaMotion.Blob], w: CGFloat, h: CGFloat, u: CGFloat, scale: CGFloat, topPool: Bool) -> [Metaballs.Ball] {
        var out: [Metaballs.Ball] = []
        for b in bl { out.append(.init(x: b.x * w, y: b.y * h, r: b.d * u * 0.62 * scale)) }
        // only wandering blobs: no fixed pools along the top or bottom
        return out
    }
    struct Bubble { let id: Int; let x: CGFloat; let y: CGFloat; let r: CGFloat }
    /// A handful of small bubbles, each rising at its own pace with a gentle side-to-side wobble.
    static func bubbles(at t: Double, w: CGFloat, h: CGFloat, u: CGFloat) -> [Bubble] {
        let cast: [(period: Double, x: Double, r: Double)] = [(17, 0.18, 0.022), (23, 0.72, 0.016), (13, 0.42, 0.012),
                                                              (29, 0.88, 0.026), (19, 0.6, 0.014), (26, 0.3, 0.018)]
        return cast.enumerated().map { i, c in
            let pos = t / c.period + Double(i) * 0.37
            let trip = Int(pos.rounded(.down)), f = pos - Double(trip)        // 0 at the bottom … 1 past the top
            let y = 1.06 - f * 1.14
            let x = c.x + 0.025 * sin(t * 2 * .pi / 5.5 + Double(i) * 2.1)
            return Bubble(id: i * 100_000 + trip, x: CGFloat(x) * w, y: CGFloat(y) * h, r: max(1.2, CGFloat(c.r) * u))
        }
    }
    struct Neck { var x: CGFloat; var y: CGFloat; var len: CGFloat; var thick: CGFloat; var angle: Double }
    /// Where two blobs touch, a filler blob sits in the crease between them so they read as one melted
    /// shape (a smooth waist, no crack). It only exists while they're touching and grows or shrinks
    /// quickly, so nothing lingers as a ghostly limb. Round, so it can't spin or flip as it glides.
    static func necks(_ b: [Metaballs.Ball], wandering: Int) -> [Neck] {
        var out: [Neck] = []
        for i in 0..<wandering {
            for j in (i + 1)..<b.count {
                let p = b[i], q = b[j], dx = q.x - p.x, dy = q.y - p.y, d = max(0.001, (dx * dx + dy * dy).squareRoot())
                let rmin = min(p.r, q.r), gap = d - (p.r + q.r)
                // full size while overlapping, gone by the time there's a small gap between them
                let f = max(0, min(1, (0.12 * rmin - gap) / (0.35 * rmin)))
                // the crease: where the two surfaces meet along the line between their centres
                let k = (p.r + gap / 2) / d
                out.append(Neck(x: p.x + dx * k, y: p.y + dy * k, len: 0, thick: rmin * 0.95 * CGFloat(f), angle: 0))
            }
        }
        return out
    }
    let p: LullShared.Palette
    let t: Double
    var glow = true
    var count = 7          // how many blobs are wandering
    var scale: CGFloat = 1 // blob size
    var topPool = true
    var liquid = true      // false: the blobs float on the glass background, no liquid behind them
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height, u = min(w, h * 0.55)
            let hot = Color(hex: p.hot), cool = Color(hex: p.cool)
            let bl = LavaMotion.blobs(at: t, count: count)
            let balls = Self.balls(bl, w: w, h: h, u: u, scale: scale, topPool: topPool)
            let necks = Self.necks(balls, wandering: bl.count)
            let wax = ZStack {
                ForEach(0..<balls.count, id: \.self) { i in
                    Circle().frame(width: balls[i].r * 2, height: balls[i].r * 2).position(x: balls[i].x, y: balls[i].y)
                }
                // the necks between blobs that are touching or just pulling apart (always present, so they glide)
                ForEach(0..<necks.count, id: \.self) { i in
                    Circle().frame(width: necks[i].thick, height: necks[i].thick)
                        .position(x: necks[i].x, y: necks[i].y)
                }
            }
            ZStack {
                if liquid { LinearGradient(colors: [Color(hex: p.liqTop), Color(hex: p.liqBot)], startPoint: .top, endPoint: .bottom) }
                // the liquid itself drifts like in the app: the bulb's warm light at the bottom sways and breathes,
                // and a faint wash of colour wanders slowly through the liquid (the blobs themselves don't glow)
                if liquid {
                    let sway = sin(t * 2 * .pi / 34), drift = sin(t * 2 * .pi / 57 + 1.3), lift = cos(t * 2 * .pi / 41)
                    Ellipse().fill(RadialGradient(colors: [hot.opacity(0.34), hot.opacity(0.1), hot.opacity(0)], center: .center, startRadius: 0, endRadius: w * 0.62))
                        .frame(width: w * 1.5, height: h * 0.9)
                        .position(x: w * (0.5 + 0.22 * sway), y: h * (1.02 - 0.06 * lift))
                        .opacity(0.8 + 0.2 * lift)
                    Ellipse().fill(RadialGradient(colors: [cool.opacity(0.2), cool.opacity(0)], center: .center, startRadius: 0, endRadius: w * 0.5))
                        .frame(width: w * 1.2, height: h * 0.8)
                        .position(x: w * (0.5 - 0.3 * drift), y: h * (0.42 + 0.14 * sway))
                }
                ZStack {
                    LinearGradient(colors: [cool, hot], startPoint: .top, endPoint: .bottom)
                    LinearGradient(colors: [.white.opacity(0.16), .clear, .black.opacity(0.26)], startPoint: .top, endPoint: .bottom)
                    // a glossy highlight riding on each blob
                    ForEach(0..<bl.count, id: \.self) { i in
                        let d = balls[i].r * 2
                        Ellipse().fill(RadialGradient(colors: [.white.opacity(0.5), .white.opacity(0)], center: .center, startRadius: 0, endRadius: d * 0.24))
                            .frame(width: d * 0.52, height: d * 0.36)
                            .position(x: balls[i].x - d * 0.13, y: balls[i].y - d * 0.19)
                    }
                }
                .mask(wax)
                // little bubbles drifting up through the liquid. Each trip is its own view, so when one leaves
                // the top a fresh one starts below the bottom (nothing ever slides back down)
                ForEach(Self.bubbles(at: t, w: w, h: h, u: u), id: \.id) { b in
                    Circle().strokeBorder(.white.opacity(0.4), lineWidth: 0.7)
                        .background(Circle().fill(RadialGradient(colors: [.white.opacity(0.35), .white.opacity(0.04)], center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: b.r)))
                        .frame(width: b.r * 2, height: b.r * 2)
                        .position(x: b.x, y: b.y)
                        .transition(.identity)
                }
            }
            .animation(.linear(duration: LavaProvider.step), value: t)   // each glide runs straight into the next
        }
    }
}

// MARK: - drawing a little lava lamp

/// Polished chrome: dark edges, a bright band and a soft second sheen, like a turned metal cylinder.
let chrome = LinearGradient(stops: [
    .init(color: Color(white: 0.09), location: 0), .init(color: Color(white: 0.36), location: 0.12),
    .init(color: Color(white: 0.9), location: 0.26), .init(color: Color(white: 0.42), location: 0.38),
    .init(color: Color(white: 0.16), location: 0.62), .init(color: Color(white: 0.55), location: 0.82),
    .init(color: Color(white: 0.12), location: 1),
], startPoint: .leading, endPoint: .trailing)

/// One metal part of the lamp, with real-feeling finish: chrome, top light and bottom shade, a narrow
/// specular streak, the lava's warm reflection along one edge, and a crisp dark outline.
struct MetalPart<S: Shape>: View {
    let shape: S
    let hot: Color
    var body: some View {
        ZStack {
            shape.fill(chrome)
            shape.fill(LinearGradient(colors: [.white.opacity(0.22), .clear, .black.opacity(0.35)], startPoint: .top, endPoint: .bottom))
            shape.fill(LinearGradient(stops: [.init(color: .clear, location: 0.2), .init(color: .white.opacity(0.55), location: 0.27),
                                              .init(color: .clear, location: 0.33), .init(color: .clear, location: 0.78),
                                              .init(color: hot.opacity(0.35), location: 0.92), .init(color: .clear, location: 1)],
                                      startPoint: .leading, endPoint: .trailing))
            shape.stroke(.black.opacity(0.55), lineWidth: 0.6)
        }
    }
}

/// A gently flared base (curved sides, like the classic lamp).
struct Flare: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path(); let top = r.width * 0.56, inset = (r.width - top) / 2
        p.move(to: CGPoint(x: r.minX + inset, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX - inset, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.maxY), control: CGPoint(x: r.maxX - inset * 0.9, y: r.minY + r.height * 0.7))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX + inset, y: r.minY), control: CGPoint(x: r.minX + inset * 0.9, y: r.minY + r.height * 0.7))
        p.closeSubpath(); return p
    }
}

struct MiniLamp: View {
    let p: LullShared.Palette
    let t: Double
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let hot = Color(hex: p.hot), cool = Color(hex: p.cool)
            let lw = min(w, h * 0.42)            // the lamp keeps its proportions in any widget shape
            let glass = Trapezoid(topRatio: 0.62, flip: true)
            // where the wax is right now (0 top … 1 bottom), so the lamp's light rises and falls with it
            let lift = LavaMotion.blobs(at: t, count: 5).map(\.y).reduce(0, +) / 5
            ZStack {
                // the lamp's light on whatever is behind it
                Ellipse().fill(RadialGradient(colors: [hot.opacity(0.3), hot.opacity(0)], center: .center, startRadius: 0, endRadius: lw))
                    .frame(width: lw * 2.2, height: h * 0.9).offset(y: h * (lift - 0.5) * 0.5)
                    .animation(.linear(duration: LavaProvider.step), value: t)
                VStack(spacing: 0) {
                    MetalPart(shape: Trapezoid(topRatio: 0.45), hot: hot)
                        .frame(width: lw * 0.42, height: h * 0.14)
                    Capsule().fill(chrome).frame(width: lw * 0.47, height: max(1.5, h * 0.012))     // a polished rim
                        .overlay(Capsule().fill(.white.opacity(0.35)).frame(height: 0.6).offset(y: -0.4))
                    // the glass: lava, a warm glow from the bulb, and reflections on the curved surface
                    ZStack {
                        LavaField(p: p, t: t, glow: false, count: 5)
                        RadialGradient(colors: [hot.opacity(0.45), .clear], center: .bottom, startRadius: 0, endRadius: lw * 0.6)
                        LinearGradient(stops: [.init(color: .white.opacity(0.0), location: 0.08), .init(color: .white.opacity(0.32), location: 0.17),
                                               .init(color: .white.opacity(0.0), location: 0.3), .init(color: .white.opacity(0.0), location: 0.8),
                                               .init(color: .white.opacity(0.12), location: 0.88), .init(color: .white.opacity(0.0), location: 0.95)],
                                       startPoint: .leading, endPoint: .trailing)
                        glass.stroke(LinearGradient(colors: [.white.opacity(0.45), cool.opacity(0.15), .white.opacity(0.25)], startPoint: .leading, endPoint: .trailing), lineWidth: 0.8)
                    }
                    .clipShape(glass)
                    .frame(width: lw * 0.68, height: h * 0.52)
                    Capsule().fill(chrome).frame(width: lw * 0.74, height: max(1.5, h * 0.014))
                        .overlay(Capsule().fill(hot.opacity(0.5)).frame(height: 0.8).offset(y: -0.5))    // lava light on the rim
                    MetalPart(shape: Flare(), hot: hot)
                        .frame(width: lw * 0.78, height: h * 0.21)
                }
                .shadow(color: .black.opacity(0.45), radius: 3, y: 2)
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
    var premium = true
}

struct LavaProvider: AppIntentTimelineProvider {
    static let step: TimeInterval = 2, frames = 300     // a new frame every 2 s, for 10 minutes, then iOS refreshes it
    func placeholder(in context: Context) -> LavaEntry { LavaEntry(date: .now, palette: .init(), style: .lava, buttons: false) }
    func snapshot(for c: LampWidgetIntent, in context: Context) async -> LavaEntry {
        LavaEntry(date: .now, palette: LullShared.palette, style: c.style, buttons: c.buttons)
    }
    func timeline(for c: LampWidgetIntent, in context: Context) async -> Timeline<LavaEntry> {
        let now = Date(), p = LullShared.palette
        // without Premium the lava rests (one still frame) with an invitation to unlock it
        guard LullShared.premium else {
            return Timeline(entries: [LavaEntry(date: now, palette: p, style: c.style, buttons: c.buttons, premium: false)], policy: .never)
        }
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
                .overlay(alignment: .bottom) { if !entry.premium { LockedBadge(hot: Color(hex: entry.palette.hot)) } }
                .containerBackground(for: .widget) {
                    if entry.style == .lamp {
                        // behind the lamp: the lava itself, blurred and dimmed, shifting as it moves (as in the app)
                        ZStack {
                            Color.black
                            LavaField(p: entry.palette, t: entry.date.timeIntervalSince1970, count: 7, scale: 1.0, topPool: false)
                                .scaleEffect(1.18).blur(radius: 16).brightness(-0.12).saturation(1.2).opacity(0.75)
                        }
                    } else {
                        LinearGradient(colors: [Color(hex: entry.palette.liqTop), .black], startPoint: .top, endPoint: .bottom)
                    }
                }
                .widgetURL(URL(string: entry.premium ? "lull://open" : "lull://premium"))
        }
        .configurationDisplayName("Lava lamp")
        .description("Slowly moving lava in your lamp's colours. Long-press and choose Edit Widget for full screen or lamp.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
        .containerBackgroundRemovable(true)   // iOS may drop the background (StandBy, Clear Home Screens)
    }
}

/// Shown on the lava widget without Premium: the lava holds still, with a gentle way to unlock it.
struct LockedBadge: View {
    let hot: Color
    var body: some View {
        Label("Unlock live lava", systemImage: "lock.fill")
            .font(.caption2.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.black.opacity(0.45), in: Capsule())
            .overlay(Capsule().stroke(hot.opacity(0.6), lineWidth: 0.8))
            .padding(.bottom, 10)
    }
}

struct LampWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.showsWidgetContainerBackground) private var showsBackground
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: LavaEntry
    private var t: Double { entry.date.timeIntervalSince1970 }
    var body: some View {
        let showButtons = entry.buttons && family != .systemSmall
        ZStack(alignment: .bottomLeading) {
            if entry.style == .lava {
                // with the Home Screen set to Clear or Tinted, iOS supplies the glass: show just the lava on it
                LavaField(p: entry.palette, t: t, count: 7, scale: 0.85, topPool: false, liquid: showsBackground && renderingMode == .fullColor)
                    .widgetAccentable()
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

/// Idea A, "Meniscus", reworked: the island's black behaves like the liquid and the lava like the solid.
/// Each side is filled with lava; soft waves of black roll in along its top and bottom edges and swell in
/// from the camera side, so the lava's outline keeps warping. Every wave is a fill iOS animates by itself
/// (smooth, with nothing to update in between), and changes from the app are applied without any fade.
struct IslandSide: View {
    let st: SessionActivityAttributes.ContentState
    let cameraOnRight: Bool
    /// a speck's place: scattered differently every cycle and on each side, some just out of frame
    static func speck(_ i: Int, seed: Double, right: Bool) -> (x: CGFloat, y: CGFloat, size: CGFloat) {
        func r(_ k: Double) -> CGFloat { let v = sin(seed * 12.9898 + Double(i) * 78.233 + k * 37.719 + (right ? 4.1 : 0)) * 43758.5453; return CGFloat(v - v.rounded(.down)) }
        return (x: -0.15 + 1.3 * r(1), y: 0.12 + 0.76 * r(2), size: 0.07 + 0.12 * r(3))
    }
    var body: some View {
        let hot = Color(hex: st.hot), cool = Color(hex: st.cool)
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let inner: CGFloat = cameraOnRight ? w : 0, into: CGFloat = cameraOnRight ? -1 : 1
            ZStack {
                LinearGradient(colors: [cool, hot], startPoint: cameraOnRight ? .leading : .trailing, endPoint: cameraOnRight ? .trailing : .leading)
                LinearGradient(colors: [.white.opacity(0.28), .clear, .black.opacity(0.2)], startPoint: .top, endPoint: .bottom)
                // a wave of black rolling along the top edge, from the outer end toward the camera
                LavaBreath(st: st, towardLeft: !cameraOnRight, thickness: h / 6, color: .black)
                    .frame(width: w * 1.1).position(x: w / 2, y: h * 0.06)
                    .blur(radius: h * 0.13)
                // and one along the bottom edge, rolling the other way
                LavaBreath(st: st, towardLeft: cameraOnRight, thickness: h / 6, opposite: true, color: .black)
                    .frame(width: w * 1.1).position(x: w / 2, y: h * 0.94)
                    .blur(radius: h * 0.13)
                // the black at the camera swelling into the lava and easing back
                LavaBreath(st: st, towardLeft: cameraOnRight, thickness: h / 4, color: .black)
                    .frame(width: w * 0.55).position(x: inner + into * w * 0.275, y: h * 0.5)
                    .blur(radius: h * 0.15)
                // specks of black drifting through the lava, in and out of frame (different on each side,
                // reshuffled every few seconds and glided to their new places)
                ZStack {
                    ForEach(0..<5, id: \.self) { i in
                        let pt = Self.speck(i, seed: st.cycleStart.timeIntervalSince1970, right: !cameraOnRight)
                        Circle().fill(.black).frame(width: h * pt.size, height: h * pt.size)
                            .position(x: w * pt.x, y: h * pt.y).blur(radius: h * 0.02)
                    }
                }
                .animation(.easeInOut(duration: 2), value: st.cycleStart)
                // a steady soft edge where the lava meets the black middle
                LinearGradient(colors: [.black, .black.opacity(0)], startPoint: cameraOnRight ? .trailing : .leading, endPoint: cameraOnRight ? .leading : .trailing)
                    .frame(width: w * 0.22).position(x: inner + into * w * 0.11, y: h / 2)
            }
            .transaction { $0.animation = nil }     // updates swap in instantly: no fades between states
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
