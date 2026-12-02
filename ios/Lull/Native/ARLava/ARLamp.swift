import UIKit
import ARKit
import RealityKit
import Metal

/// "View in your room": a real 3D lava lamp placed on a table or the floor through the camera.
/// ARKit finds the surfaces and keeps the lamp in place as you move (all on-device, no services).
/// The wax is the same fluid as Lull Lab, simulated in lava_core.c and rebuilt as a 3D surface 30 times a second.
@available(iOS 18.0, *)
final class ARLampViewController: UIViewController {
    struct Look {
        var waxHot = SIMD3<Float>(1.0, 0.69, 0.29), waxCool = SIMD3<Float>(0.82, 0.25, 0.10)
        var liqTop = SIMD3<Float>(0.07, 0.02, 0.04), liqBot = SIMD3<Float>(0.43, 0.10, 0.06)
        var metal = SIMD3<Float>(0.54, 0.56, 0.60)
        init(_ b: [String: Any]) {
            func c(_ k: String) -> SIMD3<Float>? {
                guard let a = b[k] as? [NSNumber], a.count >= 3 else { return nil }
                var v = SIMD3<Float>(a[0].floatValue, a[1].floatValue, a[2].floatValue)
                if v.max() > 1.5 { v /= 255 }
                return v
            }
            waxHot = c("waxHot") ?? waxHot; waxCool = c("waxCool") ?? waxCool
            liqTop = c("liqTop") ?? liqTop; liqBot = c("liqBot") ?? liqBot; metal = c("metal") ?? metal
        }
    }

    var onClose: (() -> Void)?
    private let look: Look
    private var arView: ARView!
    private let lampRoot = ModelEntity()          // what you move, turn and pinch
    private let body = Entity()                   // the lamp in lamp units (1 unit = UNIT metres)
    private var anchor: AnchorEntity?
    private var waxMesh: LowLevelMesh?
    private let hint = UILabel()

    // lamp proportions (lamp units), matching Lull Lab
    private let H: Float = 2.6, BASE: Float = 0.72, CAP: Float = 0.62, FILL: Float = 0.94
    private let UNIT: Float = 0.11                // about a 43 cm lamp
    private func bottleR(_ y: Float) -> Float { 0.30 + 0.20 * powf(max(0, 1 - y / H), 1.1) }

    // simulation
    private let simQ = DispatchQueue(label: "lull.ar.lava", qos: .userInteractive)
    private var core: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private let maxV = 60000, maxI = 360000
    private var vbuf: [Float] = [], ibuf: [UInt32] = []
    private var pending = false                   // touched on simQ only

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
            buildLamp(); buildUI()
            let a = AnchorEntity(world: .zero); a.addChild(lampRoot); arView.scene.addAnchor(a); anchor = a
            let cam = PerspectiveCamera(); cam.camera.fieldOfViewInDegrees = 40
            cam.look(at: [0, 0.2, 0], from: [0, 0.32, 0.9], relativeTo: nil); a.addChild(cam)
            let key = DirectionalLight(); key.light.intensity = 1500; key.look(at: .zero, from: [-0.5, 1, 1], relativeTo: nil); a.addChild(key)
            arView.installGestures([.rotation, .scale], for: lampRoot)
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

