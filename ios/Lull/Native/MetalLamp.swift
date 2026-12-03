import MetalKit
import UIKit

/// Proof of concept (debug builds only): the lamp drawn natively with Metal, to compare against the WebGL lamp.
/// - full Retina resolution, every frame (the web lamp draws at ~85% and drops lower when busy)
/// - up to 120 fps on ProMotion screens
/// - HDR: glowing wax and the bulb's bloom can go brighter than white
/// It starts from the web lamp's exact look and blobs, then runs its own physics (a Swift port of the web's).
/// Nothing in the web lamp changes; this sits on top and can be closed at any time.
@MainActor
final class MetalLampOverlay: UIView, MTKViewDelegate {
    private let mtk: MTKView
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let sim: LavaSim
    private var look: Look
    private var hdrOn = true
    private var lastT = CACurrentMediaTime(), fpsAcc = 0.0, fpsN = 0
    private let hud = UILabel(), abBtn = UIButton(type: .system), hdrBtn = UIButton(type: .system), closeBtn = UIButton(type: .system)
    private var showingWeb = false
    var onClose: (() -> Void)?
    var onShowWeb: ((Bool) -> Void)?

    struct Look {
        var hot = SIMD3<Float>(1, 0.76, 0.29), cool = SIMD3<Float>(1, 0.3, 0.1)
        var liqTop = SIMD3<Float>(0.07, 0.01, 0.04), liqBot = SIMD3<Float>(0.29, 0.04, 0.07)
        var warm: Float = 0.5, glow: Float = 0.5, vig: Float = 0.5, metal: Float = 0
        var light: Float = 0.5, shadow: Float = 0.5, trans: Float = 0.4, depth: Float = 0, mode: Float = 1, mergeK: Float = 1
    }

