import AVFoundation
import CoreImage
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers
import WebKit

/// "Save as wallpaper" (Premium): films the user's lava and saves it to Photos as a Live Photo that iOS will
/// accept as a *moving* Lock Screen wallpaper.
///
/// iOS only allows motion on wallpaper Live Photos that look like they came from the iPhone camera:
///  - a 1080 × 1920 movie, and
///  - the camera's timed metadata tracks (live-photo-info, still-image-time) alongside the video.
/// We can't write live-photo-info ourselves (it's a private format), so the app carries a template: a Live Photo
/// movie shot on Liam's own iPhone (`LiveTemplate.mov`). Its metadata tracks are copied into our movie, our
/// lava replaces its picture, and the clip is the template's length. The photo is a HEIC tagged with the same id.
@MainActor
final class LiveWall {
    static let shared = LiveWall()
    private(set) var busy = false
    var onState: ((String) -> Void)?

    private let size = CGSize(width: 1080, height: 1920)
    private let fps = 30.0
    private let slow = 1.25               // played back a little slower than filmed, so the motion reads as calm
    private let ci = CIContext(options: [.useSoftwareRenderer: false])

    private var template: URL? { Bundle.main.url(forResource: "LiveTemplate", withExtension: "mov") }

    func save(from web: WKWebView) async {
        guard !busy else { return }
        busy = true; defer { busy = false }

        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else { onState?("denied"); return }

        // the clip runs as long as the template's camera metadata (an iPhone Live Photo is ~1.5–3 s)
        var clip = 2.5
        stillFrame = nil
        if let t = template {
            let a = AVURLAsset(url: t)
            if let d = try? await a.load(.duration), d.seconds > 0.5 { clip = min(3.5, d.seconds) }
            // where the camera put its still image: the start of the one-sample metadata track
            if let tracks = try? await a.loadTracks(withMediaType: .metadata) {
                for tr in tracks {
                    if let r = try? await tr.load(.timeRange), r.duration.seconds < 0.05, r.start.seconds > 0 {
                        stillFrame = Int((r.start.seconds * fps).rounded())
                    }
                }
            }
        }

        onState?("filming")
        await run(web, "window.__lullCapture && window.__lullCapture(true,'wall')")
        try? await Task.sleep(nanoseconds: 650_000_000)        // let the controls fade away
        let id = UUID().uuidString
        let tmp = FileManager.default.temporaryDirectory
        let raw = tmp.appendingPathComponent("lull-raw-\(id).mov")
        let filmed = await film(web, to: raw, seconds: clip)
        await run(web, "window.__lullCapture && window.__lullCapture(false)")
        guard let still = filmed else { onState?("failed"); return }

        onState?("saving")
        let movie = tmp.appendingPathComponent("lull-\(id).mov"), photo = tmp.appendingPathComponent("lull-\(id).heic")
        let okMovie = await compose(video: raw, id: id, to: movie)
        try? FileManager.default.removeItem(at: raw)
        guard okMovie, writePhoto(still, id: id, to: photo) else { onState?("failed"); return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let r = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions(); o.shouldMoveFile = true
                r.addResource(with: .photo, fileURL: photo, options: o)
                r.addResource(with: .pairedVideo, fileURL: movie, options: o)
            }
            onState?("saved")
        } catch {
            onState?("failed")
        }
        try? FileManager.default.removeItem(at: photo)
        try? FileManager.default.removeItem(at: movie)
    }

    // MARK: 1 — film the lava (video only), 1080 × 1920, returning the key frame

    private var stillFrame: Int?

    private func film(_ web: WKWebView, to url: URL, seconds: Double) async -> CIImage? {
        let b = web.bounds
        guard b.width > 0 else { return nil }
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,                  // like the camera
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 10_000_000],
        ])
        video.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        guard writer.canAdd(video) else { return nil }
        writer.add(video)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        // the centre 9:16 of the screen (a 1080 × 1920 wallpaper crops the phone's taller screen top and bottom)
        let cropH = min(b.height, b.width * 16 / 9)
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: (b.height - cropH) / 2, width: b.width, height: cropH)
        config.snapshotWidth = NSNumber(value: Double(size.width / UIScreen.main.scale))
        config.afterScreenUpdates = false

        // frames on an even 30 fps timeline; each is filmed at its real moment (÷ slow) so the pace stays true
        let total = Int((seconds * fps).rounded())
        // the key photo is the frame at the camera template's still-image moment (0.675 s in Liam's), else the middle
        let mid = min(total - 1, stillFrame ?? total / 2)
        let t0 = CACurrentMediaTime()
        var still: CIImage?, last: CIImage?
        for i in 0..<total {
            let due = t0 + Double(i) / fps / slow
            let now = CACurrentMediaTime()
            if due > now { try? await Task.sleep(nanoseconds: UInt64((due - now) * 1_000_000_000)) }
            var frame = last
            if let img = await snapshot(web, config) { frame = fit(img) }
            guard let frame else { continue }
            last = frame
            while !video.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 2_000_000) }
            if let pb = pixelBuffer(frame, pool: adaptor.pixelBufferPool) {
                adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
            }
            if i == mid { still = frame }
        }
        video.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(total), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        guard writer.status == .completed else { return nil }
        return still
    }

    // MARK: 2 — the final movie: our video + the camera's metadata tracks + our content identifier

    private func compose(video: URL, id: String, to out: URL) async -> Bool {
        try? FileManager.default.removeItem(at: out)
        let vAsset = AVURLAsset(url: video)
        guard let vTrack = try? await vAsset.loadTracks(withMediaType: .video).first,
              let vFormats = try? await vTrack.load(.formatDescriptions),
              let writer = try? AVAssetWriter(outputURL: out, fileType: .mov),
              let vReader = try? AVAssetReader(asset: vAsset) else { return false }
        var meta: [AVMetadataItem] = [item("com.apple.quicktime.content.identifier", id as NSString, kCMMetadataBaseDataType_UTF8 as String)]
        // the camera's movie-level Live Photo notes, notably its "vitality" score (iOS uses it to decide whether a
        // Live Photo has wallpaper-worthy motion). Identity details (device, date, software) are left out.
        if let t = template, let top = try? await AVURLAsset(url: t).load(.metadata) {
            let keep = ["com.apple.quicktime.live-photo.vitality-score", "com.apple.quicktime.live-photo.vitality-scoring-version",
                        "com.apple.quicktime.full-frame-rate-playback-intent"]
            for m in top {
                let k = (m.key as? String) ?? m.identifier?.rawValue ?? ""
                if keep.contains(where: { k.hasSuffix($0) }) { meta.append(m) }
            }
        }
        writer.metadata = meta

        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)   // passthrough
        vReader.add(vOut)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vFormats.first)
        writer.add(vIn)
        var pairs: [(AVAssetWriterInput, AVAssetReaderTrackOutput)] = [(vIn, vOut)]
        var readers: [AVAssetReader] = [vReader]

        if let t = template {
            let mAsset = AVURLAsset(url: t)
            if let mTracks = try? await mAsset.loadTracks(withMediaType: .metadata), !mTracks.isEmpty,
               let mReader = try? AVAssetReader(asset: mAsset) {
                for tr in mTracks {
                    let o = AVAssetReaderTrackOutput(track: tr, outputSettings: nil)
                    guard mReader.canAdd(o) else { continue }
                    mReader.add(o)
                    let hint = try? await tr.load(.formatDescriptions).first
                    let i = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: hint)
                    guard writer.canAdd(i) else { continue }
                    writer.add(i)
                    pairs.append((i, o))
                }
                readers.append(mReader)
            }
        }
        if pairs.count == 1 {
            // no template: fall back to a plain still-image-time marker (motion may be refused, the photo still works)
            if let st = stillTimeInput(), writer.canAdd(st.input) { writer.add(st.input); pendingStill = st }
        }

        guard writer.startWriting() else { return false }
        for r in readers { r.startReading() }
        writer.startSession(atSourceTime: .zero)
        if let st = pendingStill {
            let dur = (try? await vAsset.load(.duration)) ?? CMTime(seconds: 2.5, preferredTimescale: 600)
            st.adaptor.append(AVTimedMetadataGroup(
                items: [item("com.apple.quicktime.still-image-time", NSNumber(value: Int8(-1)), kCMMetadataBaseDataType_SInt8 as String)],
                timeRange: CMTimeRange(start: CMTimeMultiplyByRatio(dur, multiplier: 1, divisor: 2), duration: CMTime(value: 1, timescale: 30))))
            st.input.markAsFinished()
            pendingStill = nil
        }

        await withTaskGroup(of: Void.self) { group in
            for (inp, outp) in pairs {
                let box = PumpBox(input: inp, output: outp)
                group.addTask { await box.pump() }
            }
        }
        await writer.finishWriting()
        return writer.status == .completed
    }
    private var pendingStill: (input: AVAssetWriterInput, adaptor: AVAssetWriterInputMetadataAdaptor)?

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

    /// The key photo: HEIC (like the camera), tagged with the same identifier so Photos pairs it with the movie.
    private func writePhoto(_ img: CIImage, id: String, to url: URL) -> Bool {
        guard let cg = ci.createCGImage(img, from: img.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil) else { return false }
        // the camera's Apple maker notes (from Liam's own Live Photo, carried in a tiny template JPEG), with our
        // content id and fresh per-photo ids. Among them is the note that marks a photo as a Live Photo's key frame.
        var maker: [String: Any] = ["17": id]
        if let u = Bundle.main.url(forResource: "LiveTemplatePhoto", withExtension: "jpg"),
           let src = CGImageSourceCreateWithURL(u as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let m = p[kCGImagePropertyMakerAppleDictionary] as? [String: Any] {
            maker = m
            maker["17"] = id
            for k in ["32", "43"] where maker[k] != nil { maker[k] = UUID().uuidString }
        }
        let props: [CFString: Any] = [
            kCGImagePropertyMakerAppleDictionary: maker,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFSoftware: "Lull"],
            kCGImageDestinationLossyCompressionQuality: 0.92,
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    private func snapshot(_ web: WKWebView, _ config: WKSnapshotConfiguration) async -> UIImage? {
        await withCheckedContinuation { c in web.takeSnapshot(with: config) { img, _ in c.resume(returning: img) } }
    }

    /// scale the snapshot to exactly 1080 × 1920 (fills, cropping any sliver)
    private func fit(_ img: UIImage) -> CIImage? {
        guard let cg = img.cgImage else { return nil }
        var c = CIImage(cgImage: cg)
        let s = max(size.width / c.extent.width, size.height / c.extent.height)
        c = c.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let x = c.extent.minX + (c.extent.width - size.width) / 2, y = c.extent.minY + (c.extent.height - size.height) / 2
        return c.cropped(to: CGRect(x: x, y: y, width: size.width, height: size.height))
            .transformed(by: CGAffineTransform(translationX: -x, y: -y))
    }

    private func pixelBuffer(_ img: CIImage, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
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

/// Copies one track's samples from a reader output to a writer input, off the main thread.
private final class PumpBox: @unchecked Sendable {
    let input: AVAssetWriterInput, output: AVAssetReaderTrackOutput
    init(input: AVAssetWriterInput, output: AVAssetReaderTrackOutput) { self.input = input; self.output = output }
    func pump() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let q = DispatchQueue(label: "lull.livewall.pump")
            var done = false
            input.requestMediaDataWhenReady(on: q) {
                while self.input.isReadyForMoreMediaData, !done {
                    if let s = self.output.copyNextSampleBuffer() {
                        self.input.append(s)
                    } else {
                        done = true
                        self.input.markAsFinished()
                        c.resume()
                    }
                }
            }
        }
    }
}
