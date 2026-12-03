import MetalKit
import SwiftUI

/// Lull on Apple TV: the lava, full screen, as calm ambient light for the room.
/// Swipe left or right on the remote to change colours; click to see which look is on.
@main
struct LullTVApp: App {
    var body: some Scene {
        WindowGroup { TVLampView() }
    }
}

struct TVLampView: View {
    @AppStorage("tvTheme") private var themeIndex = 0
    @State private var showName = true
    @State private var hideTask: Task<Void, Never>?

    private var theme: LavaTheme { LavaTheme.all[(themeIndex % LavaTheme.all.count + LavaTheme.all.count) % LavaTheme.all.count] }

    var body: some View {
        ZStack(alignment: .bottom) {
            TVLampMetal(theme: theme)
                .ignoresSafeArea()
            VStack(spacing: 10) {
                Text(theme.name).font(.system(size: 44, weight: .light)).tracking(6)
                Text("Swipe to change colours").font(.system(size: 24)).foregroundStyle(.white.opacity(0.6))
            }
            .foregroundStyle(.white)
            .padding(.bottom, 90)
            .opacity(showName ? 1 : 0)
            .animation(.easeInOut(duration: 0.8), value: showName)
        }
        .background(Color.black)
        .focusable()
        .focusEffectDisabled()
        .onMoveCommand { dir in
            switch dir {
            case .left: themeIndex -= 1; flashName()
            case .right: themeIndex += 1; flashName()
            default: break
            }
        }
        .onTapGesture { flashName() }
        .onPlayPauseCommand { flashName() }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true   // ambient: keep the screen on while it plays
            flashName()
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private func flashName() {
        showName = true
        hideTask?.cancel()
        hideTask = Task { try? await Task.sleep(for: .seconds(3)); if !Task.isCancelled { showName = false } }
    }
}

/// The lamp's Metal shader (MetalLamp.metal, a port of the phone's), driven by the native wax physics.
struct TVLampMetal: UIViewRepresentable {
    var theme: LavaTheme
    func makeCoordinator() -> TVLampRenderer { TVLampRenderer() }
    func makeUIView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: context.coordinator.device)
        v.colorPixelFormat = .rgba16Float
        v.delegate = context.coordinator
        v.preferredFramesPerSecond = 60
        v.isOpaque = true
        if let l = v.layer as? CAMetalLayer { l.colorspace = CGColorSpace(name: CGColorSpace.extendedSRGB) }
        context.coordinator.setup(v)
        context.coordinator.target = theme
        return v
    }
    func updateUIView(_ v: MTKView, context: Context) { context.coordinator.target = theme }
}

final class TVLampRenderer: NSObject, MTKViewDelegate {
    let device = MTLCreateSystemDefaultDevice()
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var sim: LavaSim?
    private var lastT = CACurrentMediaTime()
    var target: LavaTheme?
    // the colours on screen glide to a new theme rather than jumping
    private var hot = SIMD3<Float>(1, 0.76, 0.29), cool = SIMD3<Float>(1, 0.3, 0.1)
    private var liqTop = SIMD3<Float>(0.07, 0.01, 0.04), liqBot = SIMD3<Float>(0.29, 0.04, 0.07)
    private var first = true

    func setup(_ v: MTKView) {
        guard let dev = device, let lib = dev.makeDefaultLibrary(),
              let vf = lib.makeFunction(name: "lampVertex"), let ff = lib.makeFunction(name: "lampFragment") else { return }
        queue = dev.makeCommandQueue()
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = vf; pd.fragmentFunction = ff
        pd.colorAttachments[0].pixelFormat = v.colorPixelFormat
        pipeline = try? dev.makeRenderPipelineState(descriptor: pd)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let b = view.bounds.size
        guard b.width > 10, let pipeline, let queue else { return }
        if sim == nil || abs(sim!.W - Double(b.width)) > 1 || abs(sim!.H - Double(b.height)) > 1 {
            // calm and slow, a good amount of wax: made for watching from the sofa
            sim = LavaSim(W: Double(b.width), H: Double(b.height), payload: ["amount": 0.55, "speed": 0.32, "wobble": 0.55], absorb: 0.35)
        }
        guard let sim else { return }
        let now = CACurrentMediaTime(), raw = min(0.1, now - lastT); lastT = now
        sim.frame(raw)
        if let t = target {
            let k: Float = first ? 1 : Float(1 - exp(-raw * 1.2)); first = false
            hot += (t.hot - hot) * k; cool += (t.cool - cool) * k; liqTop += (t.liqTop - liqTop) * k; liqBot += (t.liqBot - liqBot) * k
        }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        let ds = view.drawableSize, S = Double(ds.width) / sim.W
        var blobs = sim.lobes(scale: S)
        if blobs.isEmpty { blobs.append(SIMD4<Float>(-9999, -9999, 1, 0)) }
        let head: Float = 1
        var u = TVLampUniforms(
            a: SIMD4(Float(ds.width), Float(ds.height), Float(sim.t), 0),
            b: SIMD4(0.55, 0.5, 0, 0.4),            // light, shadow, depth, see-through
            c: SIMD4(1, 0.5, 0.65, 0.55),           // bulb light, warmth, glow, vignette
            d: SIMD4(0.9, 0, 0, head),              // merging, metal, HDR (not on tvOS), headroom
            e: SIMD4(Float(ds.width) * 0.5, -Float(ds.height) * 0.12, -0.368, 0.93),
            hot: SIMD4(hot, 0), cool: SIMD4(cool, 0), liqTop: SIMD4(liqTop, 0), liqBot: SIMD4(liqBot, 0),
            f: SIMD4(Float(blobs.count), 0, 0, 0))
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<TVLampUniforms>.stride, index: 0)
        blobs.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}

private struct TVLampUniforms {
    var a, b, c, d, e, hot, cool, liqTop, liqBot, f: SIMD4<Float>
}