    init?(frame: CGRect, payload: [String: Any]) {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let lib = dev.makeDefaultLibrary(),
              let vf = lib.makeFunction(name: "lampVertex"), let ff = lib.makeFunction(name: "lampFragment") else { return nil }
        device = dev; queue = q
        mtk = MTKView(frame: CGRect(origin: .zero, size: frame.size), device: dev)
        mtk.colorPixelFormat = .rgba16Float                     // room for values above 1.0 (HDR)
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = vf; pd.fragmentFunction = ff
        pd.colorAttachments[0].pixelFormat = mtk.colorPixelFormat
        guard let ps = try? dev.makeRenderPipelineState(descriptor: pd) else { return nil }
        pipeline = ps

        func v3(_ k: String, _ d: SIMD3<Float>) -> SIMD3<Float> {
            guard let a = payload[k] as? [NSNumber], a.count >= 3 else { return d }
            return SIMD3(a[0].floatValue, a[1].floatValue, a[2].floatValue)
        }
        func f(_ k: String, _ d: Float) -> Float { (payload[k] as? NSNumber)?.floatValue ?? d }
        var l = Look()
        l.hot = v3("hot", l.hot); l.cool = v3("cool", l.cool); l.liqTop = v3("liqTop", l.liqTop); l.liqBot = v3("liqBot", l.liqBot)
        l.warm = f("warm", 0.5); l.glow = f("glow", 0.5); l.vig = f("vig", 0.5); l.metal = f("metal", 0)
        l.light = f("light", 0.5); l.shadow = f("shadow", 0.5); l.trans = f("trans", 0.4); l.depth = f("depth", 0); l.mode = f("mode", 1)
        let absorb = Double(f("absorb", 0.35))
        l.mergeK = Float(min(max((absorb - 0.02) / 0.3, 0), 1))
        look = l
        sim = LavaSim(W: Double(frame.width), H: Double(frame.height), payload: payload, absorb: absorb)
        super.init(frame: frame)
        backgroundColor = .black

        mtk.delegate = self
        mtk.preferredFramesPerSecond = 120                                    // as fast as the screen allows (120 on ProMotion; MTKView caps it)
        mtk.isOpaque = true
        mtk.autoResizeDrawable = true
        mtk.contentScaleFactor = traitCollection.displayScale                  // every physical pixel
        if let layer = mtk.layer as? CAMetalLayer {
            layer.wantsExtendedDynamicRangeContent = true
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedSRGB)  // same colours as the web lamp, plus room above white
        }
        mtk.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(mtk)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(stir(_:)))
        pan.maximumNumberOfTouches = 1
        mtk.addGestureRecognizer(pan)
        setupHUD()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: HUD

    private func setupHUD() {
        hud.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        hud.textColor = UIColor(white: 1, alpha: 0.85)
        hud.textAlignment = .center
        hud.backgroundColor = UIColor(white: 0, alpha: 0.45)
        hud.layer.cornerRadius = 12; hud.clipsToBounds = true
        func style(_ b: UIButton, _ t: String) {
            b.setTitle(t, for: .normal); b.setTitleColor(.white, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
            b.backgroundColor = UIColor(white: 0, alpha: 0.45)
            b.layer.cornerRadius = 17
        }
        style(abBtn, "Show web lamp"); style(hdrBtn, "HDR on"); style(closeBtn, "Close")
        abBtn.addTarget(self, action: #selector(toggleAB), for: .touchUpInside)
        hdrBtn.addTarget(self, action: #selector(toggleHDR), for: .touchUpInside)
        closeBtn.addTarget(self, action: #selector(close), for: .touchUpInside)
        let row = UIStackView(arrangedSubviews: [abBtn, hdrBtn, closeBtn])
        row.axis = .horizontal; row.spacing = 8; row.distribution = .fillProportionally
        for v in [hud, row] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            hud.centerXAnchor.constraint(equalTo: centerXAnchor),
            hud.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 8),
            hud.heightAnchor.constraint(equalToConstant: 26),
            hud.widthAnchor.constraint(greaterThanOrEqualToConstant: 250),
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -14),
            row.heightAnchor.constraint(equalToConstant: 34),
            abBtn.widthAnchor.constraint(equalToConstant: 140), hdrBtn.widthAnchor.constraint(equalToConstant: 84),
            closeBtn.widthAnchor.constraint(equalToConstant: 76),
        ])
    }

    @objc private func toggleAB() {
        showingWeb.toggle()
        mtk.isHidden = showingWeb
        mtk.isPaused = showingWeb
        backgroundColor = showingWeb ? .clear : .black
        abBtn.setTitle(showingWeb ? "Show Metal lamp" : "Show web lamp", for: .normal)
        hud.text = showingWeb ? "  WebGL lamp (current)  " : hud.text
        onShowWeb?(showingWeb)
    }
    @objc private func toggleHDR() {
        hdrOn.toggle()
        hdrBtn.setTitle(hdrOn ? "HDR on" : "HDR off", for: .normal)
    }
    @objc private func close() {
        mtk.isPaused = true
        onClose?()
        removeFromSuperview()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let v = super.hitTest(point, with: event)
        // while showing the web lamp, touches on empty space go through to it
        if showingWeb, v === self || v === mtk { return nil }
        return v
    }

    @objc private func stir(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: self), v = g.velocity(in: self)
        sim.stir(x: Double(p.x), y: Double(p.y), vx: Double(v.x), vy: Double(v.y))
    }

    // MARK: drawing

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let raw = min(0.1, now - lastT); lastT = now
        sim.frame(raw)
        fpsAcc += raw; fpsN += 1
        if fpsAcc > 0.5 {
            let fps = Double(fpsN) / fpsAcc; fpsAcc = 0; fpsN = 0
            let ds = view.drawableSize, head = window?.screen.currentEDRHeadroom ?? 1
            hud.text = String(format: "  Metal · %.0f fps · %d×%d px · HDR %@  ", fps, Int(ds.width), Int(ds.height),
                              hdrOn ? (head > 1.01 ? String(format: "%.1f×", head) : "n/a") : "off")
        }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }

        let ds = view.drawableSize, S = Double(ds.width) / sim.W
        var blobs = sim.lobes(scale: S)
        if blobs.isEmpty { blobs.append(SIMD4<Float>(-9999, -9999, 1, 0)) }
        let head = Float(window?.screen.currentEDRHeadroom ?? 1)
        let L = look
        var u = LampUniforms(
            a: SIMD4(Float(ds.width), Float(ds.height), Float(sim.t), 0),
            b: SIMD4(L.light, L.shadow, L.depth, L.trans),
            c: SIMD4(L.mode, L.warm, L.glow, L.vig),
            d: SIMD4(L.mergeK, L.metal, hdrOn ? 1 : 0, head),
            e: SIMD4(Float(ds.width) * 0.5, -Float(ds.height) * 0.12, -0.368, 0.93),
            hot: SIMD4(L.hot, 0), cool: SIMD4(L.cool, 0), liqTop: SIMD4(L.liqTop, 0), liqBot: SIMD4(L.liqBot, 0),
            f: SIMD4(Float(blobs.count), 0, 0, 0))
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<LampUniforms>.stride, index: 0)
        blobs.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}

