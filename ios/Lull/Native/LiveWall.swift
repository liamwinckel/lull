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
/// movie (`LiveTemplate.mov`). Its metadata tracks are spliced verbatim into our movie by `LiveMux`, our lava
/// replaces its picture, and the clip is the template's length. The photo is a HEIC tagged with the same id.
@MainActor
final class LiveWall {
    static let shared = LiveWall()
    private(set) var busy = false
    var onState: ((String) -> Void)?

    private let size = CGSize(width: 1080, height: 1920)
    private let fps = 60.0               // like the Live Photos iOS accepts as moving wallpapers: 1 s at 60 fps
    private let clipSeconds = 1.0
    private let stillAt = 0.5
    // A scripted take's key-photo moment. iOS plays a Live Photo wallpaper only up to this marker, then fades to the
    // photo, so the take lands on its key frame here (and that frame is the photo): the fade is seamless.
    private let scriptedStillAt = 0.9
    private let slow = 1.0 / 3.0          // a gentle time-lapse: ~3 s of lava packed into the 1 s clip, so iOS sees real motion
    private let ci = CIContext(options: [.useSoftwareRenderer: false])

    private var template: URL? { Bundle.main.url(forResource: "LiveTemplate", withExtension: "mov") }

    /// Live wallpaper presets (the lamp scripts the blobs' motion, see `LW` in index.html). "lamp" films the lava as it is.
    static let presets: Set<String> = ["lamp", "pour", "rise", "pop", "drift"]

    func save(from web: WKWebView, preset: String = "lamp") async {
        guard !busy else { return }
        busy = true; defer { busy = false }

        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else { onState?("denied"); return }
        let preset = Self.presets.contains(preset) ? preset : "lamp"

        // 1 second (the length of the camera metadata template iOS accepts). "My lamp": key photo at the middle, where
        // the template's still marker is. A scripted take builds to a composed key frame at 0.9 s and the marker is
        // moved there, so the Lock Screen plays the whole take and rests on exactly the picture it ends with.
        let clip = clipSeconds

        onState?("filming")
        await run(web, "window.__lullCapture && window.__lullCapture(true,'wall')")
        // the crop the movie uses (centre 9:16 of the screen), so the take can place its action, e.g. at the Island
        let b = web.bounds, cropH = min(b.height, b.width * 16 / 9), cropY = (b.height - cropH) / 2
        var scripted = false
        if preset != "lamp" {
            scripted = await eval(web, String(format: "window.__lullChoreo ? window.__lullChoreo('%@', %.2f, %.2f) : 0", preset, cropY, cropH)) == 1
        }
        let still = scripted ? scriptedStillAt : stillAt
        stillFrame = Int((still * fps).rounded())
        // let the controls fade away (and a scripted take swap in its first frame, out of sight)
        try? await Task.sleep(nanoseconds: scripted ? 850_000_000 : 650_000_000)
        if scripted { await run(web, String(format: "window.__lullChoreoGo && window.__lullChoreoGo(%.3f)", still / slow)) }
        let id = UUID().uuidString
        let tmp = FileManager.default.temporaryDirectory
        let raw = tmp.appendingPathComponent("lull-raw-\(id).mov")
        let filmed = await film(web, to: raw, seconds: clip)
        await run(web, "window.__lullCapture && window.__lullCapture(false); window.__lullChoreoEnd && window.__lullChoreoEnd()")
        guard let keyFrame = filmed else { onState?("failed"); return }

        onState?("saving")
        let movie = tmp.appendingPathComponent("lull-\(id).mov"), photo = tmp.appendingPathComponent("lull-\(id).heic")
        let okMovie = await compose(video: raw, id: id, to: movie, stillAt: scripted ? still : nil)
        try? FileManager.default.removeItem(at: raw)
        guard okMovie, writePhoto(keyFrame, id: id, to: photo) else { onState?("failed"); return }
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

    private func compose(video: URL, id: String, to out: URL, stillAt marker: Double? = nil) async -> Bool {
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
                        "com.apple.quicktime.full-frame-rate-playback-intent", "com.apple.quicktime.make", "com.apple.quicktime.model"]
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
        let pairs: [(AVAssetWriterInput, AVAssetReaderTrackOutput)] = [(vIn, vOut)]
        let readers: [AVAssetReader] = [vReader]

        // a silent stereo sound track, as Live Photos have (track 2, after the video, like the camera)
        let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 64000,
        ])
        audioIn.expectsMediaDataInRealTime = false
        let hasAudio = writer.canAdd(audioIn)
        if hasAudio { writer.add(audioIn) }

        // the camera's metadata tracks are spliced in verbatim after writing (LiveMux). Without a template, fall
        // back to a plain still-image-time marker (motion may be refused, the photo still works).
        if template == nil, let st = stillTimeInput(), writer.canAdd(st.input) { writer.add(st.input); pendingStill = st }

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

        let silence = hasAudio ? SilenceBox(input: audioIn, seconds: clipSeconds) : nil
        await withTaskGroup(of: Void.self) { group in
            for (inp, outp) in pairs {
                let box = PumpBox(input: inp, output: outp, retime: nil)
                group.addTask { await box.pump() }
            }
            if let silence { group.addTask { await silence.run() } }
        }
        await writer.finishWriting()
        guard writer.status == .completed else { return false }
        if let t = template {
            let ok = await Task.detached(priority: .userInitiated) { LiveMux.addTemplateTracks(from: t, to: out, stillAt: marker) }.value
            guard ok else { return false }
        }
        return true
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

    private func eval(_ web: WKWebView, _ js: String) async -> Int {
        await withCheckedContinuation { c in web.evaluateJavaScript(js) { v, _ in c.resume(returning: (v as? NSNumber)?.intValue ?? 0) } }
    }

    // MARK: warm-up

    private var warmed = false
    /// The first save used to stall the app for a moment (and crackle the sound): the HEVC encoder, the AAC encoder,
    /// Core Image and the template were all set up at once, mid-take. This does that set-up once, quietly, in the
    /// background (at launch, and again when the wallpaper picker opens if it hasn't run yet).
    func warmUp() {
        guard !warmed else { return }
        warmed = true
        let size = size, ci = ci, template = template
        Task.detached(priority: .utility) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("lull-warm-\(UUID().uuidString).mov")
            defer { try? FileManager.default.removeItem(at: url) }
            if let t = template { _ = try? Data(contentsOf: t, options: .mappedIfSafe); _ = try? await AVURLAsset(url: t).load(.metadata) }
            guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 10_000_000],
            ])
            v.expectsMediaDataInRealTime = true
            let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
            ])
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 64000,
            ])
            guard w.canAdd(v) else { return }
            w.add(v); if w.canAdd(a) { w.add(a) }
            guard w.startWriting() else { return }
            w.startSession(atSourceTime: .zero)
            let img = CIImage(color: CIColor(red: 0.1, green: 0.02, blue: 0.04)).cropped(to: CGRect(origin: .zero, size: size))
            for i in 0..<3 {
                var pb: CVPixelBuffer?
                if let pool = ad.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) }
                guard let pb else { break }
                ci.render(img, to: pb)
                while !v.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 2_000_000) }
                ad.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 60))
            }
            v.markAsFinished(); a.markAsFinished()
            await w.finishWriting()
        }
    }
}

