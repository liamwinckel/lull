import Foundation

/// Byte-level QuickTime surgery for Live Photo movies.
///
/// AVAssetWriter can't reproduce the camera's timed-metadata tracks exactly (it re-times the still-image marker,
/// stretches its sample over the clip, and orders the tracks its own way). So the movie is written with video and
/// audio only, and this copies the template's live-photo-info and still-image-time tracks in *verbatim*: same
/// edit lists, sample tables and sample data, numbered after ours (video 1, audio 2, metadata 3 and 4, like the camera).
enum LiveMux {
    /// Appends `template`'s tracks (and their media data) to `movie`, in place. Returns false and leaves the file
    /// untouched if either file isn't laid out as expected.
    /// `stillAt` (seconds) moves the still-image marker; nil keeps the template's (0.5 s).
    static func addTemplateTracks(from template: URL, to movie: URL, stillAt: Double? = nil) -> Bool {
        guard let m = try? Data(contentsOf: movie), let t = try? Data(contentsOf: template),
              let out = merged(movie: [UInt8](m), template: [UInt8](t), stillAt: stillAt) else { return false }
        return (try? Data(out).write(to: movie, options: .atomic)) != nil
    }

    // MARK: - box helpers

    private struct Box { let type: String, start: Int, header: Int, size: Int
        var end: Int { start + size }; var body: Int { start + header } }

    private static func u32(_ d: [UInt8], _ i: Int) -> Int {
        Int(d[i]) << 24 | Int(d[i + 1]) << 16 | Int(d[i + 2]) << 8 | Int(d[i + 3])
    }
    private static func u64(_ d: [UInt8], _ i: Int) -> Int { u32(d, i) << 32 | u32(d, i + 4) }
    private static func put32(_ d: inout [UInt8], _ i: Int, _ v: Int) {
        d[i] = UInt8(truncatingIfNeeded: v >> 24); d[i + 1] = UInt8(truncatingIfNeeded: v >> 16)
        d[i + 2] = UInt8(truncatingIfNeeded: v >> 8); d[i + 3] = UInt8(truncatingIfNeeded: v)
    }
    private static func put64(_ d: inout [UInt8], _ i: Int, _ v: Int) { put32(&d, i, v >> 32); put32(&d, i + 4, v & 0xFFFF_FFFF) }

    private static func boxes(_ d: [UInt8], _ s: Int, _ e: Int) -> [Box]? {
        var out: [Box] = [], i = s
        while i + 8 <= e {
            var size = u32(d, i), header = 8
            if size == 1 { guard i + 16 <= e else { return nil }; size = u64(d, i + 8); header = 16 }
            if size == 0 { size = e - i }
            guard size >= header, i + size <= e else { return nil }
            out.append(Box(type: String(decoding: d[i + 4..<i + 8], as: UTF8.self), start: i, header: header, size: size))
            i += size
        }
        return out
    }
    private static func child(_ d: [UInt8], _ b: Box, _ type: String) -> Box? {
        boxes(d, b.body, b.end)?.first { $0.type == type }
    }
    private static func path(_ d: [UInt8], _ b: Box, _ types: [String]) -> Box? {
        var cur = b
        for ty in types { guard let n = child(d, cur, ty) else { return nil }; cur = n }
        return cur
    }

    // MARK: - merge