private struct LampUniforms {
    var a, b, c, d, e, hot, cool, liqTop, liqBot, f: SIMD4<Float>
}

/// Swift port of the web lamp's wax physics (full-screen view): the heat cycle, buoyancy, slow wander,
/// soft walls with squash, gentle pressing, and slow melting merges.
final class LavaSim {
    final class Blob {
        var x, y, vx, vy, r, tr, heat, seed: Double
        var noMerge = 0.0
        var into: Blob?               // melting into this blob
        var off: (Double, Double)?
        var mt = 0.0, r0: Double?
        var el: (x: Double, y: Double, a: Double, t: Double)?
        var qx = 0.0, qy = 0.0, qvx = 0.0, qvy = 0.0, wallX = 0, wallY = 0
        var ssx = 0.0, ssy = 0.0
        init(x: Double, y: Double, vx: Double, vy: Double, r: Double, tr: Double, heat: Double, seed: Double) {
            self.x = x; self.y = y; self.vx = vx; self.vy = vy; self.r = r; self.tr = tr; self.heat = heat; self.seed = seed
        }
    }

    let W: Double, H: Double
    private(set) var t: Double
    private var blobs: [Blob] = []
    private let u: Double, g: Double, absorb: Double, speed: Double, wobble: Double
    private var touch: [Int: Double] = [:]
    private var dtS = 1.0 / 60, rdt = 1.0 / 60
    private let NEVER = 0.06
    private let range = (0.06, 0.13)

    init(W: Double, H: Double, payload: [String: Any], absorb: Double) {
        self.W = W; self.H = H; self.absorb = absorb
        u = min(W, H); g = H / 900
        t = (payload["t"] as? NSNumber)?.doubleValue ?? 0
        let sp = (payload["speed"] as? NSNumber)?.doubleValue ?? 0.5
        speed = sp < 0.5 ? 0.1 + sp * 1.8 : 1 + (sp - 0.5) * 4
        wobble = (payload["wobble"] as? NSNumber)?.doubleValue ?? 0.5
        let srcW = (payload["W"] as? NSNumber)?.doubleValue ?? W, srcH = (payload["H"] as? NSNumber)?.doubleValue ?? H
        if let arr = payload["blobs"] as? [[NSNumber]] {
            for a in arr where a.count >= 8 {
                let d = a.map(\.doubleValue)
                blobs.append(Blob(x: d[0] / srcW * W, y: d[1] / srcH * H, vx: d[2], vy: d[3], r: d[4], tr: d[5], heat: d[6], seed: d[7]))
            }
        }
        if blobs.isEmpty {
            let amount = (payload["amount"] as? NSNumber)?.doubleValue ?? 0.5
            let n = max(1, Int((2 + amount * 11).rounded()))
            for _ in 0..<n {
                let r = u * (range.0 + Double.random(in: 0...1) * (range.1 - range.0))
                blobs.append(Blob(x: W / 2 + (Double.random(in: 0...1) - 0.5) * (W - 2.4 * r), y: H * (0.15 + 0.75 * Double.random(in: 0...1)),
                                  vx: 0, vy: 0, r: r, tr: r, heat: Double.random(in: 0...1), seed: Double.random(in: 0...1000)))
            }
        }
    }

