import UIKit
import ARKit
import Combine
import RealityKit
import Metal

/// "View in your room": a real 3D lava lamp placed on a table or the floor through the camera.
/// ARKit finds the surfaces and keeps the lamp in place as you move (all on-device, no services).
/// The wax is the same fluid as Lull Lab, simulated in lava_core.c and rebuilt as a 3D surface 30 times a second.
@available(iOS 18.0, *)
final class ARLampViewController: UIViewController {
    /// The lamp to build: its shape (measured from the page's own drawing of the lamp in use), finish, colours and settings.
    struct Look {
        var waxHot = SIMD3<Float>(1.0, 0.69, 0.29), waxCool = SIMD3<Float>(0.82, 0.25, 0.10)
        var liqTop = SIMD3<Float>(0.07, 0.02, 0.04), liqBot = SIMD3<Float>(0.43, 0.10, 0.06)
        // shape, in lamp heights (the whole lamp is 1 tall): (height, radius) rows bottom to top, glass radii bottom to top
        var cap: [SIMD2<Float>] = [], base: [SIMD2<Float>] = [], glassR: [Float] = []
        var glassY0: Float = 0.18, glassY1: Float = 0.84
        var capImg: CGImage?, baseImg: CGImage?
        var liq: [SIMD3<Float>] = []           // the liquid's colour from the bottom of the glass to the top, as the lamp draws it
        var mat = "chrome", capMat = "chrome"
        var light: Float = 0.55, glow: Float = 0.5, metal: Float = 0, depth: Float = 0, wax3: Float = 0, amount: Float = 0.5, speed: Float = 0.5
        init(_ b: [String: Any]) {
            func c(_ k: String) -> SIMD3<Float>? {
                guard let a = b[k] as? [NSNumber], a.count >= 3 else { return nil }
                var v = SIMD3<Float>(a[0].floatValue, a[1].floatValue, a[2].floatValue)
                if v.max() > 1.5 { v /= 255 }
                return v
            }
            func f(_ k: String, _ d: Float) -> Float { (b[k] as? NSNumber)?.floatValue ?? d }
            func img(_ s: Any?) -> CGImage? {
                guard let s = s as? String, let comma = s.firstIndex(of: ","), let d = Data(base64Encoded: String(s[s.index(after: comma)...])),
                      let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(src, 0, nil)
            }
            func rows(_ p: Any?) -> [SIMD2<Float>] {
                guard let p = p as? [String: Any], let r = p["rows"] as? [[NSNumber]] else { return [] }
                return r.compactMap { $0.count >= 2 ? SIMD2($0[0].floatValue, $0[1].floatValue) : nil }.sorted { $0.x < $1.x }
            }
            waxHot = c("waxHot") ?? waxHot; waxCool = c("waxCool") ?? waxCool
            liqTop = c("liqTop") ?? liqTop; liqBot = c("liqBot") ?? liqBot
            light = f("light", light); glow = f("glow", glow); metal = f("metal", metal); depth = f("depth", depth)
            wax3 = f("wax3", wax3); amount = f("amount", amount); speed = f("speed", speed)
            mat = b["mat"] as? String ?? mat; capMat = b["capMat"] as? String ?? mat
            liq = (b["liq"] as? [[NSNumber]] ?? []).compactMap { $0.count >= 3 ? SIMD3($0[0].floatValue, $0[1].floatValue, $0[2].floatValue) : nil }
            if let g = b["glass"] as? [String: Any], let r = g["r"] as? [NSNumber], r.count > 2 {
                glassR = r.map(\.floatValue); glassY0 = (g["y0"] as? NSNumber)?.floatValue ?? glassY0; glassY1 = (g["y1"] as? NSNumber)?.floatValue ?? glassY1
                cap = rows(b["cap"]); base = rows(b["base"])
                capImg = img((b["cap"] as? [String: Any])?["img"]); baseImg = img((b["base"] as? [String: Any])?["img"])
            }
            if glassR.isEmpty {   // no lamp described: the classic lamp
                let gh = glassY1 - glassY0
                glassR = (0...24).map { i in let t = Float(i) / 24; return (0.30 + 0.20 * powf(1 - t, 1.1)) * gh / 2.6 }
                base = [[0, 0.155], [0.01, 0.156], [glassY0 - 0.02, glassR[0] + 0.012], [glassY0, glassR[0] + 0.01]]
                cap = [[glassY1, glassR.last! + 0.008], [glassY1 + 0.01, glassR.last! + 0.008], [1, 0.03]]
            }
        }
    }

    var onClose: (() -> Void)?
    /// runs JavaScript in the lamp's page (touches in the room go back to the lamp)
    var js: ((String) -> Void)?
    /// the one on screen, for the lamp's frames
    static weak var current: ARLampViewController?
    private var feedBusy = false
    private var blobs: [(u: Float, v: Float, p: SIMD3<Float>, r: Float)] = []   // this frame's lobes: the page's place, and where they are in 3D (lamp heights)
    private var room: RoomTexture?                // the camera's picture, for the liquid to look through
    private var roomSub: Cancellable?
    private let look: Look
    private var arView: ARView!
    private let lampRoot = ModelEntity()          // what you move, turn and pinch
    private let body = Entity()                   // the lamp in lamp heights (1 = the whole lamp = TALL metres)
    private var anchor: AnchorEntity?
    private var waxMesh: LowLevelMesh?
    private let hint = UILabel()

