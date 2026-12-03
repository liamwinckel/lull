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