    private func clamp(_ v: Double, _ a: Double, _ b: Double) -> Double { min(max(v, a), b) }
    private func relax(_ rate: Double, _ dt: Double) -> Double { 1 - exp(-rate * dt) }
    private var avgR: Double { (range.0 + range.1) / 2 }
    private var mergeAfter: Double { absorb < NEVER ? .infinity : 0.1 + 22 * pow(1 - (absorb - NEVER) / (1 - NEVER), 3) }
    private var mergeCap: Double { absorb > 0.9 ? .infinity : u * range.1 * (1.6 + 4 * absorb * absorb) }

    func frame(_ raw: Double) {
        dtS += (min(raw, 0.05) - dtS) * (raw > dtS ? 0.25 : 0.5)
        let dt = dtS * speed
        t += dt; rdt = dt
        if dt > 0.025 { let n = Int(ceil(dt / 0.02)); for _ in 0..<n { step(dt / Double(n)) } } else { step(dt) }
    }

    func stir(x: Double, y: Double, vx: Double, vy: Double) {
        for b in blobs where b.into == nil {
            let d = hypot(b.x - x, b.y - y), reach = b.r * 2.2
            if d < reach {
                let w = (1 - d / reach) * 0.08
                b.vx += (vx * 0.6 - b.vx) * w; b.vy += (vy * 0.6 - b.vy) * w
            }
        }
    }