    private let TALL: Float = 0.44                // the lamp stands about 44 cm tall
    private let H: Float = 2.6                    // the simulation's glass height (its own units)
    private var simK: Float = 1                   // lamp heights per simulation unit
    private var stepAcc: Float = 0
    // stirring with a finger
    private var moveMode = false                  // off: touches are for the lava; on: drag moves the lamp, twist turns it
    private var moveGestures: [EntityGestureRecognizer] = []
    private let modeBtn = UIButton(type: .system)
    private let sizeSlider = UISlider()
    private let resetBtn = UIButton(type: .system)
    private var warm: AnchorEntity?               // the lamp drawn tiny out of sight at first, so placing it doesn't stall
    private var moving = false
    private lazy var recorder = ARRecorder(arView)
    private weak var shotBtn: UIButton?
    private var recTimer: Timer?
    private var recStart = Date()
    private var stirPan: UIPanGestureRecognizer?
    private var lastStir: SIMD2<Float>?

    // simulation
    private let simQ = DispatchQueue(label: "lull.ar.lava", qos: .userInteractive)
    private var core: OpaquePointer?
    private let maxV = 60000, maxI = 360000
    private var vbuf: [Float] = [], ibuf: [UInt32] = []

    /// preview: no camera (simulator / devices without AR): the lamp on its own, for checking the 3D lamp
    private let preview: Bool
    init(payload: [String: Any], preview: Bool = false) { look = Look(payload); self.preview = preview; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        arView = ARView(frame: view.bounds, cameraMode: preview ? .nonAR : .ar, automaticallyConfigureSession: false)
        arView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(arView)

        if preview {
            arView.environment.background = .color(UIColor(red: 0.06, green: 0.05, blue: 0.06, alpha: 1))
            arView.environment.lighting.intensityExponent = -1.5    // roughly a dim room, like the phone's camera sees
            buildLamp(); buildUI()
            let a = AnchorEntity(world: .zero); a.addChild(lampRoot); arView.scene.addAnchor(a); anchor = a
            let cam = PerspectiveCamera(); cam.camera.fieldOfViewInDegrees = 40
            cam.look(at: [0, 0.2, 0], from: [0, 0.32, 0.9], relativeTo: nil); a.addChild(cam)
            let key = DirectionalLight(); key.light.intensity = 600; key.look(at: .zero, from: [-0.5, 1, 1], relativeTo: nil); a.addChild(key)
            moveGestures = arView.installGestures([.rotation], for: lampRoot); moveGestures.forEach { $0.isEnabled = false }
            arView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
            setHint("Preview without camera (this device can't do AR)")
            startSim(); return
        }
        let coach = ARCoachingOverlayView(frame: view.bounds)
        coach.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        coach.session = arView.session
        coach.goal = .horizontalPlane
        coach.activatesAutomatically = true
        view.addSubview(coach)

        buildLamp()
        buildUI()
        arView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))

        startSim()
    }

    /// The wax comes from the lamp itself (see feed); this only sets up the 3D grid it's built in, in this glass.
    private func startSim() {
        let radii = look.glassR.map { $0 / simK }
        core = radii.withUnsafeBufferPointer { lava_create_shaped(1, H, 7, $0.baseAddress, Int32(radii.count)) }
        vbuf = [Float](repeating: 0, count: maxV * 8); ibuf = [UInt32](repeating: 0, count: maxI)
        ARLampViewController.current = self
    }

    /// One frame of the lamp's wax: its lobes (across, up, radius in lamp heights; heat; blob id) → a 3D surface.
    func feed(_ b: [String: Any]) {
        guard !feedBusy, let a = b["b"] as? [NSNumber], let c = core else { js?("window.__lullARReady && window.__lullARReady()"); return }
        feedBusy = true
        let raw = a.map(\.floatValue), y0 = look.glassY0, y1 = look.glassY1, k = simK, gr = look.glassR
        simQ.async { [weak self] in
            guard let self else { return }
            let n = raw.count / 5
            var balls = [Float](repeating: 0, count: max(n, 1) * 5)
            var placed: [(u: Float, v: Float, p: SIMD3<Float>, r: Float)] = []
            for i in 0..<n {
                let u = raw[i * 5], v = raw[i * 5 + 1], r = raw[i * 5 + 2], ht = raw[i * 5 + 3], id = Int(raw[i * 5 + 4])
                // the lamp is flat: each blob gets its own steady place a little in front of or behind the middle,
                // never further than the glass allows beside it
                let t = max(0, min(1, (v - y0) / max(y1 - y0, 1e-3))), f = t * Float(gr.count - 1), j = min(Int(f), gr.count - 2)
                let wall = gr[j] + (gr[j + 1] - gr[j]) * (f - Float(j))
                let h = Float((id &* 2654435761) & 0xffff) / 65535 - 0.5
                var x = u, z = h * max(0, wall - abs(u) - r * 0.8) * 0.9
                let d = (x * x + z * z).squareRoot(), room = max(0, wall * 0.97 - r)   // keep each blob wholly inside the glass
                if d > room, d > 1e-5 { x *= room / d; z *= room / d }
                placed.append((u, v, SIMD3(x, v, z), r))
                balls[i * 5] = x / k; balls[i * 5 + 1] = (v - y0) / k; balls[i * 5 + 2] = z / k; balls[i * 5 + 3] = r / k; balls[i * 5 + 4] = ht
            }
            var ni: Int32 = 0
            let nv = self.vbuf.withUnsafeMutableBufferPointer { vb in self.ibuf.withUnsafeMutableBufferPointer { ib in balls.withUnsafeBufferPointer { bb in
                lava_mesh_balls(c, bb.baseAddress, Int32(n), vb.baseAddress, Int32(self.maxV), ib.baseAddress, Int32(self.maxI), &ni) } } }
            let v = Array(self.vbuf[0..<Int(nv) * 8]), ix = Array(self.ibuf[0..<Int(ni)])
            DispatchQueue.main.async { self.upload(v, ix); self.blobs = placed; self.feedBusy = false; self.js?("window.__lullARReady && window.__lullARReady()") }   // ready for the next frame
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if preview { return }
        let cfg = ARWorldTrackingConfiguration()
        cfg.planeDetection = [.horizontal]
        cfg.environmentTexturing = .automatic                   // the room shows up in the glass and metal
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            cfg.sceneReconstruction = .mesh                     // LiDAR: real things can pass in front of the lamp
            arView.environment.sceneUnderstanding.options.insert(.occlusion)
        }
        arView.session.run(cfg)
        // draw the lamp once, tiny and out of view, while you look for a table: the GPU gets all its shaders ready,
        // so the moment you place it there's no stall
        if anchor == nil {
            let w = AnchorEntity(.camera); lampRoot.position = [0, 0, -1.5]; lampRoot.scale = SIMD3(repeating: 0.002)
            w.addChild(lampRoot); arView.scene.addAnchor(w); warm = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.endWarm() }
        }
        roomSub = arView.scene.subscribe(to: SceneEvents.Update.self) { [weak self] _ in   // the room behind the liquid, each frame
            guard let self, self.anchor != nil, let room = self.room, let f = self.arView.session.currentFrame else { return }
            room.update(f, viewport: self.arView.bounds.size, orientation: self.view.window?.windowScene?.effectiveGeometry.interfaceOrientation ?? .portrait)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        arView.session.pause()
    }

    deinit {
        if let c = core { simQ.async { lava_destroy(c) } }
    }

    // MARK: lava

    private func upload(_ v: [Float], _ i: [UInt32]) {
        guard let m = waxMesh else { return }
        m.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            v.withUnsafeBytes { src in raw.copyMemory(from: src) }
        }
        m.withUnsafeMutableIndices { raw in
            i.withUnsafeBytes { src in raw.copyMemory(from: src) }
        }
        m.parts.replaceAll([LowLevelMesh.Part(indexOffset: 0, indexCount: i.count, topology: .triangle, materialIndex: 0,
                                              bounds: waxBounds)])
    }
    private var waxBounds: BoundingBox {
        let r = (look.glassR.max() ?? 0.2) / simK + 0.2
        return BoundingBox(min: [-r, -0.2, -r], max: [r, H + 0.2, r])
    }

    // MARK: the lamp

    private func color(_ v: SIMD3<Float>, _ k: Float = 1) -> UIColor {
        UIColor(red: CGFloat(min(1, v.x * k)), green: CGFloat(min(1, v.y * k)), blue: CGFloat(min(1, v.z * k)), alpha: 1)
    }

    /// A surface of revolution from a profile of (radius, height) points, bottom to top.
    private func lathe(_ prof: [SIMD2<Float>], segments: Int = 72, capBottom: Bool = false, capTop: Bool = false, v: ClosedRange<Float>? = nil) -> MeshResource? {
        let vr = v ?? ((prof.map(\.y).min() ?? 0)...(prof.map(\.y).max() ?? 1))
        let vv: (Float) -> Float = { y in (y - vr.lowerBound) / max(vr.upperBound - vr.lowerBound, 1e-4) }
        var pos: [SIMD3<Float>] = [], nrm: [SIMD3<Float>] = [], uv: [SIMD2<Float>] = [], idx: [UInt32] = []
        for k in 0..<(prof.count - 1) {
            let a = prof[k], b = prof[k + 1]
            let t = b - a, l = max(simd_length(t), 1e-5)
            let n2 = SIMD2<Float>(t.y / l, -t.x / l)                  // outward in the profile plane
            let base = UInt32(pos.count)
            for s in 0...segments {
                let th = Float(s) / Float(segments) * 2 * .pi, c = cosf(th), sn = sinf(th)
                for p in [a, b] {
                    pos.append([p.x * c, p.y, p.x * sn]); nrm.append(simd_normalize([n2.x * c, n2.y, n2.x * sn]))
                    uv.append([Float(s) / Float(segments), vv(p.y)])
                }
            }
            for s in 0..<UInt32(segments) {
                let i0 = base + s * 2, i1 = i0 + 1, i2 = i0 + 2, i3 = i0 + 3
                idx += [i0, i1, i2, i2, i1, i3]
            }
        }
        func disk(_ p: SIMD2<Float>, up: Bool) {
            let base = UInt32(pos.count)
            pos.append([0, p.y, 0]); nrm.append([0, up ? 1 : -1, 0]); uv.append([0.5, vv(p.y)])
            for s in 0...segments {
                let th = Float(s) / Float(segments) * 2 * .pi
                pos.append([p.x * cosf(th), p.y, p.x * sinf(th)]); nrm.append([0, up ? 1 : -1, 0]); uv.append([0, vv(p.y)])
            }
            for s in 0..<UInt32(segments) { idx += up ? [base, base + s + 2, base + s + 1] : [base, base + s + 1, base + s + 2] }
        }
        if capBottom, let f = prof.first { disk(f, up: false) }
        if capTop, let l = prof.last { disk(l, up: true) }
        var d = MeshDescriptor(name: "lathe")
        d.positions = MeshBuffers.Positions(pos); d.normals = MeshBuffers.Normals(nrm)
        d.textureCoordinates = MeshBuffers.TextureCoordinates(uv); d.primitives = .triangles(idx)
        return try? MeshResource.generate(from: [d])
    }

    /// metal finishes shine; wood, stone and painted ones don't
    private func finish(_ name: String, _ img: CGImage?, fallback: SIMD3<Float>) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        let dull = ["walnut", "wood", "oak", "teak", "matte", "ceramic", "marble", "stone", "white", "black", "mint", "pastel", "cream", "clay"].contains { name.lowercased().contains($0) }
        if let img, let tex = try? TextureResource.generate(from: img, options: .init(semantic: .color)) {
            m.baseColor = .init(tint: .white, texture: .init(tex))
        } else { m.baseColor = .init(tint: color(fallback)) }
        m.metallic = .init(floatLiteral: dull ? 0.05 : 0.7); m.roughness = .init(floatLiteral: dull ? 0.55 : 0.34)
        m.clearcoat = .init(floatLiteral: dull ? 0.05 : 0.08)
        if let img, let tex = try? TextureResource.generate(from: img, options: .init(semantic: .color)) {   // keeps its own colour in a dim room
            m.emissiveColor = .init(color: .white, texture: .init(tex)); m.emissiveIntensity = dull ? 0.12 : 0.18
        }
        if name.lowercased().contains("neon") { m.emissiveColor = .init(color: color(look.waxHot)); m.emissiveIntensity = 1.2 }
        return m
    }

    /// a round pool of light: the lamp's glow (liquid lit by the bulb, warmed by the wax), fading out from its foot
    private func poolTexture() -> TextureResource? {
        let n = 128
        let lit = look.liq.isEmpty ? look.liqBot * 2 : look.liq[min(4, look.liq.count - 1)]
        var c = simd_mix(lit, simd_mix(look.waxCool, look.waxHot, SIMD3(repeating: 0.5)), SIMD3(repeating: 0.35))
        c /= max(c.max(), 0.05)                                   // its hue at full strength
        let strength = 0.16 + 0.3 * look.light
        var px = [UInt8](repeating: 0, count: n * n * 4)
        for y in 0..<n { for x in 0..<n {
            let dx = (Float(x) + 0.5) / Float(n) * 2 - 1, dy = (Float(y) + 0.5) / Float(n) * 2 - 1
            let r = (dx * dx + dy * dy).squareRoot()
            let a = max(0, 1 - r); let al = min(1, a * a * a * strength * 1.6)
            let i = (y * n + x) * 4
            // premultiplied: RealityKit blends transparent textures that way
            px[i] = UInt8(min(255, c.x * al * 255)); px[i + 1] = UInt8(min(255, c.y * al * 255)); px[i + 2] = UInt8(min(255, c.z * al * 255)); px[i + 3] = UInt8(al * 255)
        } }
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let img = ctx.makeImage() else { return nil }
        return try? TextureResource.generate(from: img, options: .init(semantic: .color))
    }

    /// the liquid's colour down the glass, exactly as the lamp draws it (or its two colours, lit from below)
    private func liquidTexture() -> TextureResource? {
        let cols: [SIMD3<Float>] = !look.liq.isEmpty ? look.liq : (0..<32).map { i in
            let t = Float(i) / 31; return simd_mix(look.liqBot, look.liqTop, SIMD3(repeating: t)) * (1.8 + 1.6 * (1 - t) * (1 - t)) }
        let h = cols.count, cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: 4, height: h, bitsPerComponent: 8, bytesPerRow: 16, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        for (i, c) in cols.enumerated() {                         // drawn bottom-up: CGContext's origin is the bottom
            ctx.setFillColor(color(c).cgColor); ctx.fill(CGRect(x: 0, y: i, width: 4, height: 1))
        }
        guard let img = ctx.makeImage() else { return nil }
        return try? TextureResource.generate(from: img, options: .init(semantic: .color))
    }

    private func buildLamp() {
        body.scale = SIMD3(repeating: TALL)
        lampRoot.addChild(body)
        let y0 = look.glassY0, y1 = look.glassY1, gr = look.glassR
        simK = (y1 - y0) / H
        let glassAt: (Float) -> Float = { t in
            let f = t * Float(gr.count - 1); let i = min(Int(f), gr.count - 2); let k = f - Float(i)
            return gr[i] * (1 - k) + gr[i + 1] * k
        }

        // base and cap: the lamp's own outline, turned into solids, in its own finish
        let baseP = look.base.filter { $0.y > 0.002 || $0.x < 0.01 }.map { SIMD2(max($0.y, 0.004), $0.x) }
        if baseP.count > 1, let m = lathe(baseP, segments: 96, capBottom: true, capTop: true) {
            let e = ModelEntity(mesh: m, materials: [finish(look.mat, look.baseImg, fallback: [0.55, 0.57, 0.6])])
            e.components.set(GroundingShadowComponent(castsShadow: true)); body.addChild(e)
        }
        let capP = look.cap.filter { $0.y > 0.002 }.map { SIMD2(max($0.y, 0.004), $0.x) }
        if capP.count > 1, let m = lathe(capP, segments: 96, capBottom: true, capTop: true) {
            let e = ModelEntity(mesh: m, materials: [finish(look.capMat, look.capImg, fallback: [0.55, 0.57, 0.6])])
            e.components.set(GroundingShadowComponent(castsShadow: true)); body.addChild(e)
        }

        // the light from the bulb, warming the wax from below (Brightness)
        let bulb = PointLight()
        bulb.light.color = color(simd_mix(look.waxHot, SIMD3<Float>(1, 0.85, 0.6), SIMD3(repeating: 0.5)))
        bulb.light.intensity = 350 + 1300 * look.light
        bulb.light.attenuationRadius = 0.6
        bulb.position = [0, y0 + 0.04, 0]
        body.addChild(bulb)

        let sortGroup = ModelSortGroup(depthPass: nil)

        // wax: rebuilt every frame from the simulation, in the glass's own shape
        do {
            var d = LowLevelMesh.Descriptor()
            d.vertexAttributes = [
                LowLevelMesh.Attribute(semantic: .position, format: .float3, offset: 0),
                LowLevelMesh.Attribute(semantic: .normal, format: .float3, offset: 12),
            ]
            d.vertexLayouts = [LowLevelMesh.Layout(bufferIndex: 0, bufferStride: 32)]
            d.vertexCapacity = maxV; d.indexCapacity = maxI; d.indexType = .uint32
            let m = try LowLevelMesh(descriptor: d)
            m.parts.replaceAll([LowLevelMesh.Part(indexOffset: 0, indexCount: 0, topology: .triangle, materialIndex: 0, bounds: waxBounds)])
            waxMesh = m
            var wax = PhysicallyBasedMaterial()
            let mt = look.metal
            let waxMid = simd_mix(look.waxCool, look.waxHot, SIMD3(repeating: 0.4))
            wax.baseColor = .init(tint: color(simd_mix(waxMid, SIMD3<Float>(0.85, 0.86, 0.9), SIMD3(repeating: mt))))
            wax.emissiveColor = .init(color: color(simd_mix(look.waxCool, look.waxHot, SIMD3(repeating: 0.55))))
            wax.emissiveIntensity = (0.75 + 0.5 * look.glow) * (1 - 0.6 * mt)          // Halo: how much it glows
            wax.metallic = .init(floatLiteral: mt); wax.roughness = .init(floatLiteral: 0.3 - 0.22 * mt)
            wax.clearcoat = .init(floatLiteral: 0.12 + 0.45 * max(look.depth, look.wax3)); wax.clearcoatRoughness = 0.15
            wax.faceCulling = .none
            let e = ModelEntity(mesh: try MeshResource(from: m), materials: [wax])
            e.position = [0, y0, 0]; e.scale = SIMD3(repeating: simK)
            e.components.set(ModelSortGroupComponent(group: sortGroup, order: 0))
            body.addChild(e)
        } catch { print("Lull AR: wax mesh unavailable: \(error)") }

        // liquid, shaded from its bottom colour to its top colour
        let fillTop = y0 + (y1 - y0) * 0.95
        let liq: [SIMD2<Float>] = (0...40).map { i in let t = Float(i) / 40 * 0.95; return [max(glassAt(t) - 0.003, 0.004), y0 + (y1 - y0) * t] }
        if let m = lathe(liq, capBottom: false, capTop: true, v: y0...fillTop) {
            let px = view.bounds.size, sc = Float(view.traitCollection.displayScale) * 0.5
            room = RoomTexture(width: max(64, Int(Float(px.width) * sc)), height: max(64, Int(Float(px.height) * sc)))
            let mat: RealityKit.Material
            #if targetEnvironment(simulator)
            let canCustom = false                                  // the simulator can't run RealityKit's custom shaders
            #else
            let canCustom = true
            #endif
            if canCustom, let room, let lib = MTLCreateSystemDefaultDevice()?.makeDefaultLibrary(),
               var cm = try? CustomMaterial(surfaceShader: .init(named: "lullLiquidSurface", in: lib), lightingModel: .lit) {
                // a little translucent: mostly the lamp's own colour, with the room showing softly through, bent by the glass
                if let tex = liquidTexture() { cm.baseColor = .init(tint: .white, texture: .init(tex)) }
                cm.custom.texture = .init(room.texture)
                cm.custom.value = [0.05, 0.4, 0, 0]
                cm.faceCulling = .front                            // only its far side: the wax sits in front of it
                mat = cm
            } else {
                var um = UnlitMaterial(applyPostProcessToneMap: false)
                if let tex = liquidTexture() { um.color = .init(tint: .white, texture: .init(tex)) } else { um.color = .init(tint: color(look.liqBot, 1.4)) }
                um.faceCulling = .front
                mat = um
            }
            let e = ModelEntity(mesh: m, materials: [mat])
            e.components.set(ModelSortGroupComponent(group: sortGroup, order: 1))
            body.addChild(e)
        }
        // glass
        let glassP: [SIMD2<Float>] = (0...48).map { i in let t = Float(i) / 48; return [glassAt(t) + 0.002, y0 + (y1 - y0) * t] }
        if let m = lathe(glassP, segments: 96) {
            var g = PhysicallyBasedMaterial()
            g.baseColor = .init(tint: .white); g.roughness = 0.04; g.metallic = 0.0; g.specular = 0.5
            g.clearcoat = 1.0; g.clearcoatRoughness = 0.02
            g.blending = .transparent(opacity: .init(floatLiteral: 0.05))
            let e = ModelEntity(mesh: m, materials: [g])
            e.components.set(ModelSortGroupComponent(group: sortGroup, order: 2))
            e.components.set(GroundingShadowComponent(castsShadow: true))
            body.addChild(e)
        }

        // the lamp's light on the table: a soft pool in the colour of its liquid and wax, brighter with more Light
        if let pool = poolTexture() {
            var pm = UnlitMaterial(applyPostProcessToneMap: false)
            pm.color = .init(tint: .white, texture: .init(pool))
            pm.blending = .transparent(opacity: .init(floatLiteral: 1))
            let e = ModelEntity(mesh: .generatePlane(width: 1.4, depth: 1.4), materials: [pm])
            e.position = [0, 0.002, 0]
            e.components.set(ModelSortGroupComponent(group: sortGroup, order: -1))
            body.addChild(e)
        }

        // something to grab for moving, turning and pinching (and stirring)
        let wMax = max(look.base.map(\.y).max() ?? 0.15, look.cap.map(\.y).max() ?? 0.1, gr.max() ?? 0.1) * 2 * TALL
        lampRoot.collision = CollisionComponent(shapes: [ShapeResource.generateBox(size: [wMax, TALL, wMax]).offsetBy(translation: [0, TALL / 2, 0])])
    }

    // MARK: stirring

    /// The finger's line of sight in the lamp's own space (lamp heights).
    private func bodyRay(_ pt: CGPoint) -> (o: SIMD3<Float>, d: SIMD3<Float>)? {
        guard anchor != nil, let r = arView.ray(through: pt) else { return nil }
        let o = body.convert(position: r.origin, from: nil), e = body.convert(position: r.origin + r.direction, from: nil)
        return (o, simd_normalize(e - o))
    }
    /// where a touch meets the lamp, as the lamp's page sees it (across and up, lamp heights): the middle of the glass,
    /// facing you, so dragging left and right stirs left and right however the lamp is turned
    private func lampPoint(_ pt: CGPoint) -> SIMD2<Float>? {
        guard let (o, d) = bodyRay(pt) else { return nil }
        var n = SIMD3<Float>(o.x, 0, o.z); if simd_length(n) < 1e-4 { n = [0, 0, 1] }; n = simd_normalize(n)
        let den = simd_dot(d, n); guard abs(den) > 1e-4 else { return nil }
        let t = -simd_dot(o, n) / den; guard t > 0 else { return nil }
        let h = o + d * t, right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), n))
        let u = simd_dot(h, right)
        guard h.y > look.glassY0 - 0.05, h.y < look.glassY1 + 0.05, abs(u) < (look.glassR.max() ?? 0.2) * 1.4 else { return nil }
        return SIMD2(u, h.y)
    }
    /// the blob a tap lands on, at its own place in the page (so the right one splits from any side)
    private func blobAt(_ pt: CGPoint) -> SIMD2<Float>? {
        guard let (o, d) = bodyRay(pt) else { return nil }
        var best: (t: Float, p: SIMD2<Float>)?
        for b in blobs where b.r > 0.002 {
            let w = b.p - o, t = simd_dot(w, d); if t <= 0 { continue }
            let miss = simd_length(w - d * t)
            if miss < b.r * 1.35 + 0.012, best == nil || t < best!.t { best = (t, SIMD2(b.u, b.v)) }
        }
        return best?.p
    }
    private func touch(_ type: String, _ p: SIMD2<Float>) {
        js?("window.__lullARPointer && window.__lullARPointer('\(type)', \(p.x), \(p.y))")
    }
    @objc private func pan(_ g: UIPanGestureRecognizer) {
        let p = lampPoint(g.location(in: arView))
        switch g.state {
        case .began: if let p { touch("pointerdown", p); lastStir = p }
        case .changed: if let p { touch(lastStir == nil ? "pointerdown" : "pointermove", p); lastStir = p }
        default: if let p = p ?? lastStir { touch("pointerup", p) }; lastStir = nil
        }
    }
    @objc private func toggleMode() {
        moveMode.toggle()
        moveGestures.forEach { $0.isEnabled = moveMode }
        stirPan?.isEnabled = !moveMode                         // the lamp's own drag takes over while unlocked
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        syncMode()
        setHint(placedHint)
    }
    private var placedHint: String {
        moveMode ? "Drag the lamp to slide it · twist to turn it · tap Move again to lock it"
                 : "Drag through the lamp to stir · tap a blob to split it · hold the shutter to film"
    }

    private func endWarm() {
        guard let w = warm else { return }
        warm = nil; lampRoot.removeFromParent(); arView.scene.removeAnchor(w)
        lampRoot.position = .zero; applySize()
    }
    private func applySize() { lampRoot.scale = SIMD3(repeating: sizeSlider.value) }
    @objc private func sizeChanged() { if warm == nil { applySize() } }

    /// where the finger's line of sight meets the level the lamp stands on
    private func onTable(_ pt: CGPoint, _ a: Entity) -> SIMD3<Float>? {
        guard let r = arView.ray(through: pt), r.direction.y < -0.05 else { return nil }
        let y = a.position(relativeTo: nil).y, t = (y - r.origin.y) / r.direction.y
        guard t > 0, t < 6 else { return nil }
        return r.origin + r.direction * t
    }

    /// back to the start: size, turn and place again
    @objc private func resetTap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        sizeSlider.setValue(1, animated: true)
        lampRoot.orientation = simd_quatf(angle: 0, axis: [0, 1, 0]); applySize()
        if preview { return }
        if let a = anchor { lampRoot.removeFromParent(); arView.scene.removeAnchor(a); anchor = nil }
        if moveMode { moveMode = false; moveGestures.forEach { $0.isEnabled = false }; stirPan?.isEnabled = true; syncMode() }
        modeBtn.isHidden = true; sizeSlider.isHidden = true; resetBtn.isHidden = true
        setHint("Find a table or the floor, then tap to place your lamp")
    }
    private func syncMode() {
        var c = UIButton.Configuration.filled()
        c.title = moveMode ? "Moving" : "Move"; c.image = UIImage(systemName: moveMode ? "arrow.up.and.down.and.arrow.left.and.right" : "lock.fill")
        c.imagePadding = 6; c.cornerStyle = .capsule
        c.baseBackgroundColor = moveMode ? color(look.waxHot) : UIColor(white: 0, alpha: 0.4)
        c.baseForegroundColor = moveMode ? UIColor(white: 0.08, alpha: 1) : .white
        modeBtn.configuration = c
    }

    // MARK: placing

    @objc private func tap(_ g: UITapGestureRecognizer) {
        let pt = g.location(in: arView)
        if anchor != nil, !moveMode, let p = blobAt(pt) ?? lampPoint(pt) {   // a tap on a blob: it splits, like on screen
            touch("pointerdown", p); touch("pointerup", p); UIImpactFeedbackGenerator(style: .soft).impactOccurred(); return
        }
        if preview || (anchor != nil && !moveMode) { return }     // locked: a stray tap never moves the lamp
        guard let r = arView.raycast(from: pt, allowing: .estimatedPlane, alignment: .horizontal).first else {
            setHint("Point at a table or the floor, then tap"); return
        }
        var m = r.worldTransform
        // turn the lamp to face you
        let cam = arView.cameraTransform.translation, p = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let yaw = atan2f(cam.x - p.x, cam.z - p.z)
        m = simd_mul(simd_float4x4(translation: p), simd_float4x4(simd_quatf(angle: yaw, axis: [0, 1, 0])))
        if let a = anchor {
            a.setTransformMatrix(m, relativeTo: nil)
        } else {
            endWarm()
            let a = AnchorEntity(world: m)
            lampRoot.position = .zero; lampRoot.orientation = simd_quatf(angle: 0, axis: [0, 1, 0]); applySize()
            a.addChild(lampRoot)
            arView.scene.addAnchor(a)
            anchor = a
            if moveGestures.isEmpty { moveGestures = arView.installGestures([.translation, .rotation], for: lampRoot) }
            moveGestures.forEach { $0.isEnabled = moveMode }
            modeBtn.isHidden = false; sizeSlider.isHidden = false; resetBtn.isHidden = false
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }
        setHint(placedHint)
    }

    // MARK: overlay

    private func buildUI() {
        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        close.tintColor = .white
        close.backgroundColor = UIColor(white: 0, alpha: 0.35)
        close.layer.cornerRadius = 22
        close.addTarget(self, action: #selector(closeTap), for: .touchUpInside)

        let shot = UIButton(type: .system)
        shot.setImage(UIImage(systemName: "camera", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)), for: .normal)
        shot.tintColor = .white
        shot.backgroundColor = UIColor(white: 0, alpha: 0.35)
        shot.layer.cornerRadius = 32
        shot.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(snapshot)))   // tap: a photo
        let rec = UILongPressGestureRecognizer(target: self, action: #selector(record(_:))); rec.minimumPressDuration = 0.3
        shot.addGestureRecognizer(rec)                                                                  // hold: a video
        shot.layer.borderColor = UIColor.white.cgColor; shot.layer.borderWidth = 2
        shotBtn = shot

        hint.textColor = .white; hint.font = .systemFont(ofSize: 14, weight: .medium)
        hint.textAlignment = .center; hint.numberOfLines = 2
        hint.backgroundColor = UIColor(white: 0, alpha: 0.35); hint.layer.cornerRadius = 14; hint.clipsToBounds = true
        setHint("Find a table or the floor, then tap to place your lamp")

        modeBtn.addTarget(self, action: #selector(toggleMode), for: .touchUpInside)
        modeBtn.isHidden = !preview; syncMode()

        sizeSlider.minimumValue = 0.3; sizeSlider.maximumValue = 5; sizeSlider.value = 1
        sizeSlider.minimumValueImage = UIImage(systemName: "minus.magnifyingglass"); sizeSlider.maximumValueImage = UIImage(systemName: "plus.magnifyingglass")
        sizeSlider.tintColor = color(look.waxHot); sizeSlider.minimumTrackTintColor = color(look.waxHot)
        sizeSlider.maximumTrackTintColor = UIColor(white: 1, alpha: 0.3)
        sizeSlider.addTarget(self, action: #selector(sizeChanged), for: .valueChanged)
        sizeSlider.isHidden = !preview

        resetBtn.setImage(UIImage(systemName: "arrow.counterclockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        resetBtn.tintColor = .white; resetBtn.backgroundColor = UIColor(white: 0, alpha: 0.35); resetBtn.layer.cornerRadius = 22
        resetBtn.addTarget(self, action: #selector(resetTap), for: .touchUpInside)
        resetBtn.isHidden = !preview

        let panG = UIPanGestureRecognizer(target: self, action: #selector(pan(_:))); panG.maximumNumberOfTouches = 1
        arView.addGestureRecognizer(panG); stirPan = panG
        for v in [close, shot, hint, modeBtn, sizeSlider, resetBtn] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(equalTo: g.topAnchor, constant: 8), close.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
            close.widthAnchor.constraint(equalToConstant: 44), close.heightAnchor.constraint(equalToConstant: 44),
            shot.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -20), shot.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            shot.widthAnchor.constraint(equalToConstant: 64), shot.heightAnchor.constraint(equalToConstant: 64),
            resetBtn.topAnchor.constraint(equalTo: g.topAnchor, constant: 8), resetBtn.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
            resetBtn.widthAnchor.constraint(equalToConstant: 44), resetBtn.heightAnchor.constraint(equalToConstant: 44),
            sizeSlider.bottomAnchor.constraint(equalTo: shot.topAnchor, constant: -14), sizeSlider.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            sizeSlider.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -64),
            hint.bottomAnchor.constraint(equalTo: sizeSlider.topAnchor, constant: -12), hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hint.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48), hint.heightAnchor.constraint(greaterThanOrEqualToConstant: 34),
            modeBtn.centerYAnchor.constraint(equalTo: shot.centerYAnchor), modeBtn.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -20),
            modeBtn.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    private func setHint(_ s: String) { hint.text = "   \(s)   " }

    @objc private func closeTap() {
        ARLampViewController.current = nil; roomSub?.cancel(); roomSub = nil
        if recorder.isRecording { finishRecording() }
        // put the lamp back as it was underneath first (its view, drawing again), then melt the room away over it
        js?("window.__lullAREnd && window.__lullAREnd()")
        view.isUserInteractionEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.dismiss(animated: true) { [onClose = self?.onClose] in onClose?() }
        }
    }

    /// hold the shutter to film the lamp in your room; let go to save it
    @objc private func record(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            recorder.start()
            guard recorder.isRecording else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            recStart = Date()
            UIView.animate(withDuration: 0.2) {
                self.shotBtn?.backgroundColor = UIColor(red: 1, green: 0.23, blue: 0.19, alpha: 0.9)
                self.shotBtn?.transform = CGAffineTransform(scaleX: 1.18, y: 1.18)
            }
            setHint("● Recording 0:00 · let go to save")
            recTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self else { return }
                let s = Int(Date().timeIntervalSince(self.recStart))
                self.setHint(String(format: "● Recording %d:%02d · let go to save", s / 60, s % 60))
                if s >= 60 { self.finishRecording() }               // a minute at most
            }
        case .ended, .cancelled, .failed: finishRecording()
        default: break
        }
    }
    private func finishRecording() {
        recTimer?.invalidate(); recTimer = nil
        guard recorder.isRecording else { return }
        UIView.animate(withDuration: 0.2) { self.shotBtn?.backgroundColor = UIColor(white: 0, alpha: 0.35); self.shotBtn?.transform = .identity }
        setHint("Saving video…")
        recorder.stop { [weak self] ok in
            guard let self else { return }
            if ok { UINotificationFeedbackGenerator().notificationOccurred(.success) }
            self.setHint(ok ? "Video saved to Photos" : "Couldn't save the video")
        }
    }

    @objc private func snapshot() {
        arView.snapshot(saveToHDR: false) { [weak self] img in
            guard let img else { return }
            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            self?.setHint("Saved to Photos")
        }
    }
}

private extension simd_float4x4 {
    init(translation t: SIMD3<Float>) { self = matrix_identity_float4x4; columns.3 = SIMD4(t.x, t.y, t.z, 1) }
}
