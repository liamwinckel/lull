import MetalKit
import UIKit

/// The app's lamp renderer: draws the lava natively with Metal, underneath the (transparent) web page.
/// The page still runs the physics, controls and every look; each frame it sends what to draw (`mf`),
/// and this draws it at (up to) full Retina resolution and the screen's full refresh rate, with HDR glow.
///
/// Smoothness: page frames arrive a little unevenly over the bridge, so they're buffered and drawn on the
/// page's own clock, a touch behind real time, blending between the two frames either side of that moment.
/// Every wax lobe and bubble carries an id, so blending follows each one even as droplets come and go.
/// If the GPU falls behind, resolution eases down a little (and back up) so the motion never stutters.
@MainActor
final class LavaRenderer: NSObject, MTKViewDelegate {
    static let shared = LavaRenderer()

    private(set) var view: MTKView?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var fieldPipeline: MTLRenderPipelineState?
    private var fieldA: MTLTexture?, fieldB: MTLTexture?
    // dissolves: when the page swaps views or lamps, the last picture is kept and melts into the new one (no fade to black)
    private var freezePipeline: MTLRenderPipelineState?
    // the scene behind the lamp (Design > Room), painted by the page
    private var sceneTex: MTLTexture?, blankTex: MTLTexture?
    private var freezeTex: MTLTexture?
    private var freezeReq = false, freezeT0 = 0.0
    private let freezeDur = 0.55
    private let fieldDiv = 5                  // the soft-terms pass runs at 1/5 of the drawable's width and height

    private struct Frame {
        var t: Double               // page clock (s)
        var u: [Float]              // 13 x 4 uniforms, in the page's canvas pixels
        var blobs: [SIMD4<Float>]
        var ids: [Int32]
        var bubbles: [SIMD4<Float>]
        var bx: [SIMD4<Float>]      // per bubble: id, pop, vx, vy
        var cw: Float
    }
    private var frames: [Frame] = []
    private var playT: Double?           // the moment being shown, on the page's clock; advances with real time
    private var lastDrawT = CACurrentMediaTime()
    private var pageDT = 1.0 / 60
    #if DEBUG
    private let hud = UILabel()
    private var hudN = 0, hudAcc = 0.0, holds = 0, snaps = 0
    #endif
    private var lastArrival = 0.0
    private var hideWork: DispatchWorkItem?

    // adaptive resolution
    private var quality: CGFloat = 0.85      // same sharpness as the web lamp to start; adapts 0.7...1
    private var gpuMS = 0.0, fastFor = 0.0, lockFor = 0.0
    private var lastSample = CACurrentMediaTime()

    /// Put the renderer under the web page's content (once).
    func attach(to web: UIView) {
        guard view == nil, let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let lib = dev.makeDefaultLibrary(),
              let vf = lib.makeFunction(name: "lavaVertex"), let ff = lib.makeFunction(name: "lavaFragment"),
              let fieldF = lib.makeFunction(name: "lavaField") else { return }
        let v = MTKView(frame: web.bounds, device: dev)
        v.colorPixelFormat = .rgba16Float
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = vf; pd.fragmentFunction = ff
        pd.colorAttachments[0].pixelFormat = v.colorPixelFormat
        let fd = MTLRenderPipelineDescriptor()
        fd.vertexFunction = vf; fd.fragmentFunction = fieldF
        fd.colorAttachments[0].pixelFormat = .rgba16Float
        fd.colorAttachments[1].pixelFormat = .rgba16Float
        guard let ps = try? dev.makeRenderPipelineState(descriptor: pd),
              let fps = try? dev.makeRenderPipelineState(descriptor: fd) else { return }
        queue = q; pipeline = ps; fieldPipeline = fps
        let bd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        blankTex = dev.makeTexture(descriptor: bd)
        if let zf = lib.makeFunction(name: "freezeFragment") {
            let zd = MTLRenderPipelineDescriptor()
            zd.vertexFunction = vf; zd.fragmentFunction = zf
            let ca = zd.colorAttachments[0]!
            ca.pixelFormat = v.colorPixelFormat; ca.isBlendingEnabled = true
            ca.sourceRGBBlendFactor = .sourceAlpha; ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
            ca.sourceAlphaBlendFactor = .one; ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            freezePipeline = try? dev.makeRenderPipelineState(descriptor: zd)
        }
        if let ff2 = lib.makeFunction(name: "frameFragment") {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = vf; d.fragmentFunction = ff2
            let ca = d.colorAttachments[0]!
            ca.pixelFormat = v.colorPixelFormat; ca.isBlendingEnabled = true
            ca.sourceRGBBlendFactor = .one; ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
            ca.sourceAlphaBlendFactor = .one; ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            framePipeline = try? dev.makeRenderPipelineState(descriptor: d)
        }
        v.delegate = self
        v.isOpaque = true
        v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        v.contentScaleFactor = web.traitCollection.displayScale
        v.autoResizeDrawable = false
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.isUserInteractionEnabled = false
        if let layer = v.layer as? CAMetalLayer {
            layer.wantsExtendedDynamicRangeContent = true
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedSRGB)
            layer.maximumDrawableCount = 3
        }
        v.isHidden = true
        v.isPaused = true
        web.insertSubview(v, at: 0)
        view = v
        if let b = pendingScene { pendingScene = nil; setScene(b) }   // the room you left it in, from the first frame
        #if DEBUG
        hud.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        hud.textColor = UIColor(white: 1, alpha: 0.8); hud.backgroundColor = UIColor(white: 0, alpha: 0.4)
        hud.numberOfLines = 1; hud.textAlignment = .center; hud.isUserInteractionEnabled = false
        hud.frame = CGRect(x: 0, y: web.safeAreaInsets.top + 2, width: web.bounds.width, height: 14)
        hud.autoresizingMask = [.flexibleWidth]
        if ProcessInfo.processInfo.environment["LULL_JS"] == nil { web.addSubview(hud) }   // no readout while taking App Store screenshots
        #endif
        applySize()
        updateRate()
        NotificationCenter.default.addObserver(self, selector: #selector(updateRate), name: .NSProcessInfoPowerStateDidChange, object: nil)
    }