    private func step(_ dt: Double) {
        let kw = 10.0, cx = W / 2, hwAll = W / 2
        for b in blobs {
            if var tg = b.into {
                var hops = 0
                while let n = tg.into, hops < 8 { tg = n; hops += 1 }
                if !blobs.contains(where: { $0 === tg }) {
                    b.into = nil; b.off = nil; b.mt = 0; b.r0 = nil; b.tr = max(b.r, 0.5); b.noMerge = 1; continue
                }
                if tg !== b.into { b.off = (b.x - tg.x, b.y - tg.y); b.into = tg }
                let before = b.r * b.r
                b.mt += dt
                if b.off == nil { b.off = (b.x - tg.x, b.y - tg.y) }
                let ramp = min(1, b.mt / 1.2), settle = exp(-dt * (0.16 + 0.9 * absorb * absorb) * ramp * ramp)
                var off = b.off!; off.0 *= settle; off.1 *= settle
                let e = min(1, b.mt / 0.7), ee = e * e * (3 - 2 * e)
                var rx = tg.x + off.0, ry = tg.y + off.1
                let m = b.r * 0.95, hl = max(0, hwAll - m)
                let cxr = clamp(rx, cx - hl, cx + hl), cyr = clamp(ry, m, H - m)
                off.0 += cxr - rx; off.1 += cyr - ry; rx = cxr; ry = cyr
                b.off = off
                let fx = b.x + b.vx * dt, fy = b.y + b.vy * dt
                b.x = fx + (rx - fx) * ee; b.y = fy + (ry - fy) * ee
                b.vx += (tg.vx - b.vx) * relax(2, dt); b.vy += (tg.vy - b.vy) * relax(2, dt)
                b.r = max(0, b.r * exp(-dt * (0.22 + 0.9 * absorb * absorb) * ramp) - u * (0.002 + 0.006 * absorb) * dt * ramp)
                if b.r < 0.6, tg.into == nil {
                    let ol = max(hypot(off.0, off.1), 1), amt = 0.5 * sqrt((b.r0 ?? 10) / max(tg.tr, 1))
                    tg.el = (x: off.0 / ol, y: off.1 / ol, a: tg.el?.a ?? 0, t: min(0.3, (tg.el?.t ?? 0) + amt))
                }
                if tg.into == nil {
                    let moved = max(0, before - b.r * b.r), share = moved / max(1, tg.tr * tg.tr + moved)
                    tg.heat += (b.heat - tg.heat) * share * 0.6
                    tg.tr = sqrt(tg.tr * tg.tr + moved)
                }
                b.heat += (tg.heat - b.heat) * relax(0.5, dt)
                continue
            }
            b.r += (b.tr - b.r) * min(1, dt * 1.2)
            b.noMerge = max(0, b.noMerge - dt)
            if var el = b.el {
                el.a += (el.t - el.a) * relax(0.8, dt); el.t *= exp(-dt / 9)
                b.el = (el.a < 0.005 && el.t < 0.005) ? nil : el
            }
            // the classic lava-lamp cycle: heat at the bottom, rise, cool at the top, sink
            let yn = b.y / H, rate = clamp((u * avgR) / b.r, 0.5, 1.6)
            if yn > 0.78 { b.heat += (yn - 0.78) * 1.6 * rate * dt }
            else if yn < 0.28 { b.heat -= (0.28 - yn) * 1.4 * rate * dt }
            else { b.heat -= 0.025 * dt }
            b.heat = clamp(b.heat, 0, 1)
            b.vy += -(b.heat - 0.5) * 2 * 30 * g * dt
            b.vx += sin(t * 0.23 + b.seed) * 9 * (W / 400) * dt
            b.vy += cos(t * 0.17 + b.seed * 1.3) * 4 * g * dt

            let m = b.r * 1.08
            let L = cx - hwAll + m, R = cx + hwAll - m, T = m, Bt = H - m
            let inX = b.x < L ? -1 : b.x > R ? 1 : 0, inY = b.y < T ? -1 : b.y > Bt ? 1 : 0
            if inX != 0 && b.wallX == 0 { let vin = abs(b.vx) * (Int(copysign(1, b.vx)) == inX ? 1 : 0); squashKick(b, Double(inX), 0, vin) }
            if inY != 0 && b.wallY == 0 { let vin = abs(b.vy) * (Int(copysign(1, b.vy)) == inY ? 1 : 0); squashKick(b, 0, Double(inY), vin) }
            b.wallX = inX; b.wallY = inY
            if L > R { b.vx += (cx - b.x) * kw * dt }
            else { if b.x < L { b.vx += (L - b.x) * kw * dt }; if b.x > R { b.vx -= (b.x - R) * kw * dt } }
            if b.y < T { b.vy += (T - b.y) * kw * dt; b.heat -= 0.2 * dt }
            if b.y > Bt { b.vy -= (b.y - Bt) * kw * dt; b.heat += 0.12 * dt }
            b.heat = clamp(b.heat, 0, 1)

            let damp = exp(-0.9 * dt); b.vx *= damp; b.vy *= damp
            let sp = hypot(b.vx, b.vy), cap = 700 * g
            if sp > cap { b.vx *= cap / sp; b.vy *= cap / sp }
            b.x += b.vx * dt; b.y += b.vy * dt

            let hr = b.r * 0.95, hl = max(0, hwAll - hr), ek = relax(6, dt)
            if b.x < cx - hl { b.x += (cx - hl - b.x) * ek; if b.vx < 0 { b.vx *= 1 - ek } }
            if b.x > cx + hl { b.x += (cx + hl - b.x) * ek; if b.vx > 0 { b.vx *= 1 - ek } }
            if b.y < hr { b.y += (hr - b.y) * ek; if b.vy < 0 { b.vy *= 1 - ek } }
            if b.y > H - hr { b.y += (H - hr - b.y) * ek; if b.vy > 0 { b.vy *= 1 - ek } }
            let hh = b.r * 0.6, hl2 = max(0, hwAll - hh)
            b.x = clamp(b.x, cx - hl2, cx + hl2); b.y = clamp(b.y, hh, H - hh)
            squashStep(b, dt, cx)
        }

        // touching: slow melting merges (Merging slider) and a soft press otherwise
        let live = blobs.filter { $0.into == nil }
        for i in 0..<live.count {
            let a = live[i]; if a.into != nil { continue }
            for j in (i + 1)..<max(i + 1, live.count) {
                let c = live[j]; if c.into != nil || a.into != nil { continue }
                let key = Int((a.seed + c.seed) * 1000)
                let dx = c.x - a.x, dy = c.y - a.y, d = hypot(dx, dy)
                let reach = (a.r + c.r) * 0.92
                if absorb >= NEVER, d < reach, a.noMerge <= 0, c.noMerge <= 0, hypot(a.tr, c.tr) < mergeCap {
                    let rel = hypot(c.vx - a.vx, c.vy - a.vy), w = 1 - 0.8 * (1 - absorb) * min(1, rel / (160 * g))
                    let ma0 = a.r * a.r, mc0 = c.r * c.r
                    let mvx = (a.vx * ma0 + c.vx * mc0) / (ma0 + mc0), mvy = (a.vy * ma0 + c.vy * mc0) / (ma0 + mc0), kv = relax(1.2, dt)
                    a.vx += (mvx - a.vx) * kv; a.vy += (mvy - a.vy) * kv; c.vx += (mvx - c.vx) * kv; c.vy += (mvy - c.vy) * kv
                    let tt = (touch[key] ?? 0) + dt * w; touch[key] = tt
                    if tt >= mergeAfter {
                        let (big, sm) = a.tr >= c.tr ? (a, c) : (c, a)
                        sm.into = big; touch[key] = nil
                        continue
                    }
                } else { touch[key] = nil }
                let dd = max(d, 0.01), rr = (a.r + c.r) * 0.88
                if dd >= rr { continue }
                let nx = dx / dd, ny = dy / dd, ma = a.r * a.r, mc = c.r * c.r, wa = mc / (ma + mc)
                let ready = clamp((touch[key] ?? 0) / max(mergeAfter, 0.001), 0, 1)
                let firm = 0.6 * (1 - ready), over = (rr - dd) / rr
                let f = over * over * 900 * g * firm * dt
                let vn = (c.vx - a.vx) * nx + (c.vy - a.vy) * ny, dmp = vn < 0 ? -vn * relax(1.2, dt) * firm * min(1, over * 4) : 0
                a.vx -= nx * (f + dmp) * wa; a.vy -= ny * (f + dmp) * wa; c.vx += nx * (f + dmp) * (1 - wa); c.vy += ny * (f + dmp) * (1 - wa)
            }
        }
        blobs.removeAll { $0.into != nil && $0.r < 0.4 }
    }

