#include <metal_stdlib>
using namespace metal;

// Metal port of the lamp's WebGL shader (full-screen view), plus HDR: the hottest wax and the bulb's glow
// can go brighter than white on screens that support it. Kept 1:1 with index.html so the looks match.

struct LampU {
    float4 a;      // res.x, res.y, time, breath
    float4 b;      // light, shadow, style (depth), trans
    float4 c;      // mode (bulb), warm, glow, vig
    float4 d;      // mergeK, metal, hdr (0..1), headroom
    float4 e;      // bulb.x, bulb.y, ldir.x, ldir.y
    float4 hot, cool, liqTop, liqBot;
    float4 f;      // n blobs
};

struct VOut { float4 pos [[position]]; };

vertex VOut lampVertex(uint vid [[vertex_id]]) {
    float2 v[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    VOut o; o.pos = float4(v[vid], 0, 1); return o;
}

static float hash2(float2 p) { return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }
static float vnoise(float2 x) {
    float2 i = floor(x), u = fract(x); u = u * u * (3. - 2. * u);
    return mix(mix(hash2(i), hash2(i + float2(1., 0.)), u.x), mix(hash2(i + float2(0., 1.)), hash2(i + float2(1., 1.)), u.x), u.y);
}

fragment float4 lampFragment(VOut in [[stage_in]], constant LampU &U [[buffer(0)]], constant float4 *B [[buffer(1)]]) {
    float2 uRes = U.a.xy; float uTime = U.a.z, uBreath = U.a.w;
    float uLight = U.b.x, uShadow = U.b.y, uStyle = U.b.z, uTrans = U.b.w;
    float uMode = U.c.x, uWarm = U.c.y, uGlow = U.c.z, uVig = U.c.w;
    float uMergeK = U.d.x, uMetal = U.d.y, uHDR = U.d.z, uHead = U.d.w;
    float2 uBulb = U.e.xy, uLdir = U.e.zw;
    float3 uHot = U.hot.xyz, uCool = U.cool.xyz, uLiqTop = U.liqTop.xyz, uLiqBot = U.liqBot.xyz;
    int uN = int(U.f.x);

    // same coordinates as WebGL: origin bottom-left
    float2 p = float2(in.pos.x, uRes.y - in.pos.y);
    float f = 0., h = 0., gw = 0., gh = 0., rw = 0., sh = 0., fs = 0.; float2 grad = float2(0.);
    float4 G1 = float4(0.), S1 = float4(0.), M1 = float4(0.), D1 = float4(0.); float2 Gg = float2(0.), Sg = float2(0.), Mg = float2(0.), Dg = float2(0.);
    float2 pd = p - uBulb;
    for (int i = 0; i < uN; i++) {
        float4 b = B[i]; float2 d = p - b.xy;
        float dd = dot(d, d), R2 = b.z * b.z * 3.61;
        float k = max(0., 1. - dd / R2); float v = k * k * k * 2.646;
        float wv = b.w, dyf = step(255.5, wv); wv -= 256. * dyf; float ng = step(127.5, wv); wv -= 128. * ng;
        float mk = floor(wv / 2.), hb = wv - mk * 2., gwt = 1. - mk / 63.;
        if (ng > 0.5) { S1 += G1; Sg += Gg; if (G1.x > M1.x) { M1 = G1; Mg = Gg; } G1 = float4(0.); Gg = float2(0.); }
        float4 c1 = float4(v, v * hb, v * b.z * gwt, 0.); float2 cg = d * (-2.646 * 6. * k * k / R2) * gwt;
        if (dyf > 0.5) { D1 += c1; Dg += cg; } else { G1 += c1; Gg += cg; }
        float z2 = b.z * b.z, w = z2 / (dd + z2); gw += w; gh += w * hb;
        float2 bd = b.xy - uBulb; float bl = max(length(bd), 1.); float2 bu = bd / bl; float al = dot(pd, bu) - bl;
        if (uMode < 0.999) { float2 ds = p - (b.xy - uLdir * 0.26 * b.z); float ks = max(0., 1. - dot(ds, ds) / (R2 * 1.3)); fs += ks * ks * 2. * smoothstep(0.012, 0.04, b.z / uRes.y); }
        if (uMode > 0.001 && uShadow > 0.01 && al > b.z * 0.55) {
            float lat = length(pd - bu * (al + bl)), wd = b.z * (0.8 + 0.06 * al / b.z);
            sh = max(sh, (1. - smoothstep(wd * 0.2, wd * 1.3, lat)) * smoothstep(b.z * 0.55, b.z * 1.25, al) * exp(-al / (b.z * 4.5)) * gwt * smoothstep(0.01, 0.04, b.z / uRes.y));
        }
    }
    S1 += G1; Sg += Gg; if (G1.x > M1.x) { M1 = G1; Mg = Gg; }
    { float4 F1 = mix(M1, S1, uMergeK) + D1; f = F1.x; h = F1.y; rw = F1.z; grad = mix(Mg, Sg, uMergeK) + Dg; }
    sh *= uMode; fs *= 1. - uMode;
    float lf = 0.3 + 1.4 * uLight + 0.22 * uBreath, S = uShadow, T = uTrans;
    float heat = clamp(f > 0.001 ? h / f : gh / max(gw, 1e-4), 0., 1.);
    float y = p.y / uRes.y;
    float3 waxc = mix(uCool, uHot, heat);
    float3 wtint = uWarm < 0.5 ? mix(float3(0.45, 0.72, 1.45), float3(1.), uWarm * 2.) : mix(float3(1.), float3(1.55, 0.78, 0.32), uWarm * 2. - 1.);
    float3 bulbc = mix(uHot, float3(1., 0.85, 0.6), 0.25) * wtint;
    float2 tb = uBulb - p; float db = max(length(tb), 1.); float2 tbn = normalize(mix(uLdir, tb / db, uMode) + float2(1e-5));
    float att = mix(1., 1.25 / (1. + (db / (uRes.y * 0.6)) * (db / (uRes.y * 0.6))), uMode);
    float3 liq = mix(uLiqBot, uLiqTop, smoothstep(0., 1., y));
    float bulbI = (0.06 + 0.62 * uLight) * mix(0.45, 1., uMode) * (0.93 + 0.07 * sin(uTime * 0.6));
    float bspot = exp(-db / (uRes.y * 0.2)), bwide = exp(-db / (uRes.y * 0.55));
    float3 bulbLight = bulbc * bulbI * (0.85 * bspot + 0.3 * bwide + 0.12 * exp(-y * 3.));
    liq += bulbLight;
    float gsm = 1. - exp(-gw * (0.35 + 1.6 * uGlow));
    liq += mix(uCool, uHot, clamp(gh / max(gw, 1e-4), 0., 1.)) * gsm * gsm * (0.26 + 0.14 * uBreath) * (0.75 + 0.3 * uLight) * uGlow * uGlow * 4.;
    liq *= 1. - 0.75 * smoothstep(0.3, 1., S) * smoothstep(0.2, 1.3, fs);
    float gl2 = length(grad), Rd = rw / max(f, 1e-4) * 1.5;
    float thick = clamp((f - 1.) / 2.4, 0., 1.);
    float2 dir = gl2 > 1e-6 ? -grad / gl2 : float2(0.);
    float hs = Rd * 1.1 * exp(-max(f - 1., 0.) * 0.9) * gl2 * 0.9;
    float rho = hs / sqrt(1. + hs * hs);
    float2 q = p / uRes.y * 7.;
    float3 wax = float3(0.), waxS = float3(0.); float2 rp = p, rpS = p;
    if (uStyle > 0.001) {
        float2 wob = float2(vnoise(q + float2(uTime * 0.04, 0.)) - 0.5, vnoise(q * 1.7 - float2(0., uTime * 0.03)) - 0.5);
        float3 n = normalize(float3(dir * rho + wob * 0.1 * (1. - rho), sqrt(max(0., 1. - rho * rho)) + 0.02));
        float3 Lv = normalize(mix(float3(uLdir * 0.75, 0.65), float3(tbn * 0.9, 0.42), uMode));
        float wr = mix(0.9, 0.25, S);
        float wrap = clamp((dot(n, Lv) + wr) / (1. + wr), 0., 1.);
        wax = waxc * (mix(0.38, 0.13, S) + 0.75 * wrap * att * lf);
        wax += mix(waxc, uHot, 0.6) * exp(-thick * 2.) * att * clamp(dot(dir, tbn) * 0.5 + 0.6, 0., 1.) * 0.22 * lf;
        wax *= 0.93 + 0.12 * vnoise(q * 0.6 + float2(0., uTime * 0.015));
        float glint = pow(max(dot(n, normalize(Lv + float3(0., 0., 1.))), 0.), 40.) * (0.12 + 0.3 * uLight);
        float sheen = smoothstep(0.62, 1., dot(n, normalize(float3(-0.25, 0.55, 0.8)))) * 0.07;
        wax = wax * (1. - S * 0.42 * sh) + float3(1., 0.93, 0.85) * (glint + sheen) * (1. - sh * 0.7) + waxc * pow(max(1. - n.z, 0.), 3.) * 0.16;
        rp = p + n.xy * Rd * (0.25 + 0.9 * T);
    }
    if (uStyle < 0.999) {
        float core = smoothstep(1., 2.6, f);
        float3 wx = mix(waxc * 0.88, mix(waxc, float3(1.), 0.1 + 0.36 * min(uLight, 0.5)), core);
        float rim = 1. - smoothstep(1., 1.7, f);
        wx = mix(wx, waxc * 1.15 + uHot * 0.1, clamp(rim * 0.28 * lf, 0., 1.));
        float lit = 0.5 + 0.5 * dot(dir * rho, tbn);
        wx *= mix(1., 0.42 + 0.78 * lit, S * 0.85 * uMode);
        wx *= 1. - S * 0.32 * sh;
        wx *= mix(1., 0.62 + 0.75 * att * (0.35 + 0.75 * uLight), uMode);
        waxS = wx; rpS = p + dir * rho * Rd * 0.6 * T;
    }
    wax = mix(waxS, wax, uStyle); rp = mix(rpS, rp, uStyle);
    if (uMetal > 0.001) {
        float2 mw = float2(vnoise(q * 0.8 + float2(uTime * 0.05, 0.)) - 0.5, vnoise(q * 1.3 - float2(0., uTime * 0.04)) - 0.5);
        float rm = pow(rho, 0.5);
        float3 nm = normalize(float3(dir * rm + mw * 0.06 * (1. - rm), sqrt(max(0., 1. - rm * rm)) + 0.03));
        float3 rf = float3(2. * nm.z * nm.xy, 2. * nm.z * nm.z - 1.);
        float hz = rf.y * 0.85 + rf.z * 0.3 + 0.12 + mw.x * 0.12;
        float3 sky = mix(float3(0.42, 0.44, 0.48), float3(1.05, 1.04, 1.02), smoothstep(0.1, 0.95, hz)) * (0.85 + 0.35 * uLight);
        float graz = smoothstep(0.2, 0.98, 1. - nm.z);
        float3 ground = mix(float3(0.05, 0.05, 0.06), liq * 0.9, 0.5) + mix(uCool, uHot, 0.5) * (0.3 + 0.3 * uLight) * pow(graz, 3.);
        float3 env = mix(ground, sky, smoothstep(-0.03, 0.05, hz));
        env *= 1. - 0.3 * exp(-(hz / 0.04) * (hz / 0.04));
        env += float3(1.) * pow(max(dot(rf, normalize(float3(0.45, 0.55, 0.7))), 0.), 90.) * 1.1;
        env += bulbc * lf * att * smoothstep(-0.3, -0.9, rf.y) * 0.55;
        env *= mix(1., 0.45, smoothstep(0.9, 1., rm));
        float3 metalC = env * mix(float3(0.9, 0.91, 0.94), waxc, 0.15) * (1. - S * 0.2 * sh);
        wax = mix(wax, metalC, uMetal);
    }
    float ry = rp.y / uRes.y;
    float3 behind = mix(uLiqBot, uLiqTop, smoothstep(0., 1., ry)) + bulbc * lf * (0.07 * exp(-ry * 4.) + 0.1 * exp(-length(uBulb - rp) / (uRes.y * 0.3)));
    float3 seen = behind * (0.3 + 1.05 * waxc) + waxc * att * lf * (0.18 + 0.25 * (1. - thick)) * (1. - 0.5 * S * sh);
    float edgeb = 1. - smoothstep(1., 1.6, f);
    float tm = T * (0.97 - 0.45 * thick * (1. - T)) * (1. - 0.35 * edgeb) * (1. - 0.85 * uMetal);
    wax = mix(wax, seen, clamp(tm, 0., 0.95));
    float edge = smoothstep(mix(0.9, 0.96, uStyle), mix(1.1, 1.04, uStyle), f);
    float3 col = mix(liq, wax, edge);
    col *= mix(float3(1.), wtint, 0.35);
    float2 vq = p / uRes - 0.5; col *= clamp(1. - 1.2 * pow(uVig, 1.75) * (0.8 + 0.4 * S) * pow(dot(vq, vq) * 2., 1.15), 0., 1.);

    // HDR: light that would be glowing in real life (hot wax, the bulb's bloom, glints) goes past white
    if (uHDR > 0.001 && uHead > 1.01) {
        float lum = dot(col, float3(0.2126, 0.7152, 0.0722));
        float hot = smoothstep(0.38, 0.95, lum) * mix(0.55, 1., heat * edge);
        float bloom = dot(bulbLight, float3(0.33)) * (1. - edge);
        float k = (hot + bloom * 1.6) * (uHead - 1.) * 0.75 * uHDR;
        col *= 1. + k;
    }
    col += (hash2(p + fract(uTime)) - 0.5) * (2. / 255.);
    return float4(col, 1.);
}