    private weak var rateScreen: UIScreen?
    /// Full refresh rate (120 on ProMotion); 60 in Low Power Mode, to spare the battery.
    @objc private func updateRate() {
        DispatchQueue.main.async {
            // the screen this lamp is on (an iPad, an external display, the folding iPhone's inner screen)
            let maxFPS = self.view?.window?.windowScene?.screen.maximumFramesPerSecond ?? 60
            self.view?.preferredFramesPerSecond = ProcessInfo.processInfo.isLowPowerModeEnabled ? min(60, maxFPS) : maxFPS
        }
    }

    private func applySize() {
        guard let v = view else { return }
        let s = v.traitCollection.displayScale * quality
        let want = CGSize(width: (v.bounds.width * s).rounded(), height: (v.bounds.height * s).rounded())
        if want.width > 0, v.drawableSize != want { v.drawableSize = want }
    }

    /// The page turned native drawing on or off.
    func setOn(_ on: Bool) {
        hideWork?.cancel()
        guard let v = view else { return }
        if on {
            applySize()
            v.isHidden = false
            v.isPaused = frames.isEmpty
        } else {
            // the page's own canvas fades back in over ~0.35 s: stay underneath until it has
            let w = DispatchWorkItem { [weak self] in
                guard let self, let v = self.view else { return }
                v.isHidden = true; v.isPaused = true; self.frames.removeAll(); self.playT = nil
            }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
        }
    }

