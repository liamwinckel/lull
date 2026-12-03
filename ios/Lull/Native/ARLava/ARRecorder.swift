import AVFoundation
import Metal
import Photos
import RealityKit
import UIKit

/// Records what the AR view draws (the lamp in your room, without the buttons) to a video in Photos.
@available(iOS 18.0, *)
final class ARRecorder {
    private weak var arView: ARView?
    private let q = DispatchQueue(label: "lull.ar.rec")
    private var pipe: MTLComputePipelineState?
    private var cache: CVMetalTextureCache?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var url: URL?
    private var started = false, stopping = false
    private var t0: TimeInterval = 0
    private(set) var isRecording = false

    init(_ v: ARView) { arView = v }

    func start() {
        guard let v = arView, !isRecording, let dev = MTLCreateSystemDefaultDevice() else { return }
        if pipe == nil, let fn = dev.makeDefaultLibrary()?.makeFunction(name: "lullFrameToVideo") { pipe = try? dev.makeComputePipelineState(function: fn) }
        if cache == nil { CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache) }
        guard pipe != nil, cache != nil else { return }
        isRecording = true; started = false; stopping = false; writer = nil
        v.renderCallbacks.postProcess = { [weak self] ctx in self?.frame(ctx) }
    }

    /// Stops and saves to Photos; done(true) once it's there.
    func stop(_ done: @escaping (Bool) -> Void) {
        guard isRecording else { done(false); return }
        isRecording = false
        arView?.renderCallbacks.postProcess = nil
        q.async { [self] in
            stopping = true
            guard let w = writer, let i = input, let url, started else {
                // let go before a single frame: nothing to keep
                if let w = writer, w.status == .writing { w.cancelWriting() }
                if let url { try? FileManager.default.removeItem(at: url) }
                writer = nil; DispatchQueue.main.async { done(false) }; return
            }
            i.markAsFinished()
            w.finishWriting {
                guard w.status == .completed else { DispatchQueue.main.async { done(false) }; return }
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
                    guard st == .authorized || st == .limited else { DispatchQueue.main.async { done(false) }; return }
                    PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url) }) { ok, _ in
                        try? FileManager.default.removeItem(at: url)
                        DispatchQueue.main.async { done(ok) }
                    }
                }
            }
        }
    }

    private func setUp(_ w: Int, _ h: Int) -> Bool {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("Lull-\(UUID().uuidString).mov")
        guard let wr = try? AVAssetWriter(outputURL: u, fileType: .mov) else { return false }
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: w * h * 6],
        ])
        inp.expectsMediaDataInRealTime = true
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: inp, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        guard wr.canAdd(inp) else { return false }
        wr.add(inp)
        guard wr.startWriting() else { return false }
        writer = wr; input = inp; adaptor = ad; url = u
        return true
    }

    private func frame(_ ctx: ARView.PostProcessContext) {
        // the picture still has to reach the screen
        if let b = ctx.commandBuffer.makeBlitCommandEncoder() { b.copy(from: ctx.sourceColorTexture, to: ctx.targetColorTexture); b.endEncoding() }
        guard isRecording, let pipe, let cache else { return }
        let src = ctx.sourceColorTexture
        // at most 1920 on the long side, even sizes for the encoder
        let k = min(1, 1920 / Double(max(src.width, src.height)))
        let w = Int(Double(src.width) * k) & ~1, h = Int(Double(src.height) * k) & ~1
        if writer == nil {
            guard setUp(w, h) else { isRecording = false; return }
        }
        guard let pool = adaptor?.pixelBufferPool else { return }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { return }
        var ct: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &ct)
        guard let ct, let dst = CVMetalTextureGetTexture(ct), let enc = ctx.commandBuffer.makeComputeCommandEncoder() else { return }
        var encode: UInt32 = {
            switch src.pixelFormat {
            case .bgra8Unorm, .rgba8Unorm: return 0
            default: return 1                                 // sRGB-format or float sources hold linear colour
            }
        }()
        enc.setComputePipelineState(pipe)
        enc.setTexture(src, index: 0); enc.setTexture(dst, index: 1)
        enc.setBytes(&encode, length: 4, index: 0)
        enc.dispatchThreadgroups(MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        let t = ctx.time
        ctx.commandBuffer.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            self.q.async {
                _ = ct
                guard !self.stopping, let inp = self.input, let ad = self.adaptor, let wr = self.writer, wr.status == .writing else { return }
                if !self.started { wr.startSession(atSourceTime: .zero); self.t0 = t; self.started = true }
                guard inp.isReadyForMoreMediaData else { return }
                ad.append(pb, withPresentationTime: CMTime(seconds: t - self.t0, preferredTimescale: 600))
            }
        }
    }
}
