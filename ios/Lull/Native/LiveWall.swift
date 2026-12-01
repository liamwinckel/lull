import AVFoundation
import CoreImage
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers
import WebKit

/// "Save as wallpaper" (Premium): films a few seconds of the user's lava, full screen, and saves it to Photos
/// as a Live Photo. Set as the Lock Screen wallpaper, it swirls each time the phone wakes, then rests on the still.
/// The still is also a sharp, full-resolution photo, so it works as a static or spatial-scene wallpaper too.
///
/// A Live Photo is a photo + a short .mov tied together by a shared content identifier:
///  - the photo carries it in its MakerApple dictionary (key "17")
///  - the movie carries it as QuickTime metadata, plus a timed "still-image-time" marker on the key frame.
@MainActor
final class LiveWall {
    static let shared = LiveWall()
    private(set) var busy = false
    var onState: ((String) -> Void)?

    private let width: CGFloat = 1080
    private let captureSeconds = 2.6      // real time filmed…
    private let stretch = 1.25            // …played back a little slower, so the motion reads as calm (and wallpaper-friendly)
    private let ci = CIContext(options: [.useSoftwareRenderer: false])

    func save(from web: WKWebView) async {
        guard !busy else { return }
        busy = true; defer { busy = false }

        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else { onState?("denied"); return }

        onState?("filming")
        await run(web, "window.__lullCapture && window.__lullCapture(true,'wall')")
        try? await Task.sleep(nanoseconds: 650_000_000)        // let the controls fade away
        let id = UUID().uuidString
        let files = await film(web, id: id)
        await run(web, "window.__lullCapture && window.__lullCapture(false)")

        guard let files else { onState?("failed"); return }
        onState?("saving")
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let r = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions(); o.shouldMoveFile = true
                r.addResource(with: .photo, fileURL: files.photo, options: o)
                r.addResource(with: .pairedVideo, fileURL: files.movie, options: o)
            }
            onState?("saved")
        } catch {
            onState?("failed")
        }
        try? FileManager.default.removeItem(at: files.photo)
        try? FileManager.default.removeItem(at: files.movie)
    }

    // MARK: filming

    private func film(_ web: WKWebView, id: String) async -> (photo: URL, movie: URL)? {
        let b = web.bounds
        guard b.width > 0 else { return nil }
        // even pixel sizes at the phone's own shape, e.g. 1080 x 2340
        let w = width, h = (width * b.height / b.width / 2).rounded() * 2
        let size = CGSize(width: w, height: h)

        let tmp = FileManager.default.temporaryDirectory
        let movURL = tmp.appendingPathComponent("lull-\(id).mov"), jpgURL = tmp.appendingPathComponent("lull-\(id).jpg")
        try? FileManager.default.removeItem(at: movURL)

        guard let writer = try? AVAssetWriter(outputURL: movURL, fileType: .mov) else { return nil }
        writer.metadata = [
            item("com.apple.quicktime.content.identifier", id as NSString, kCMMetadataBaseDataType_UTF8 as String),
            item("com.apple.quicktime.live-photo.auto", NSNumber(value: 1), kCMMetadataBaseDataType_UInt8 as String),
            item("com.apple.quicktime.live-photo.vitality-score", NSNumber(value: Float(1)), kCMMetadataBaseDataType_Float32 as String),
            item("com.apple.quicktime.live-photo.vitality-scoring-version", NSNumber(value: Int64(4)), kCMMetadataBaseDataType_SInt64 as String),
        ]
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(w), AVVideoHeightKey: Int(h),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ])
        video.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(w), kCVPixelBufferHeightKey as String: Int(h),
        ])
        guard let stillMeta = stillTimeInput(), writer.canAdd(video), writer.canAdd(stillMeta.input) else { return nil }
        writer.add(video); writer.add(stillMeta.input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        // the key photo sits in the middle of the clip, like a camera Live Photo
        let total = captureSeconds * stretch
        let stillTime = CMTime(seconds: total / 2, preferredTimescale: 600)
        stillMeta.adaptor.append(AVTimedMetadataGroup(
            items: [item("com.apple.quicktime.still-image-time", NSNumber(value: Int8(-1)), kCMMetadataBaseDataType_SInt8 as String)],
            timeRange: CMTimeRange(start: stillTime, duration: CMTime(value: 1, timescale: 30))))
        stillMeta.input.markAsFinished()

        let config = WKSnapshotConfiguration()
        config.rect = b
        config.snapshotWidth = NSNumber(value: Double(w / UIScreen.main.scale))
        config.afterScreenUpdates = false

        // frames are stamped by when they were really filmed (stretched), so the lava keeps its true, smooth pace
        let t0 = CACurrentMediaTime()
        var lastT = -1.0, frames = 0, still: CIImage?, stillGap = Double.infinity
        let step = 1.0 / 30
        while true {
            let el = CACurrentMediaTime() - t0
            if el >= captureSeconds { break }
            guard let img = await snapshot(web, config) else { continue }
            let t = (CACurrentMediaTime() - t0) * stretch
            if t - lastT < step * 0.5 { continue }
            let frame = fit(img, size)
            while !video.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 3_000_000) }
            if let pb = pixelBuffer(frame, size: size, pool: adaptor.pixelBufferPool) {
                adaptor.append(pb, withPresentationTime: CMTime(seconds: t, preferredTimescale: 600))
                lastT = t; frames += 1
                let gap = abs(t - stillTime.seconds)
                if gap < stillGap { stillGap = gap; still = frame }
            }
            let next = t0 + Double(frames) * step / stretch
            let now = CACurrentMediaTime()
            if next > now { try? await Task.sleep(nanoseconds: UInt64((next - now) * 1_000_000_000)) }
        }
        video.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: max(lastT + step, total), preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed, frames > 20, let still, writePhoto(still, id: id, to: jpgURL) else {
            try? FileManager.default.removeItem(at: movURL)
            return nil
        }
        return (jpgURL, movURL)
    }

    private func stillTimeInput() -> (input: AVAssetWriterInput, adaptor: AVAssetWriterInputMetadataAdaptor)? {
        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8 as String,
        ]
        var desc: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc)
        guard let desc else { return nil }
        let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
        return (input, AVAssetWriterInputMetadataAdaptor(assetWriterInput: input))
    }

    private func item(_ key: String, _ value: NSCopying & NSObjectProtocol, _ type: String) -> AVMetadataItem {
        let m = AVMutableMetadataItem()
        m.keySpace = .quickTimeMetadata
        m.key = key as NSString
        m.value = value
        m.dataType = type
        return m
    }

    /// The key photo: full resolution JPEG, tagged with the same identifier so Photos pairs it with the movie.
    private func writePhoto(_ img: CIImage, id: String, to url: URL) -> Bool {
        guard let cg = ci.createCGImage(img, from: img.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        let props: [CFString: Any] = [
            kCGImagePropertyMakerAppleDictionary: ["17": id],
            kCGImageDestinationLossyCompressionQuality: 0.95,
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    private func snapshot(_ web: WKWebView, _ config: WKSnapshotConfiguration) async -> UIImage? {
        await withCheckedContinuation { c in web.takeSnapshot(with: config) { img, _ in c.resume(returning: img) } }
    }

    /// scale the snapshot to exactly the output size (fills, cropping any sliver)
    private func fit(_ img: UIImage, _ size: CGSize) -> CIImage {
        guard let cg = img.cgImage else { return CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)) }
        var c = CIImage(cgImage: cg)
        let s = max(size.width / c.extent.width, size.height / c.extent.height)
        c = c.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let x = c.extent.minX + (c.extent.width - size.width) / 2, y = c.extent.minY + (c.extent.height - size.height) / 2
        return c.cropped(to: CGRect(x: x, y: y, width: size.width, height: size.height))
            .transformed(by: CGAffineTransform(translationX: -x, y: -y))
    }

    private func pixelBuffer(_ img: CIImage, size: CGSize, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) }
        if pb == nil {
            CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferCGImageCompatibilityKey: true] as CFDictionary, &pb)
        }
        guard let pb else { return nil }
        ci.render(img, to: pb)
        return pb
    }

    private func run(_ web: WKWebView, _ js: String) async {
        await withCheckedContinuation { c in web.evaluateJavaScript(js) { _, _ in c.resume() } }
    }
}