    /// A new scene picture from the page (JPEG data URL), loaded off the main thread.
    // the lamp's frame as a picture (see frameFragment); a change waits until any dissolve has kept the old one
    private var framePipeline: MTLRenderPipelineState?
    private var frameTex: MTLTexture?
    private var frameNext: MTLTexture??                     // .some(nil) = take it away
    private var frameRect = SIMD4<Float>(0, 0, 1, 1), frameRectNext = SIMD4<Float>(0, 0, 1, 1)
    private var frameGen = 0
    private let frameQ = DispatchQueue(label: "lull.frame", qos: .userInitiated)
    private func applyFrame(_ t: MTLTexture?) {
        if freezeReq { frameNext = .some(t) } else { frameTex = t; frameRect = frameRectNext }
        if let v = view, v.isPaused, !v.isHidden, !frames.isEmpty { v.isPaused = false }
    }
    func setFrame(_ b: [String: Any]) {
        frameGen += 1; let gen = frameGen
        if b["off"] as? Bool == true { applyFrame(nil); return }
        guard let dev = view?.device, let queue, let s = b["img"] as? String, let key = b["key"] as? String,
              let comma = s.firstIndex(of: ","), let data = Data(base64Encoded: String(s[s.index(after: comma)...])) else { return }
        var rect = SIMD4<Float>(0, 0, 1, 1)
        if let r = b["rect"] as? [NSNumber], r.count == 4 { rect = SIMD4(r[0].floatValue, r[1].floatValue, max(r[2].floatValue, 1e-4), max(r[3].floatValue, 1e-4)) }
        #if DEBUG
        NSLog("LULLFRAME picture made in %@ ms, %d KB", (b["ms"] as? NSNumber) ?? -1, s.count / 1024)
        #endif
        frameQ.async { [weak self] in
            // decode into premultiplied RGBA, upload, and build mipmaps (it's drawn smaller when the lamp moves aside)
            guard let src = CGImageSourceCreateWithData(data as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
            let w = img.width, h = img.height
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let px = ctx.data else { return }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: true)
            td.usage = .shaderRead
            guard let tex = dev.makeTexture(descriptor: td) else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: px, bytesPerRow: w * 4)
            if let cb = queue.makeCommandBuffer(), let bl = cb.makeBlitCommandEncoder() { bl.generateMipmaps(for: tex); bl.endEncoding(); cb.commit(); cb.waitUntilCompleted() }
            DispatchQueue.main.async {
                guard let self, gen == self.frameGen else { return }
                self.frameRectNext = rect
                self.applyFrame(tex)
                self.waitFrame = false; self.releaseHold()
                let k = key.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "'", with: "")
                self.js?("window.__lullFrameReady && window.__lullFrameReady('\(k)')")
            }
        }
    }

    private var pendingScene: [String: Any]?      // a background sent before the view existed (at launch)
    func setScene(_ b: [String: Any]) {
        guard let dev = view?.device else { pendingScene = b; return }
        guard let s = b["img"] as? String, let comma = s.firstIndex(of: ","),
              let data = Data(base64Encoded: String(s[s.index(after: comma)...])) else { return }
        MTKTextureLoader(device: dev).newTexture(data: data, options: [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft]) { tex, _ in
            DispatchQueue.main.async { if let tex { self.sceneTex = tex }; self.waitScene = false; self.releaseHold() }
        }
    }

    /// The page is about to swap views or lamps: keep what's on screen now and melt it into what comes next.
    /// runs JavaScript in the page (set by the web view): keeps the page's cap and base in step with what's drawn here
    var js: ((String) -> Void)?
    // The lamp gliding aside (beside Design and Presets): the page starts the cap and base on a compositor animation
    // and sends the same move here once; we play it on our own clock, on the same curve, so the lava keeps pace.
    private var glA = SIMD3<Float>(0, 0, 1), glB = SIMD3<Float>(0, 0, 1), glT0 = 0.0, glDur = 0.0
    func glide(_ b: [String: Any]) {
        func v3(_ k: String) -> SIMD3<Float>? { guard let a = b[k] as? [NSNumber], a.count >= 3 else { return nil }; return SIMD3(a[0].floatValue, a[1].floatValue, a[2].floatValue) }
        guard let a = v3("a"), let e = v3("b") else { return }
        glA = a; glB = e; glT0 = CACurrentMediaTime() + ((b["delay"] as? NSNumber)?.doubleValue ?? 0); glDur = max(0.05, (b["dur"] as? NSNumber)?.doubleValue ?? 0.62)
        if let v = view, v.isPaused, !v.isHidden, !frames.isEmpty { v.isPaused = false }
    }
    private func drawFrame(_ e: MTLRenderCommandEncoder, _ u: [Float]) {
        guard let fp = framePipeline, let ft = frameTex else { return }
        e.setRenderPipelineState(fp); e.setFragmentTexture(ft, index: 0)
        u.withUnsafeBytes { e.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        var r = frameRect; e.setFragmentBytes(&r, length: 16, index: 1)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
    /// CSS cubic-bezier(0.4, 0, 0.2, 1), exactly as the page's animation runs it
    private func glideEase(_ x: Double) -> Double {
        if x <= 0 { return 0 }; if x >= 1 { return 1 }
        let x1 = 0.4, y1 = 0.0, x2 = 0.2, y2 = 1.0
        let cx = 3 * x1, bx = 3 * (x2 - x1) - cx, ax = 1 - cx - bx, cy = 3 * y1, by = 3 * (y2 - y1) - cy, ay = 1 - cy - by
        var t = x
        for _ in 0..<8 {
            let e = ((ax * t + bx) * t + cx) * t - x, d = (3 * ax * t + 2 * bx) * t + cx
            if abs(e) < 1e-6 || abs(d) < 1e-6 { break }; t -= e / d
        }
        t = min(max(t, 0), 1)
        return ((ay * t + by) * t + cy) * t
    }

    /// a dissolve waiting for its new room and/or lamp: the old picture holds until they arrive, then all of it melts at once
    private var freezeHold = false, holdDeadline = 0.0, waitScene = false, waitFrame = false
    private func releaseHold() {
        guard freezeHold, !waitScene, !waitFrame else { return }
        freezeHold = false; freezeT0 = CACurrentMediaTime()
        js?("window.__lullFrozen && window.__lullFrozen()")
    }
    func dissolve(waitScene ws: Bool = false, waitFrame wf: Bool = false) {
        if ws || wf { freezeHold = true; waitScene = ws; waitFrame = wf; holdDeadline = CACurrentMediaTime() + 0.8 }
        freezeReq = true; if let v = view, v.isPaused, !v.isHidden, !frames.isEmpty { v.isPaused = false } }

    /// One frame of state from the page.
    func frame(_ b: [String: Any]) {
        guard let v = view, let u = b["u"] as? [NSNumber], u.count >= 52 else { return }
        var uf = u.prefix(56).map(\.floatValue); while uf.count < 56 { uf.append(uf.count == 54 ? 1 : 0) }   // 52-55: the lamp's glide
        func quads(_ k: String) -> [SIMD4<Float>] {
            guard let a = b[k] as? [NSNumber] else { return [] }
            var out: [SIMD4<Float>] = []; out.reserveCapacity(a.count / 4)
            var i = 0
            while i + 3 < a.count { out.append(SIMD4(a[i].floatValue, a[i + 1].floatValue, a[i + 2].floatValue, a[i + 3].floatValue)); i += 4 }
            return out
        }
        let now = CACurrentMediaTime()
        let ts = ((b["ts"] as? NSNumber)?.doubleValue ?? now * 1000) / 1000
        let f = Frame(t: ts, u: uf, blobs: quads("b"),
                      ids: (b["id"] as? [NSNumber])?.map { Int32(truncating: $0) } ?? [],
                      bubbles: quads("bb"), bx: quads("bx"), cw: (b["cw"] as? NSNumber)?.floatValue ?? 1)
        if let last = frames.last {
            let d = ts - last.t
            if d < -1 { frames.removeAll(); playT = nil }                    // page clock restarted
            else if d <= 0 { return }                                         // late or duplicate: skip
            else if d < 0.1 { pageDT += (d - pageDT) * 0.1 }
        }
        frames.append(f)
        if frames.count > 8 { frames.removeFirst(frames.count - 8) }
        lastArrival = now
        if v.isPaused, !v.isHidden { v.isPaused = false }
    }

    // MARK: drawing

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let newest = frames.last, let pipeline, let queue else { return }
        // the window can change size at any time (rotating, Split View, Stage Manager, unfolding): keep every pixel sharp
        applySize()
        if view.window != nil, rateScreen !== view.window?.windowScene?.screen { rateScreen = view.window?.windowScene?.screen; updateRate() }
        let now = CACurrentMediaTime()
        let realDT = min(0.1, now - lastDrawT); lastDrawT = now
        // the page has stopped sending (backgrounded, paused): rest on the last frame
        if now - lastArrival > 0.5 { view.isPaused = true; playT = nil }

        // A playback clock on the page's timeline that runs at real speed, two page-frames behind the newest frame,
        // nudged gently toward that target so uneven delivery never makes it jump (or go backwards).
        let target = newest.t - pageDT * 2
        if var pt = playT {
            pt += realDT
            let err = target - pt
            if abs(err) > 0.12 { pt = target; snapCount() } else { pt += err * min(1, realDT * 2.5) }
            if pt > newest.t { pt = newest.t; holdCount() }
            playT = pt
        } else { playT = target }
        let showT = playT!
        var a = newest, bF = newest, k: Float = 1
        if let i = frames.lastIndex(where: { $0.t <= showT }) {
            a = frames[i]; bF = a; k = 1
            if i + 1 < frames.count {
                bF = frames[i + 1]
                k = Float(min(max((showT - a.t) / max(bF.t - a.t, 0.001), 0), 1))
            }
        } else { a = frames[0]; bF = a }

        var u = bF.u
        var blobs = bF.blobs, bubbles = bF.bubbles, bx = bF.bx
        if k < 1, a.t != bF.t {
            // follow each lobe and bubble by id from the earlier frame to the later one
            var prevAt: [Int32: Int] = [:]
            for (i, id) in a.ids.enumerated() where i < a.blobs.count { prevAt[id] = i }
            for i in blobs.indices where i < bF.ids.count {
                if let j = prevAt[bF.ids[i]] {
                    let p = a.blobs[j], c = blobs[i]
                    blobs[i] = SIMD4(p.x + (c.x - p.x) * k, p.y + (c.y - p.y) * k, p.z + (c.z - p.z) * k, c.w)
                }
            }
            var prevBub: [Float: Int] = [:]
            for (i, e) in a.bx.enumerated() { prevBub[e.x] = i }
            for i in bubbles.indices where i < bx.count {
                if let j = prevBub[bx[i].x], j < a.bubbles.count {
                    let p = a.bubbles[j], c = bubbles[i]
                    bubbles[i] = SIMD4(p.x + (c.x - p.x) * k, p.y + (c.y - p.y) * k, p.z + (c.z - p.z) * k, c.w)
                    bx[i].y = a.bx[j].y + (bx[i].y - a.bx[j].y) * k
                }
            }
            if a.u.count == u.count {
                for i in u.indices where ![14, 15, 28, 29, 30, 31].contains(i) { u[i] = a.u[i] + (u[i] - a.u[i]) * k }
            }
        }

        // the page's canvas pixels -> ours
        let ds = view.drawableSize
        let s = Float(ds.width) / max(bF.cw, 1)
        u[0] *= s; u[1] *= s
        u[16] *= s; u[17] *= s                                   // bulb
        u[20] *= s; u[21] *= s; u[22] *= s; u[23] *= s           // glass
        // the glide on our own clock
        if glDur > 0, now - glT0 < glDur + 0.05, now > glT0 - 0.5 {
            let k = Float(glideEase((now - glT0) / glDur))   // (measured: this lands on the same refresh as the page's frame)
            let g = glA + (glB - glA) * k
            u[52] = g.x; u[53] = g.y; u[54] = g.z
        }
        u[52] *= s; u[53] *= s                                   // glide
        for i in blobs.indices { blobs[i].x *= s; blobs[i].y *= s; blobs[i].z *= s }
        for i in bubbles.indices { bubbles[i].x *= s; bubbles[i].y *= s; bubbles[i].z *= s }
        for i in bx.indices { bx[i].z *= s; bx[i].w *= s }
        u[15] = Float(view.window?.screen.currentEDRHeadroom ?? 1)
        u[30] = Float(blobs.count); u[31] = Float(min(bubbles.count, bx.count))
        if blobs.isEmpty { blobs.append(SIMD4(-1e5, -1e5, 1, 0)) }
        if bubbles.isEmpty { bubbles.append(SIMD4(-1e5, -1e5, 1, 100)) }
        while bx.count < bubbles.count { bx.append(SIMD4(0, 0, 0, 0)) }

        // the small soft-terms textures, sized to the drawable
        let lw = max(1, (Int(ds.width) + fieldDiv - 1) / fieldDiv), lh = max(1, (Int(ds.height) + fieldDiv - 1) / fieldDiv)
        if fieldA?.width != lw || fieldA?.height != lh, let dev = view.device {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: lw, height: lh, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
            fieldA = dev.makeTexture(descriptor: td); fieldB = dev.makeTexture(descriptor: td)
        }
        u[33] = Float(ds.width) / Float(lw)
        guard let fieldPipeline, let fieldA, let fieldB, let cb = queue.makeCommandBuffer() else { return }

        let fp = MTLRenderPassDescriptor()
        fp.colorAttachments[0].texture = fieldA; fp.colorAttachments[0].loadAction = .dontCare; fp.colorAttachments[0].storeAction = .store
        fp.colorAttachments[1].texture = fieldB; fp.colorAttachments[1].loadAction = .dontCare; fp.colorAttachments[1].storeAction = .store
        if let fe = cb.makeRenderCommandEncoder(descriptor: fp) {
            fe.setRenderPipelineState(fieldPipeline)
            u.withUnsafeBytes { fe.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
            blobs.withUnsafeBytes { fe.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
            fe.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            fe.endEncoding()
        }

        var froze = false
        if freezeReq {
            freezeReq = false
            if freezeTex?.width != Int(ds.width) || freezeTex?.height != Int(ds.height), let dev = view.device {
                let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: view.colorPixelFormat, width: Int(ds.width), height: Int(ds.height), mipmapped: false)
                td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
                freezeTex = dev.makeTexture(descriptor: td)
            }
            if let ft = freezeTex {
                let zp = MTLRenderPassDescriptor()
                zp.colorAttachments[0].texture = ft; zp.colorAttachments[0].loadAction = .dontCare; zp.colorAttachments[0].storeAction = .store
                if let ze = cb.makeRenderCommandEncoder(descriptor: zp) {
                    ze.setRenderPipelineState(pipeline)
                    ze.setFragmentTexture(fieldA, index: 0); ze.setFragmentTexture(fieldB, index: 1); ze.setFragmentTexture(sceneTex ?? blankTex, index: 2)
                    u.withUnsafeBytes { ze.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
                    blobs.withUnsafeBytes { ze.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
                    bubbles.withUnsafeBytes { ze.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
                    bx.withUnsafeBytes { ze.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3) }
                    ze.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    drawFrame(ze, u)                                  // the kept picture holds the old lamp too
                    ze.endEncoding()
                    freezeT0 = now; froze = true
                    if let n = frameNext { frameTex = n; frameRect = frameRectNext; frameNext = nil }   // now the new lamp can come in underneath
                }
            }
        }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { cb.commit(); return }
        // the frame a dissolve starts: this picture was just drawn into the kept copy, so show that (one render, not two)
        if froze, let fz = freezePipeline, let ft = freezeTex {
            var one: Float = 1
            enc.setRenderPipelineState(fz); enc.setFragmentTexture(ft, index: 0); enc.setFragmentBytes(&one, length: 4, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cb.present(drawable); cb.commit()
            if !freezeHold { js?("window.__lullFrozen && window.__lullFrozen()") }   // the page starts its frame's melt now, in step
            return
        }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(fieldA, index: 0); enc.setFragmentTexture(fieldB, index: 1); enc.setFragmentTexture(sceneTex ?? blankTex, index: 2)
        u.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        blobs.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        bubbles.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
        bx.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3) }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        drawFrame(enc, u)
        if freezeHold, now > holdDeadline { waitScene = false; waitFrame = false; releaseHold() }              // the room never came: melt anyway
        let fk = freezeHold ? 0 : (now - freezeT0) / freezeDur
        if fk < 1, let fz = freezePipeline, let ft = freezeTex, ft.width == Int(ds.width) {
            var a = Float(1 - fk * fk * (3 - 2 * fk))              // smooth melt from the old picture
            enc.setRenderPipelineState(fz)
            enc.setFragmentTexture(ft, index: 0)
            enc.setFragmentBytes(&a, length: 4, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        enc.endEncoding()
        cb.addCompletedHandler { [weak self] cb in
            let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000
            DispatchQueue.main.async { self?.gpuSample(ms) }
        }
        cb.present(drawable)
        cb.commit()
        #if DEBUG
        hudN += 1; hudAcc += realDT
        if hudAcc > 0.5 {
            hud.text = String(format: "metal %.0f fps · gpu %.1f ms · res %.0f%% · page %.0f Hz · lead %.0f ms · holds %d · snaps %d",
                              Double(hudN) / hudAcc, gpuMS, quality * 100, 1 / pageDT, (newest.t - showT) * 1000, holds, snaps)
            hudN = 0; hudAcc = 0; holds = 0; snaps = 0
        }
        #endif
    }

    private func holdCount() {
        #if DEBUG
        holds += 1
        #endif
    }
    private func snapCount() {
        #if DEBUG
        snaps += 1
        #endif
    }

    /// Keep the GPU inside the frame budget: ease resolution down when it's tight, back up when there's room.
    private func gpuSample(_ ms: Double) {
        guard ms > 0, ms < 200, let v = view else { return }
        let now = CACurrentMediaTime(), dt = min(0.1, now - lastSample); lastSample = now
        gpuMS += (ms - gpuMS) * 0.1
        let budget = 1000.0 / Double(max(v.preferredFramesPerSecond, 30))
        lockFor -= dt
        if lockFor > 0 { return }
        if gpuMS > budget * 0.75, quality > 0.7 {
            quality = max(0.7, quality - 0.05); lockFor = 1.5; fastFor = 0; applySize()
        } else if gpuMS < budget * 0.45, quality < 1 {
            fastFor += dt
            if fastFor > 4 { quality = min(1, quality + 0.05); lockFor = 3; fastFor = 0; applySize() }
        } else { fastFor = 0 }
    }
}