    private func squashKick(_ b: Blob, _ nx: Double, _ ny: Double, _ speed: Double) {
        if speed < 8 * g { return }
        let k = min(1.4, speed / (130 * g))
        b.qvx += nx * k; b.qvy += ny * k
    }
    private func squashStep(_ b: Blob, _ dt: Double, _ cx: Double) {
        let R = b.r, hw = W / 2
        let walls: [(Double, Double, Double)] = [((b.x - (cx - hw)) / R, -1, 0), (((cx + hw) - b.x) / R, 1, 0), (b.y / R, 0, -1), ((H - b.y) / R, 0, 1)]
        var tx = 0.0, ty = 0.0
        for (gp, nx, ny) in walls { let a = clamp((1.1 - gp) * 1.4, 0, 0.32); tx += nx * a; ty += ny * a }
        let tl = hypot(tx, ty); if tl > 0.32 { tx *= 0.32 / tl; ty *= 0.32 / tl }
        b.qvx += (28 * (tx - b.qx) - 10.6 * b.qvx) * dt; b.qvy += (28 * (ty - b.qy) - 10.6 * b.qvy) * dt
        b.qx += b.qvx * dt; b.qy += b.qvy * dt
        let ql = hypot(b.qx, b.qy); if ql > 0.4 { b.qx *= 0.4 / ql; b.qy *= 0.4 / ql }
    }