enum Retime { case scale(Double), at(CMTime) }

/// Copies one track's samples from a reader output to a writer input, off the main thread (optionally retimed).
private final class PumpBox: @unchecked Sendable {
    let input: AVAssetWriterInput, output: AVAssetReaderTrackOutput, retime: Retime?
    init(input: AVAssetWriterInput, output: AVAssetReaderTrackOutput, retime: Retime?) { self.input = input; self.output = output; self.retime = retime }
    private func adjust(_ s: CMSampleBuffer) -> CMSampleBuffer {
        guard let retime else { return s }
        var t = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(s), presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(s),
                                   decodeTimeStamp: .invalid)
        switch retime {
        case .scale(let k):
            t.presentationTimeStamp = CMTime(seconds: t.presentationTimeStamp.seconds * k, preferredTimescale: 60000)
            if t.duration.isValid { t.duration = CMTime(seconds: t.duration.seconds * k, preferredTimescale: 60000) }
        case .at(let at):
            t.presentationTimeStamp = at
            t.duration = CMTime(value: 1, timescale: 600)
        }
        // without a decode time the writer packs the samples from 0, losing their place (the still marker landed at 0 s)
        t.decodeTimeStamp = t.presentationTimeStamp
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: s, sampleTimingEntryCount: 1, sampleTimingArray: &t, sampleBufferOut: &out)
        return out ?? s
    }
    func pump() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let q = DispatchQueue(label: "lull.livewall.pump")
            var done = false
            input.requestMediaDataWhenReady(on: q) {
                while self.input.isReadyForMoreMediaData, !done {
                    if let s = self.output.copyNextSampleBuffer() {
                        self.input.append(self.adjust(s))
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

/// Feeds a writer input `seconds` of silent 44.1 kHz stereo PCM (the writer encodes it to AAC).
private final class SilenceBox: @unchecked Sendable {
    let input: AVAssetWriterInput, frames: Int
    init(input: AVAssetWriterInput, seconds: Double) { self.input = input; self.frames = Int(44100 * seconds) }
    private func buffer(at start: Int, count: Int) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                               mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
                                               mBitsPerChannel: 16, mReserved: 0)
        var fmt: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &fmt)
        let bytes = count * 4
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let fmt, let block else { return nil }
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: count,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 44100),
                                                             packetDescriptions: nil, sampleBufferOut: &sb)
        return sb
    }
    func run() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let q = DispatchQueue(label: "lull.livewall.silence")
            var pos = 0, done = false
            input.requestMediaDataWhenReady(on: q) {
                while self.input.isReadyForMoreMediaData, !done {
                    if pos >= self.frames {
                        done = true; self.input.markAsFinished(); c.resume(); break
                    }
                    let n = min(1024, self.frames - pos)
                    if let b = self.buffer(at: pos, count: n) { self.input.append(b) }
                    pos += n
                }
            }
        }
    }
}
