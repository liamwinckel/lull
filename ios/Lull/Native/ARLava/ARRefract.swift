import ARKit
import Metal
import RealityKit
import UIKit

/// The camera's picture as a texture the lamp's liquid can look through (see ARRefract.metal).
/// Refreshed every frame from ARKit's camera image, turned the way the screen shows it.
@available(iOS 18.0, *)
final class RoomTexture {
    let texture: TextureResource
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipe: MTLComputePipelineState
    private let drawables: TextureResource.DrawableQueue
    private var cache: CVMetalTextureCache?

    init?(width: Int, height: Int) {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(),
              let lib = dev.makeDefaultLibrary(), let fn = lib.makeFunction(name: "lullCamToRGB"),
              let p = try? dev.makeComputePipelineState(function: fn) else { return nil }
        device = dev; queue = q; pipe = p
        let d = TextureResource.DrawableQueue.Descriptor(pixelFormat: .rgba8Unorm, width: width, height: height,
                                                         usage: [.shaderRead, .shaderWrite, .renderTarget], mipmapsMode: .none)
        guard let dq = try? TextureResource.DrawableQueue(d) else { return nil }
        dq.allowsNextDrawableTimeout = false
        drawables = dq
        // starts as a dim room until the camera's first picture arrives
        let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        ctx?.setFillColor(UIColor(white: 0.12, alpha: 1).cgColor); ctx?.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        guard let img = ctx?.makeImage(), let t = try? TextureResource.generate(from: img, options: .init(semantic: .raw)) else { return nil }
        texture = t
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache)
    }

    private var attached = false

    /// Copies this camera frame in, as seen on a screen of this size and orientation.
    func update(_ frame: ARFrame, viewport: CGSize, orientation: UIInterfaceOrientation) {
        guard let cache, let drawable = try? drawables.nextDrawable() else { return }
        if !attached { texture.replace(withDrawables: drawables); attached = true }
        let px = frame.capturedImage
        func plane(_ i: Int, _ f: MTLPixelFormat) -> MTLTexture? {
            var t: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, px, nil, f, CVPixelBufferGetWidthOfPlane(px, i), CVPixelBufferGetHeightOfPlane(px, i), i, &t)
            return t.flatMap(CVMetalTextureGetTexture)
        }
        guard let yT = plane(0, .r8Unorm), let cT = plane(1, .rg8Unorm),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return }
        let t = frame.displayTransform(for: orientation, viewportSize: viewport).inverted()   // screen → camera picture
        var xf = simd_float3x3(SIMD3(Float(t.a), Float(t.b), 0), SIMD3(Float(t.c), Float(t.d), 0), SIMD3(Float(t.tx), Float(t.ty), 1))
        enc.setComputePipelineState(pipe)
        enc.setTexture(yT, index: 0); enc.setTexture(cT, index: 1); enc.setTexture(drawable.texture, index: 2)
        enc.setBytes(&xf, length: MemoryLayout<simd_float3x3>.stride, index: 0)
        let w = drawable.texture.width, h = drawable.texture.height
        enc.dispatchThreadgroups(MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        cb.addCompletedHandler { _ in drawable.present() }
        cb.commit()
    }
}
