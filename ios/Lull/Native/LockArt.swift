import AVFoundation
import CoreImage
import MediaPlayer
import UIKit
import WebKit

/// "Lock Screen lava" (Premium, iOS 26+): while Lull plays, the Lock Screen shows the user's own lava,
/// full screen, as now-playing animated artwork.
///
/// How the loop is made: Lull films ~12 s of the lamp (UI hidden), then folds the last 2 s back over the
/// start with a slow dissolve, so the 10 s clip loops with no visible jump. The clip is 3:4 (what iOS asks for).
@MainActor
final class LockArt {
    static let shared = LockArt()

    /// iOS only shows animated artwork from iOS 26, and only for keys it lists as supported.
    var supported: Bool {
        if #available(iOS 26.0, *) {
            let k = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
            return k.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) || k.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork)
        }
        return false
    }
    private(set) var enabled = UserDefaults.standard.bool(forKey: "lockArt.on") {
        didSet { UserDefaults.standard.set(enabled, forKey: "lockArt.on") }
    }
    private(set) var recording = false
    private(set) var artworkID = UserDefaults.standard.string(forKey: "lockArt.id") ?? ""
    private(set) var preview: UIImage?
    var onChange: (() -> Void)?

    private let fps: Int32 = 20
    private let captureSeconds = 12.0
    private let blendSeconds = 2.0
    private let size = CGSize(width: 540, height: 720)      // tall clip: the full-screen Lock Screen view
    private let sq = CGSize(width: 540, height: 540)        // square clip: the small artwork in the player
    private let ci = CIContext(options: [.useSoftwareRenderer: false])

    private init() {
        if let url = previewURL(artworkID), let data = try? Data(contentsOf: url) { preview = UIImage(data: data) }
    }

    func stateJSON() -> String {
        "{\"supported\":\(supported),\"on\":\(enabled),\"recording\":\(recording),\"ready\":\(hasLoop)}"
    }
    var hasLoop: Bool { !artworkID.isEmpty && FileManager.default.fileExists(atPath: videoURL(artworkID)?.path ?? "") }

    // MARK: on / off

    func setEnabled(_ on: Bool, web: WKWebView?) {
        guard supported else { enabled = false; onChange?(); return }
        enabled = on
        NowPlaying.shared.lockArtChanged()
        onChange?()
        if on, !hasLoop, let web { Task { await record(from: web) } }
    }

    // MARK: recording

    func record(from web: WKWebView) async {
        guard supported, !recording else { return }
        recording = true; onChange?()
        await run(web, "window.__lullCapture && window.__lullCapture(true)")
        try? await Task.sleep(nanoseconds: 600_000_000)        // let the controls fade away

        let id = "lava-" + String(Int(Date().timeIntervalSince1970))
        let ok = await film(web, id: id)

        await run(web, "window.__lullCapture && window.__lullCapture(false)")
        recording = false
        if ok {
            let old = artworkID
            artworkID = id
            UserDefaults.standard.set(id, forKey: "lockArt.id")
            if let u = previewURL(id), let d = try? Data(contentsOf: u) { preview = UIImage(data: d) }
            if !old.isEmpty, old != id { removeFiles(old) }
            NowPlaying.shared.lockArtChanged()
        }
        onChange?()
    }

    private final class Out {
        let writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor, size: CGSize
        init?(url: URL, size: CGSize) {
            try? FileManager.default.removeItem(at: url)
            guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
            ])
            i.expectsMediaDataInRealTime = true
            let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
            ])
            guard w.canAdd(i) else { return nil }
            w.add(i)
            guard w.startWriting() else { return nil }
            w.startSession(atSourceTime: .zero)
            writer = w; input = i; adaptor = a; self.size = size
        }
    }

    private func film(_ web: WKWebView, id: String) async -> Bool {
        guard let tallURL = videoURL(id), let sqURL = videoURL(id + "-sq"),
              let tall = Out(url: tallURL, size: size), let square = Out(url: sqURL, size: sq) else { return false }

        // the lava is filmed from the middle of the screen, 3:4
        let b = web.bounds
        let w = b.width, h = min(b.height, w * 4 / 3)
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: (b.height - h) / 2, width: w, height: h)
        config.snapshotWidth = NSNumber(value: Double(size.width / web.traitCollection.displayScale))
        config.afterScreenUpdates = false

        let total = Int(captureSeconds * Double(fps)), blend = Int(blendSeconds * Double(fps)), loop = total - blend
        let step = 1.0 / Double(fps)
        var head: [CIImage] = []          // the first `blend` frames, kept to dissolve into at the end
        var out = 0                        // frames written so far
        let t0 = CACurrentMediaTime()
        // the square clip is the middle of the tall one
        let sqRect = CGRect(x: 0, y: (size.height - sq.height) / 2, width: sq.width, height: sq.height)

        for i in 0..<total {
            // keep to the frame clock so the lava moves at its real speed in the clip
            let due = t0 + Double(i) * step, now = CACurrentMediaTime()
            if due > now { try? await Task.sleep(nanoseconds: UInt64((due - now) * 1_000_000_000)) }
            guard let img = await snapshot(web, config) else { continue }
            let frame = fit(img)
            if i < blend { head.append(frame); continue }
            var final = frame
            if i >= loop, head.indices.contains(i - loop) {
                // last 2 s: dissolve from the live frame into the matching opening frame, so the end meets the start
                let k = Double(i - loop + 1) / Double(blend)
                let f = CIFilter(name: "CIDissolveTransition")!
                f.setValue(frame, forKey: kCIInputImageKey)
                f.setValue(head[i - loop], forKey: kCIInputTargetImageKey)
                f.setValue(k, forKey: kCIInputTimeKey)
                final = f.outputImage ?? frame
            }
            let sqFrame = final.cropped(to: sqRect).transformed(by: CGAffineTransform(translationX: 0, y: -sqRect.minY))
            if out == 0 { savePreview(final, id: id); savePreview(sqFrame, id: id + "-sq") }
            let t = CMTime(value: CMTimeValue(out), timescale: fps)
            for (o, img) in [(tall, final), (square, sqFrame)] {
                while !o.input.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 5_000_000) }
                if let pb = pixelBuffer(img, size: o.size, pool: o.adaptor.pixelBufferPool) { o.adaptor.append(pb, withPresentationTime: t) }
            }
            out += 1
        }
        for o in [tall, square] { o.input.markAsFinished(); await o.writer.finishWriting() }
        return tall.writer.status == .completed && square.writer.status == .completed && out > fps * 4
    }

    private func snapshot(_ web: WKWebView, _ config: WKSnapshotConfiguration) async -> UIImage? {
        await withCheckedContinuation { c in web.takeSnapshot(with: config) { img, _ in c.resume(returning: img) } }
    }

    /// scale the snapshot to exactly 540 x 720 (fills, cropping any sliver)
    private func fit(_ img: UIImage) -> CIImage {
        guard let cg = img.cgImage else { return CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)) }
        var c = CIImage(cgImage: cg)
        let s = max(size.width / c.extent.width, size.height / c.extent.height)
        c = c.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let x = (c.extent.width - size.width) / 2, y = (c.extent.height - size.height) / 2
        return c.cropped(to: CGRect(x: c.extent.minX + x, y: c.extent.minY + y, width: size.width, height: size.height))
            .transformed(by: CGAffineTransform(translationX: -(c.extent.minX + x), y: -(c.extent.minY + y)))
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

    private func savePreview(_ img: CIImage, id: String) {
        guard let url = previewURL(id), let cg = ci.createCGImage(img, from: img.extent),
              let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.9) else { return }
        try? data.write(to: url)
    }

    // MARK: the artwork handed to iOS

    /// Animated artwork for now-playing info, keyed by shape (empty when off, unsupported or not filmed yet):
    /// the tall loop for the full-screen Lock Screen view, the square one for the small artwork in the player.
    func artworks() -> [String: Any] {
        guard enabled, hasLoop, #available(iOS 26.0, *) else { return [:] }
        var r: [String: Any] = [:]
        let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        if keys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork), let v = videoURL(artworkID) {
            let still = preview
            r[MPNowPlayingInfoProperty3x4AnimatedArtwork] = MPMediaItemAnimatedArtwork(
                artworkID: artworkID, previewImageRequestHandler: { _ in still }, videoAssetFileURLRequestHandler: { _ in v })
        }
        let sqID = artworkID + "-sq"
        if keys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork), let v = videoURL(sqID),
           FileManager.default.fileExists(atPath: v.path) {
            let still = previewSquare
            r[MPNowPlayingInfoProperty1x1AnimatedArtwork] = MPMediaItemAnimatedArtwork(
                artworkID: sqID, previewImageRequestHandler: { _ in still }, videoAssetFileURLRequestHandler: { _ in v })
        }
        return r
    }
    /// The first frame (square) as ordinary artwork too, for places that don't animate.
    func staticArtwork() -> MPMediaItemArtwork? {
        guard enabled, let img = previewSquare ?? preview else { return nil }
        return MPMediaItemArtwork(boundsSize: img.size) { _ in img }
    }
    private var previewSquare: UIImage? {
        guard let u = previewURL(artworkID + "-sq"), let d = try? Data(contentsOf: u) else { return nil }
        return UIImage(data: d)
    }

    // MARK: files

    private func dir() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let d = base.appendingPathComponent("LockArt", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private func videoURL(_ id: String) -> URL? { id.isEmpty ? nil : dir()?.appendingPathComponent(id + ".mp4") }
    private func previewURL(_ id: String) -> URL? { id.isEmpty ? nil : dir()?.appendingPathComponent(id + ".jpg") }
    private func removeFiles(_ id: String) {
        [videoURL(id), previewURL(id), videoURL(id + "-sq"), previewURL(id + "-sq")].compactMap { $0 }.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func run(_ web: WKWebView, _ js: String) async {
        await withCheckedContinuation { c in web.evaluateJavaScript(js) { _, _ in c.resume() } }
    }
}
