import Foundation

/// The lamp's colour themes, generated from index.html (THEMES), shared by the TV and Watch apps.
struct LavaTheme: Identifiable, Hashable {
    let id: String, name: String
    let hot: SIMD3<Float>, cool: SIMD3<Float>, liqBot: SIMD3<Float>, liqTop: SIMD3<Float>

    static func hex(_ h: String) -> SIMD3<Float> {
        let v = UInt32(h.dropFirst(), radix: 16) ?? 0
        return SIMD3(Float((v >> 16) & 255) / 255, Float((v >> 8) & 255) / 255, Float(v & 255) / 255)
    }
    init(_ id: String, _ name: String, _ hot: String, _ cool: String, _ liqBot: String, _ liqTop: String) {
        self.id = id; self.name = name
        self.hot = Self.hex(hot); self.cool = Self.hex(cool); self.liqBot = Self.hex(liqBot); self.liqTop = Self.hex(liqTop)
    }
    /// From the phone (hex strings), when it sends the theme in use
    init?(dict d: [String: Any]) {
        guard let h = d["hot"] as? String, let c = d["cool"] as? String, let b = d["liqBot"] as? String, let t = d["liqTop"] as? String else { return nil }
        self.init(d["id"] as? String ?? "phone", d["name"] as? String ?? "From iPhone", h, c, b, t)
    }

    static let all: [LavaTheme] = [
        LavaTheme("classic", "Classic", "#ffc24a", "#ff4d1a", "#4a0a12", "#12020a"),
        LavaTheme("ocean", "Ocean", "#5ff5d8", "#2a6bff", "#06284a", "#010714"),
        LavaTheme("sunset", "Sunset", "#ffb86b", "#ff3d7f", "#3d0d3a", "#0d0314"),
        LavaTheme("midnight", "Midnight", "#d6a8ff", "#6a5cff", "#17123a", "#03020a"),
        LavaTheme("forest", "Forest", "#d4f55f", "#14b38a", "#0c2e20", "#020a06"),
        LavaTheme("rose", "Rose", "#ffd1dc", "#ff6f9c", "#3a1424", "#0c0308"),
        LavaTheme("mono", "Mono", "#f2f2f2", "#8a9099", "#202226", "#050506"),
        LavaTheme("neon", "Neon", "#ff5fd8", "#7a3cff", "#160838", "#03010c"),
        LavaTheme("gold", "Gold", "#ffe08a", "#d98a1c", "#2a1604", "#080401"),
        LavaTheme("jelly", "Jelly", "#9ff7c4", "#3fc6ff", "#0a3446", "#01090f"),
        LavaTheme("ember", "Ember", "#ff9a3d", "#b3130a", "#1e0402", "#050101"),
        LavaTheme("citrus", "Citrus", "#fff36b", "#ff8a1f", "#0d2b3a", "#020a10"),
        LavaTheme("arctic", "Arctic", "#e8fbff", "#7fc8ff", "#0a3150", "#020b14"),
        LavaTheme("cola", "Cola", "#ff5a40", "#8a0f18", "#2a1408", "#080301"),
        LavaTheme("toxic", "Toxic", "#d4ff3d", "#2fe07a", "#0b2610", "#020803"),
        LavaTheme("cosmic", "Cosmic", "#9ad0ff", "#b04dff", "#120a3a", "#02010a"),
        LavaTheme("sorbet", "Sorbet", "#ffe0b8", "#ff8f9a", "#4a2236", "#12060d"),
        LavaTheme("mermaid", "Mermaid", "#6ff0e0", "#6a5cff", "#0b2848", "#02070f"),
        LavaTheme("smoke", "Smoke", "#d6d0c8", "#5f5852", "#1a1a1d", "#040405"),
    ]
}
