import MetalKit
import UIKit

/// The app's lamp renderer: draws the lava natively with Metal, underneath the (transparent) web page.
/// The page still runs the physics, controls and every look; each frame it sends what to draw (`mf`),
/// and this draws it at full Retina resolution, interpolated up to the screen's refresh rate (120 Hz on ProMotion),
/// with optional HDR glow. When the page switches back to its own WebGL drawing (side-by-side design view,
/// filming a wallpaper, or the setting is off), this hides.
@MainActor
final class LavaRenderer: NSObject, MTKViewDelegate {
    static let shared = LavaRenderer()

    private(set) var view: MTKView?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?

    private struct Frame {
        var u: [Float]              // 13 x 4 uniforms, in the page's canvas pixels
        var blobs: [SIMD4<Float>]
        var bubbles: [SIMD4<Float>]
        var cw: Float               // the page canvas width in its pixels (to rescale to ours)
        var at: CFTimeInterval
    }
    private var prev: Frame?, cur: Frame?
    private var interval = 1.0 / 60
    private var hideWork: DispatchWorkItem?

    var available: Bool { MTLCreateSystemDefaultDevice() != nil }

    /// Put the renderer under the web page's content (once).
    func attach(to web: UIView) {
        guard view == nil, let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let lib = dev.makeDefaultLibrary(),
              let vf = lib.makeFunction(name: "lavaVertex"), let ff = lib.makeFunction(name: "lavaFragment") else { return }
        let v = MTKView(frame: web.bounds, device: dev)
        v.colorPixelFormat = .rgba16Float
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = vf; pd.fragmentFunction = ff
        pd.colorAttachments[0].pixelFormat = v.colorPixelFormat
        guard let ps = try? dev.makeRenderPipelineState(descriptor: pd) else { return }
        queue = q; pipeline = ps
        v.delegate = self
        v.isOpaque = true
        v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        v.contentScaleFactor = UIScreen.main.nativeScale
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.isUserInteractionEnabled = false
        if let layer = v.layer as? CAMetalLayer {
            layer.wantsExtendedDynamicRangeContent = true
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedSRGB)
        }
        v.isHidden = true
        v.isPaused = true
        updateRate()
        NotificationCenter.default.addObserver(self, selector: #selector(updateRate), name: .NSProcessInfoPowerStateDidChange, object: nil)
        web.insertSubview(v, at: 0)
        view = v
    }

    /// 120 fps on ProMotion; 60 in Low Power Mode, to spare the battery.
    @objc private func updateRate() {
        let maxFPS = UIScreen.main.maximumFramesPerSecond
        let fps = ProcessInfo.processInfo.isLowPowerModeEnabled ? min(60, maxFPS) : maxFPS
        DispatchQueue.main.async { self.view?.preferredFramesPerSecond = fps }
    }

    /// The page turned native drawing on or off.
    func setOn(_ on: Bool) {
        hideWork?.cancel()
        guard let v = view else { return }
        if on {
            v.isHidden = false
            v.isPaused = cur == nil
        } else {
            // the page's own canvas fades back in over ~0.35 s: stay underneath until it has
            let w = DispatchWorkItem { [weak self] in
                guard let self, let v = self.view else { return }
                v.isHidden = true; v.isPaused = true; self.prev = nil; self.cur = nil
            }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
        }
    }

    /// One frame of state from the page.
    func frame(_ b: [String: Any]) {
        guard let v = view, let u = b["u"] as? [NSNumber], u.count >= 52 else { return }
        func quads(_ k: String) -> [SIMD4<Float>] {
            guard let a = b[k] as? [NSNumber] else { return [] }
            var out: [SIMD4<Float>] = []; out.reserveCapacity(a.count / 4)
            var i = 0
            while i + 3 < a.count { out.append(SIMD4(a[i].floatValue, a[i + 1].floatValue, a[i + 2].floatValue, a[i + 3].floatValue)); i += 4 }
            return out
        }
        let now = CACurrentMediaTime()
        let f = Frame(u: Array(u.prefix(52)).map(\.floatValue), blobs: quads("b"), bubbles: quads("bb"), cw: (b["cw"] as? NSNumber)?.floatValue ?? 1, at: now)
        if let c = cur {
            let gap = now - c.at
            if gap > 0.004 && gap < 0.1 { interval += (gap - interval) * 0.15 }
        }
        prev = cur; cur = f
        if v.isPaused, !v.isHidden { v.isPaused = false }
    }

    // MARK: drawing

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let cur, let pipeline, let queue else { return }
        let now = CACurrentMediaTime()
        // the page has stopped sending (backgrounded, paused): rest on the last frame
        if now - cur.at > 0.35 { view.isPaused = true }

        // draw one page-frame behind, blending between the last two, so motion is smooth at 120 Hz
        var blobs = cur.blobs, bubbles = cur.bubbles, u = cur.u
        if let prev, prev.blobs.count == blobs.count {
            let a = Float(min(max((now - cur.at) / max(interval, 0.008), 0), 1))
            for i in blobs.indices {
                let p = prev.blobs[i], c = blobs[i]
                // same blob in both frames (same flags): ease position and size; otherwise take the new one
                if abs(p.w - c.w) < 1 { blobs[i] = SIMD4(p.x + (c.x - p.x) * a, p.y + (c.y - p.y) * a, p.z + (c.z - p.z) * a, c.w) }
            }
            if prev.bubbles.count == bubbles.count {
                for i in bubbles.indices {
                    let p = prev.bubbles[i], c = bubbles[i]
                    bubbles[i] = SIMD4(p.x + (c.x - p.x) * a, p.y + (c.y - p.y) * a, p.z + (c.z - p.z) * a, c.w)
                }
            }
            u[2] = prev.u[2] + (cur.u[2] - prev.u[2]) * a     // time
            u[3] = prev.u[3] + (cur.u[3] - prev.u[3]) * a     // breath
            u[32] = prev.u[32] + (cur.u[32] - prev.u[32]) * a // fade
        }

        // the page's canvas pixels -> our pixels
        let ds = view.drawableSize
        let k = Float(ds.width) / max(cur.cw, 1)
        u[0] *= k; u[1] *= k
        u[16] *= k; u[17] *= k                                   // bulb
        u[20] *= k; u[21] *= k; u[22] *= k; u[23] *= k           // glass
        for i in blobs.indices { blobs[i].x *= k; blobs[i].y *= k; blobs[i].z *= k }
        for i in bubbles.indices { bubbles[i].x *= k; bubbles[i].y *= k; bubbles[i].z *= k }
        u[15] = Float(view.window?.screen.currentEDRHeadroom ?? 1)
        u[30] = Float(blobs.count); u[31] = Float(bubbles.count)
        if blobs.isEmpty { blobs.append(SIMD4(-1e5, -1e5, 1, 0)) }
        if bubbles.isEmpty { bubbles.append(SIMD4(-1e5, -1e5, 1, 100)) }

        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipeline)
        u.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        blobs.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        bubbles.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}