    /// Each blob drawn as 3 drifting lobes, exactly as the web lamp does (pixels, origin bottom-left).
    func lobes(scale S: Double) -> [SIMD4<Float>] {
        var out: [SIMD4<Float>] = []
        out.reserveCapacity(80)
        let order = blobs.filter { $0.into == nil } + blobs.filter { $0.into != nil }
        for b in order {
            var hv = clamp(b.heat, 0, 0.999)
            var flag = 0.0
            if let tg = b.into {
                if b.r0 == nil { b.r0 = max(b.r, 0.01) }
                let depth = b.off.map { clamp(hypot($0.0, $0.1) / max(tg.r * 0.7, 1), 0, 1) } ?? 1
                hv += 2 * (63 * (1 - clamp(b.r / b.r0!, 0, 1) * depth)).rounded()
                flag = 256
            }
            let sp = hypot(b.vx, b.vy), stv = min(0.3, sp / (60 * g) * 0.16)
            var sx = (sp > 0.1 ? b.vx / sp : 0) * stv, sy = (sp > 0.1 ? b.vy / sp : 0) * stv
            if let el = b.el { sx += el.x * el.a; sy += el.y * el.a }
            let kk = relax(2.5, rdt); b.ssx += (sx - b.ssx) * kk; b.ssy += (sy - b.ssy) * kk
            sx = b.ssx; sy = b.ssy
            let st = min(0.42, hypot(sx, sy)), ux = st > 0.001 ? sx / st : 0, uy = st > 0.001 ? sy / st : 1
            for i in 0..<3 where out.count < 80 {
                let wb = pow(wobble, 1.4) * 2.64, s = b.seed, fi = Double(i)
                let ang = s + fi * 2.094 + 0.6 * wb * sin(t * 0.045 + s * 0.7 + fi)
                let dist = b.r * (0.21 * (0.55 + 0.45 * wb) + 0.12 * wb * sin(t * (0.09 + 0.025 * fi) + s * (fi + 1.3)))
                var ox = cos(ang) * dist, oy = sin(ang) * dist
                let al = ox * ux + oy * uy, pe = -ox * uy + oy * ux, al2 = al * (1 + st), pe2 = pe / (1 + st * 0.5)
                ox = al2 * ux - pe2 * uy; oy = al2 * uy + pe2 * ux
                var lr = b.r * (0.74 + 0.05 * (1 - wb)) * (1 + 0.08 * wb * sin(t * 0.12 + s * 2.1 + fi * 1.7))
                let sq = hypot(b.qx, b.qy)
                if sq > 0.004 {
                    let nx = b.qx / sq, ny = b.qy / sq, tx = -ny, ty = nx
                    let on = ox * nx + oy * ny, ot = ox * tx + oy * ty
                    let on2 = on * (1 - sq) + b.r * 0.24 * sq, ot2 = ot * (1 + 0.9 * sq)
                    ox = on2 * nx + ot2 * tx; oy = on2 * ny + ot2 * ty
                    lr *= 1 - 0.28 * sq
                }
                let w = hv + (flag > 0 ? flag : (i == 0 ? 128 : 0))
                out.append(SIMD4(Float((b.x + ox) * S), Float((H - b.y - oy) * S), Float(lr * S), Float(w)))
            }
        }
        return out
    }
}