    private static func merged(movie m: [UInt8], template t: [UInt8], stillAt: Double?) -> [UInt8]? {
        guard let mTop = boxes(m, 0, m.count), let tTop = boxes(t, 0, t.count),
              let mMoov = mTop.first(where: { $0.type == "moov" }), let tMoov = tTop.first(where: { $0.type == "moov" }),
              let mMvhd = child(m, mMoov, "mvhd"), let tMvhd = child(t, tMoov, "mvhd"),
              m[mMvhd.body] == 0, t[tMvhd.body] == 0,                                   // version 0 headers
              let mKids = boxes(m, mMoov.body, mMoov.end), let tKids = boxes(t, tMoov.body, tMoov.end) else { return nil }
        // our media data must all sit before our movie box, so dropping and re-appending the moov moves nothing
        guard !mTop.contains(where: { $0.type == "mdat" && $0.start > mMoov.start }) else { return nil }
        let tMdats = tTop.filter { $0.type == "mdat" }
        let tTraks = tKids.filter { $0.type == "trak" }
        guard !tTraks.isEmpty, !tMdats.isEmpty else { return nil }

        let mScale = u32(m, mMvhd.body + 12), tScale = u32(t, tMvhd.body + 12)
        guard mScale > 0, tScale > 0 else { return nil }
        func rescale(_ v: Int) -> Int { mScale == tScale ? v : Int((Double(v) * Double(mScale) / Double(tScale)).rounded()) }

        // 1. the file without its moov, then the template's media data
        var out: [UInt8] = []
        for b in mTop where b.type != "moov" { out += m[b.start..<b.end] }
        var shifts: [(range: Range<Int>, delta: Int)] = []
        for b in tMdats { shifts.append((b.start..<b.end, out.count - b.start)); out += t[b.start..<b.end] }
        func moved(_ off: Int) -> Int? { shifts.first { $0.range.contains(off) }.map { off + $0.delta } }

        // 2. our track ids; the template's tracks are numbered after them
        var nextID = u32(m, mMvhd.body + 96)
        for k in mKids where k.type == "trak" {
            if let tkhd = child(m, k, "tkhd") { nextID = max(nextID, u32(m, tkhd.body + (m[tkhd.body] == 0 ? 12 : 20)) + 1) }
        }
        var duration = u32(m, mMvhd.body + 16)

        // 3. the template's tracks, with chunk offsets moved, ids renumbered and durations in our movie timescale
        var traks: [UInt8] = []
        for tr in tTraks {
            var b = Array(t[tr.start..<tr.end])
            let base = tr.start
            guard let tkhd = child(t, tr, "tkhd"), t[tkhd.body] == 0 else { return nil }
            put32(&b, tkhd.body - base + 12, nextID); nextID += 1
            var tkDur = rescale(u32(t, tkhd.body + 20))
            if let elst = path(t, tr, ["edts", "elst"]) {
                guard t[elst.body] == 0 else { return nil }
                let n = u32(t, elst.body + 4)
                // the still marker: an empty edit up to the key moment, then one tiny sample (the camera's layout)
                let isStill = n == 2 && u32(t, elst.body + 12) == 0xFFFF_FFFF && u32(t, elst.body + 20) < tScale / 100
                for e in 0..<n {
                    let p = elst.body + 8 + 12 * e
                    var v = rescale(u32(t, p))
                    if isStill, e == 0, let at = stillAt { v = Int((at * Double(mScale)).rounded()) }
                    put32(&b, p - base, v)
                }
                if isStill, let at = stillAt { tkDur = Int((at * Double(mScale)).rounded()) + rescale(u32(t, elst.body + 20)) }
            }
            put32(&b, tkhd.body - base + 20, tkDur)
            duration = max(duration, tkDur)
            guard let stbl = path(t, tr, ["mdia", "minf", "stbl"]) else { return nil }
            if let stco = child(t, stbl, "stco") {
                for e in 0..<u32(t, stco.body + 4) {
                    let p = stco.body + 8 + 4 * e
                    guard let n = moved(u32(t, p)), n <= Int(UInt32.max) else { return nil }
                    put32(&b, p - base, n)
                }
            } else if let co64 = child(t, stbl, "co64") {
                for e in 0..<u32(t, co64.body + 4) {
                    let p = co64.body + 8 + 8 * e
                    guard let n = moved(u64(t, p)) else { return nil }
                    put64(&b, p - base, n)
                }
            } else { return nil }
            traks += b
        }

        // 4. the new moov: our boxes, with the template's tracks after our last track
        var moov: [UInt8] = [0, 0, 0, 0] + Array("moov".utf8)
        let lastTrak = mKids.lastIndex { $0.type == "trak" } ?? mKids.count - 1
        for (i, k) in mKids.enumerated() {
            var b = Array(m[k.start..<k.end])
            if k.type == "mvhd" { put32(&b, 8 + 16, duration); put32(&b, 8 + 96, nextID) }
            moov += b
            if i == lastTrak { moov += traks }
        }
        put32(&moov, 0, moov.count)
        return out + moov
    }
}