    private func startSim() {
        core = lava_create(1100, H, 7)
        vbuf = [Float](repeating: 0, count: maxV * 8); ibuf = [UInt32](repeating: 0, count: maxI)
        let t = DispatchSource.makeTimerSource(queue: simQ)
        t.schedule(deadline: .now(), repeating: .milliseconds(33))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume(); timer = t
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
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentationWithDepth) {
            cfg.frameSemantics.insert(.personSegmentationWithDepth)   // so do hands and people
        }
        arView.session.run(cfg)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        arView.session.pause()
    }

    deinit {
        timer?.cancel()
        if let c = core { simQ.async { lava_destroy(c) } }
    }

    // MARK: lava

    private func tick() {
        guard let c = core else { return }
        let p = c
        lava_step(p)
        if pending { return }                    // the last surface hasn't reached the screen yet
        var ni: Int32 = 0
        let nv = vbuf.withUnsafeMutableBufferPointer { vb in
            ibuf.withUnsafeMutableBufferPointer { ib in
                lava_mesh(p, vb.baseAddress, Int32(maxV), ib.baseAddress, Int32(maxI), &ni)
            }
        }
        let v = Array(vbuf[0..<Int(nv) * 8]), i = Array(ibuf[0..<Int(ni)])
        pending = true
        DispatchQueue.main.async { [weak self] in
            self?.upload(v, i)
            self?.simQ.async { self?.pending = false }
        }
    }

    private func upload(_ v: [Float], _ i: [UInt32]) {
        guard let m = waxMesh else { return }
        m.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            v.withUnsafeBytes { src in raw.copyMemory(from: src) }
        }
        m.withUnsafeMutableIndices { raw in
            i.withUnsafeBytes { src in raw.copyMemory(from: src) }
        }
        m.parts.replaceAll([LowLevelMesh.Part(indexOffset: 0, indexCount: i.count, topology: .triangle, materialIndex: 0,
                                              bounds: BoundingBox(min: [-0.65, -0.1, -0.65], max: [0.65, H + 0.1, 0.65]))])
    }

    // MARK: the lamp

    private func color(_ v: SIMD3<Float>, _ k: Float = 1) -> UIColor {
        UIColor(red: CGFloat(min(1, v.x * k)), green: CGFloat(min(1, v.y * k)), blue: CGFloat(min(1, v.z * k)), alpha: 1)
    }

    /// A surface of revolution from a profile of (radius, height) points, bottom to top.
    private func lathe(_ prof: [SIMD2<Float>], segments: Int = 72, capBottom: Bool = false, capTop: Bool = false) -> MeshResource? {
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
                    uv.append([Float(s) / Float(segments), p.y])
                }
            }
            for s in 0..<UInt32(segments) {
                let i0 = base + s * 2, i1 = i0 + 1, i2 = i0 + 2, i3 = i0 + 3
                idx += [i0, i1, i2, i2, i1, i3]
            }
        }
        func disk(_ p: SIMD2<Float>, up: Bool) {
            let base = UInt32(pos.count)
            pos.append([0, p.y, 0]); nrm.append([0, up ? 1 : -1, 0]); uv.append([0.5, 0.5])
            for s in 0...segments {
                let th = Float(s) / Float(segments) * 2 * .pi
                pos.append([p.x * cosf(th), p.y, p.x * sinf(th)]); nrm.append([0, up ? 1 : -1, 0]); uv.append([0, 0])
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

    private func buildLamp() {
        body.scale = SIMD3(repeating: UNIT)
        lampRoot.addChild(body)

        var metal = PhysicallyBasedMaterial()
        metal.baseColor = .init(tint: color(look.metal))
        metal.metallic = 1.0; metal.roughness = 0.32
        metal.clearcoat = 0.3

        // base: a cone, wide on the table, with a collar where the glass sits
        let r0 = bottleR(0) + 0.035
        let baseProf: [SIMD2<Float>] = [[0.64, 0], [0.645, 0.02], [0.64, 0.05], [r0 + 0.01, BASE - 0.06], [r0 - 0.01, BASE - 0.06], [r0 - 0.01, BASE]]
        if let m = lathe(baseProf, capBottom: true, capTop: true) {
            let e = ModelEntity(mesh: m, materials: [metal])
            e.components.set(GroundingShadowComponent(castsShadow: true))
            body.addChild(e)
        }
        // cap
        let rc = bottleR(H) + 0.03
        let capProf: [SIMD2<Float>] = [[rc, BASE + H], [rc, BASE + H + 0.03], [0.12, BASE + H + CAP], [0.1, BASE + H + CAP + 0.01]]
        if let m = lathe(capProf, capBottom: true, capTop: true) {
            let e = ModelEntity(mesh: m, materials: [metal]); e.components.set(GroundingShadowComponent(castsShadow: true)); body.addChild(e)
        }

        // the light from the bulb, warming the wax from below
        let bulb = PointLight()
        bulb.light.color = color(simd_mix(look.waxHot, SIMD3<Float>(1, 0.85, 0.6), SIMD3(repeating: 0.5)))
        bulb.light.intensity = 900
        bulb.light.attenuationRadius = 0.5
        bulb.position = [0, BASE + 0.15, 0]
        body.addChild(bulb)

        let sortGroup = ModelSortGroup(depthPass: nil)

        // wax: rebuilt every frame from the simulation
        do {
            var d = LowLevelMesh.Descriptor()
            d.vertexAttributes = [
                LowLevelMesh.Attribute(semantic: .position, format: .float3, offset: 0),
                LowLevelMesh.Attribute(semantic: .normal, format: .float3, offset: 12),
            ]
            d.vertexLayouts = [LowLevelMesh.Layout(bufferIndex: 0, bufferStride: 32)]
            d.vertexCapacity = maxV; d.indexCapacity = maxI; d.indexType = .uint32
            let m = try LowLevelMesh(descriptor: d)
            m.parts.replaceAll([LowLevelMesh.Part(indexOffset: 0, indexCount: 0, topology: .triangle, materialIndex: 0,
                                                  bounds: BoundingBox(min: [-0.65, -0.1, -0.65], max: [0.65, H + 0.1, 0.65]))])
            waxMesh = m
            var wax = PhysicallyBasedMaterial()
            wax.baseColor = .init(tint: color(look.waxCool))
            wax.emissiveColor = .init(color: color(look.waxHot))
            wax.emissiveIntensity = 0.6                          // lava glows
            wax.roughness = 0.28; wax.clearcoat = 0.6; wax.clearcoatRoughness = 0.15
            wax.faceCulling = .none
            let e = ModelEntity(mesh: try MeshResource(from: m), materials: [wax])
            e.position = [0, BASE, 0]
            e.components.set(ModelSortGroupComponent(group: sortGroup, order: 0))
            body.addChild(e)
        } catch { print("Lull AR: wax mesh unavailable: \(error)") }

        // liquid: tinted, lit from below
        var liq: [SIMD2<Float>] = []
        for k in 0...24 { let y = Float(k) / 24 * H * FILL; liq.append([bottleR(y) - 0.012, BASE + y]) }
        if let m = lathe(liq, capBottom: true, capTop: true) {
            var mat = PhysicallyBasedMaterial()
            mat.baseColor = .init(tint: color(look.liqBot, 1.3))
            mat.emissiveColor = .init(color: color(look.liqBot, 1.4)); mat.emissiveIntensity = 0.25
            mat.roughness = 0.1
            mat.blending = .transparent(opacity: .init(floatLiteral: 0.22))
            let e = ModelEntity(mesh: m, materials: [mat])
            e.components.set(ModelSortGroupComponent(group: sortGroup, order: 1))
            body.addChild(e)
        }
        // glass
        var glassP: [SIMD2<Float>] = []
        for k in 0...24 { let y = Float(k) / 24 * H; glassP.append([bottleR(y) + 0.006, BASE + y]) }
        if let m = lathe(glassP) {
            var g = PhysicallyBasedMaterial()
            g.baseColor = .init(tint: .white); g.roughness = 0.02; g.metallic = 0.0; g.specular = 1.0
            g.clearcoat = 1.0; g.clearcoatRoughness = 0.02
            g.blending = .transparent(opacity: .init(floatLiteral: 0.1))
            let e = ModelEntity(mesh: m, materials: [g])
            e.components.set(ModelSortGroupComponent(group: sortGroup, order: 2))
            e.components.set(GroundingShadowComponent(castsShadow: true))
            body.addChild(e)
        }

        // something to grab for moving, turning and pinching
        let h = (BASE + H + CAP) * UNIT
        lampRoot.collision = CollisionComponent(shapes: [ShapeResource.generateBox(size: [0.15, h, 0.15]).offsetBy(translation: [0, h / 2, 0])])
    }

    // MARK: placing

    @objc private func tap(_ g: UITapGestureRecognizer) {
        let pt = g.location(in: arView)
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
            let a = AnchorEntity(world: m)
            a.addChild(lampRoot)
            arView.scene.addAnchor(a)
            anchor = a
            arView.installGestures([.translation, .rotation, .scale], for: lampRoot)
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }
        setHint("Drag to move · twist to turn · pinch to resize · tap elsewhere to move it there")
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
        shot.addTarget(self, action: #selector(snapshot), for: .touchUpInside)

        hint.textColor = .white; hint.font = .systemFont(ofSize: 14, weight: .medium)
        hint.textAlignment = .center; hint.numberOfLines = 2
        hint.backgroundColor = UIColor(white: 0, alpha: 0.35); hint.layer.cornerRadius = 14; hint.clipsToBounds = true
        setHint("Find a table or the floor, then tap to place your lamp")

        for v in [close, shot, hint] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(equalTo: g.topAnchor, constant: 8), close.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
            close.widthAnchor.constraint(equalToConstant: 44), close.heightAnchor.constraint(equalToConstant: 44),
            shot.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -20), shot.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            shot.widthAnchor.constraint(equalToConstant: 64), shot.heightAnchor.constraint(equalToConstant: 64),
            hint.bottomAnchor.constraint(equalTo: shot.topAnchor, constant: -16), hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hint.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48), hint.heightAnchor.constraint(greaterThanOrEqualToConstant: 34),
        ])
    }

    private func setHint(_ s: String) { hint.text = "   \(s)   " }

    @objc private func closeTap() {
        timer?.cancel(); timer = nil
        dismiss(animated: true) { [onClose] in onClose?() }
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
