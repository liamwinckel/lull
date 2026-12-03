#include <metal_stdlib>
using namespace metal;

// The lamp's renderer in the app: a 1:1 Metal port of the WebGL shader in index.html (every view, look,
// lamp glass and bubble), drawn at full Retina resolution, up to 120 fps, with optional HDR glow.
// The web page still runs the physics and sends each frame's state; this draws it.

struct LavaU {
    float4 a;      // res.x, res.y, time, breath
    float4 b;      // light, shadow, style, trans
    float4 c;      // mode, warm, glow, vig
    float4 d;      // mergeK, metal, hdr, headroom
    float4 e;      // bulb.xy, ldir.xy
    float4 glass;  // cx, bottom y, top y, half width
    float4 prof;   // profile params
    float4 h;      // profT, lamp, n, nb
    float4 i;      // vis (fade), 0, 0, 0
    float4 hot, cool, liqTop, liqBot;
    float4 v;      // the lamp's glide beside a menu: translate.xy (pixels, y up), scale
};

static float2 scUV(float2 q) { float2 u = (q - float2(-0.7, -0.45)) / float2(2.8, 1.9); return float2(u.x, 1. - u.y); }   // the page's SCENE_EXT
static float hashL(float2 p) { return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }
static float vnoiseL(float2 x) {
    float2 i = floor(x), u = fract(x); u = u * u * (3. - 2. * u);
    return mix(mix(hashL(i), hashL(i + float2(1., 0.)), u.x), mix(hashL(i + float2(0., 1.)), hashL(i + float2(1., 1.)), u.x), u.y);
}
static float profL(float s, float4 P, float T) {
    s = clamp(s, 0., 1.);
    if (T > 6.5) return P.x + (1. - P.x) * pow(s, P.w);
    if (T > 5.5) { float c = P.y * 0.5, q = (s - c) / c; return s < c ? max(P.x, sqrt(max(0., 1. - q * q))) : max(P.z, sqrt(max(0., 1. - q * q))); }
    if (T > 4.5) return s < P.y ? P.x + (1. - P.x) * s / P.y : P.z + (1. - P.z) * (1. - s) / (1. - P.y);
    if (T > 3.5) return P.x + (1. - P.x) * pow(abs(sin(3.14159 * P.y * (s * 0.94 + 0.03))), 0.7);
    if (T > 2.5) { float a = abs(2. * s - 1.); if (a < 1. - P.y) return 1.; float t = (a - (1. - P.y)) / P.y; return max(P.x, sqrt(max(0., 1. - t * t))); }
    if (T > 1.5) return 1. - (1. - P.x) * pow(max(sin(s * 3.14159), 0.), P.w);
    if (T > 0.5) return max(P.x, sqrt(max(0., 1. - (2. * s - 1.) * (2. * s - 1.))));
    return s < P.y ? P.x + (1. - P.x) * sin(s / P.y * 1.5708) : 1. - (1. - P.z) * pow(max((s - P.y) / (1. - P.y), 0.), P.w);
}

struct LavaVOut { float4 pos [[position]]; };
vertex LavaVOut lavaVertex(uint vid [[vertex_id]]) {
    float2 v[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    LavaVOut o; o.pos = float4(v[vid], 0, 1); return o;
}

// First pass, at a fraction of the screen's resolution: the long-reaching, soft terms that need every lobe
// at every pixel (the glow around the wax, its shadows, the glow it throws on the lamp's wall). They're smooth,
// so a small texture holds them perfectly and the full-resolution pass just reads them back.
struct FieldOut { float4 a [[color(0)]]; float4 b [[color(1)]]; };
fragment FieldOut lavaField(LavaVOut in [[stage_in]], constant LavaU &U [[buffer(0)]], constant float4 *B [[buffer(1)]]) {
    float2 uRes = U.a.xy; float uShadow = U.b.y, uMode = U.c.x, uLamp = U.h.y; float2 uBulb = U.e.xy, uLdir = U.e.zw;
    int uN = int(U.h.z); float ratio = U.i.y;
    float2 fp = in.pos.xy * ratio;
    float2 p = (float2(fp.x, uRes.y - fp.y) - U.v.xy) / U.v.z;
    float gw = 0., gh = 0., sh = 0., fs = 0., wf = 0., wh = 0.;
    float2 pd = p - uBulb, pw = uBulb + pd * float2(0.34, 0.6);
    for (int i = 0; i < uN; i++) {
        float4 b = B[i]; float2 d = p - b.xy;
        float dd = dot(d, d), R2 = b.z * b.z * 3.61;
        float wv = b.w, dyf = step(255.5, wv); wv -= 256. * dyf; float ng = step(127.5, wv); wv -= 128. * ng;
        float mk = floor(wv / 2.), hb = wv - mk * 2., gwt = 1. - mk / 63.;
        float z2 = b.z * b.z, w = z2 / (dd + z2); gw += w; gh += w * hb;
        float2 bd = b.xy - uBulb; float bl = max(length(bd), 1.); float2 bu = bd / bl; float al = dot(pd, bu) - bl;
        if (uMode < 0.999) { float2 ds = p - (b.xy - uLdir * 0.26 * b.z); float ks = max(0., 1. - dot(ds, ds) / (R2 * 1.3)); fs += ks * ks * 2. * smoothstep(0.012, 0.04, b.z / uRes.y); }
        if (uMode > 0.001 && uShadow > 0.01 && al > b.z * 0.55) {
            float lat = length(pd - bu * (al + bl)), wd = b.z * (0.8 + 0.06 * al / b.z);
            sh = max(sh, (1. - smoothstep(wd * 0.2, wd * 1.3, lat)) * smoothstep(b.z * 0.55, b.z * 1.25, al) * exp(-al / (b.z * 4.5)) * gwt * smoothstep(0.01, 0.04, b.z / uRes.y));
        }
        if (uLamp > 0.5) { float2 dw = pw - b.xy; float vw = exp(-dot(dw, dw) / (z2 * 5.)) * gwt * b.z / uRes.y * 14.; wf += vw; wh += vw * hb; }
    }
    FieldOut o; o.a = float4(gw, gh, sh * uMode, fs * (1. - uMode)); o.b = float4(wf, wh, 0., 0.); return o;
}

fragment float4 lavaFragment(LavaVOut in [[stage_in]], constant LavaU &U [[buffer(0)]],
                             constant float4 *B [[buffer(1)]], constant float4 *BB [[buffer(2)]], constant float4 *BX [[buffer(3)]],
                             texture2d<float> fieldA [[texture(0)]], texture2d<float> fieldB [[texture(1)]], texture2d<float> scene [[texture(2)]]) {
    constexpr sampler lin(filter::linear, address::clamp_to_edge);
    float2 uRes = U.a.xy; float uTime = U.a.z, uBreath = U.a.w;
    float uLight = U.b.x, uShadow = U.b.y, uStyle = U.b.z, uTrans = U.b.w;
    float uMode = U.c.x, uWarm = U.c.y, uGlow = U.c.z, uVig = U.c.w;
    float uMergeK = U.d.x, uMetal = U.d.y, uHDR = U.d.z, uHead = U.d.w;
    float2 uBulb = U.e.xy, uLdir = U.e.zw; float4 uGlass = U.glass, uProf = U.prof;
    float uProfT = U.h.x, uLamp = U.h.y; int uN = int(U.h.z), uNB = int(U.h.w);
    float3 uHot = U.hot.xyz, uCool = U.cool.xyz, uLiqTop = U.liqTop.xyz, uLiqBot = U.liqBot.xyz;

    float2 sp = float2(in.pos.x, uRes.y - in.pos.y), p = (sp - U.v.xy) / U.v.z;
    float f = 0., h = 0., gw = 0., gh = 0., rw = 0., sh = 0., fs = 0., wf = 0., wh = 0.; float2 grad = float2(0.);
    float4 G1 = float4(0.), S1 = float4(0.), M1 = float4(0.), D1 = float4(0.); float2 Gg = float2(0.), Sg = float2(0.), Mg = float2(0.), Dg = float2(0.);
    float2 pd = p - uBulb;
    float2 pw = uBulb + pd * float2(0.34, 0.6);
    // the wide, soft terms (glow, shadows, the lamp's wall glow) were filled in a small first pass: read them back
    float2 fuv = in.pos.xy / (uRes);
    float4 FA = fieldA.sample(lin, fuv), FB = fieldB.sample(lin, fuv);
    gw = FA.x; gh = FA.y; sh = FA.z; fs = FA.w; wf = FB.x; wh = FB.y;
    // the wax surface itself, at full resolution: only lobes that actually reach this pixel do any work
    for (int i = 0; i < uN; i++) {
        float4 b = B[i];
        float wv = b.w, dyf = step(255.5, wv); wv -= 256. * dyf; float ng = step(127.5, wv); wv -= 128. * ng;
        if (ng > 0.5) { S1 += G1; Sg += Gg; if (G1.x > M1.x) { M1 = G1; Mg = Gg; } G1 = float4(0.); Gg = float2(0.); }
        float2 d = p - b.xy;
        float dd = dot(d, d), R2 = b.z * b.z * 3.61;
        if (dd >= R2) continue;
        float k = 1. - dd / R2; float v = k * k * k * 2.646;
        float mk = floor(wv / 2.), hb = wv - mk * 2., gwt = 1. - mk / 63.;
        float4 c1 = float4(v, v * hb, v * b.z * gwt, 0.); float2 cg = d * (-2.646 * 6. * k * k / R2) * gwt;
        if (dyf > 0.5) { D1 += c1; Dg += cg; } else { G1 += c1; Gg += cg; }
    }
    S1 += G1; Sg += Gg; if (G1.x > M1.x) { M1 = G1; Mg = Gg; }
    { float4 F1 = mix(M1, S1, uMergeK) + D1; f = F1.x; h = F1.y; rw = F1.z; grad = mix(Mg, Sg, uMergeK) + Dg; }
    float lf = 0.3 + 1.4 * uLight + 0.22 * uBreath, S = uShadow, T = uTrans;
    float heat = clamp(f > 0.001 ? h / f : gh / max(gw, 1e-4), 0., 1.);
    float y = p.y / uRes.y, inside = 1., hw = 1., dxn = 0.;
    if (uLamp > 0.5) {
        y = (p.y - uGlass.y) / (uGlass.z - uGlass.y);
        hw = uGlass.w * profL(y, uProf, uProfT);
        float dx = abs(p.x - uGlass.x); dxn = dx / hw;
        float vy = min(smoothstep(-1., 1., p.y - uGlass.y), smoothstep(-1., 1., uGlass.z - p.y));
        inside = (1. - smoothstep(hw - 1.2, hw + 0.8, dx)) * vy;
    }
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
        float2 wob = float2(vnoiseL(q + float2(uTime * 0.04, 0.)) - 0.5, vnoiseL(q * 1.7 - float2(0., uTime * 0.03)) - 0.5);
        float3 n = normalize(float3(dir * rho + wob * 0.1 * (1. - rho), sqrt(max(0., 1. - rho * rho)) + 0.02));
        float3 Lv = normalize(mix(float3(uLdir * 0.75, 0.65), float3(tbn * 0.9, 0.42), uMode));
        float wr = mix(0.9, 0.25, S);
        float wrap = clamp((dot(n, Lv) + wr) / (1. + wr), 0., 1.);
        wax = waxc * (mix(0.38, 0.13, S) + 0.75 * wrap * att * lf);
        wax += mix(waxc, uHot, 0.6) * exp(-thick * 2.) * att * clamp(dot(dir, tbn) * 0.5 + 0.6, 0., 1.) * 0.22 * lf;
        wax *= 0.93 + 0.12 * vnoiseL(q * 0.6 + float2(0., uTime * 0.015));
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
    // 3D wax: rounded, lit from the bulb below, light shining through where it's thin, glossy highlights
    float uWax3 = U.i.z;
    if (uWax3 > 0.001) {
        float rr = rho * mix(0.28, 1., uStyle);   // Depth: from gently rounded to fully domed
        float3 n3 = normalize(float3(dir * rr, sqrt(max(0., 1. - rr * rr)) + 0.02));
        float3 Lb = normalize(float3(tbn * 0.9, 0.45));
        float w3 = clamp((dot(n3, Lb) + 0.75) / 1.75, 0., 1.);
        float t3 = 0.12 + thick * mix(0.6, 1.6, uStyle);
        float3 tr = exp(-t3 * float3(2., 5., 10.));
        float3 body = waxc * (0.12 + 1.25 * att * lf * w3 * w3);
        float3 thru = bulbc * waxc * att * lf * 1.6 * tr;
        float3 w3c = mix(liq * waxc * 1.4, body, 1. - exp(-t3 * 5.)) + thru + waxc * 0.22 * smoothstep(0.65, 1., heat) * att;
        float3 Hk = normalize(normalize(float3(-0.5, 0.6, 0.75)) + float3(0., 0., 1.)); float nh = max(dot(n3, Hk), 0.);
        float fr = 0.04 + 0.96 * pow(max(1. - n3.z, 0.), 5.);
        float3 env3 = mix(uLiqTop * 2., bulbc * 0.4, smoothstep(-0.2, 0.8, -n3.y));
        w3c += ((pow(nh, 80.) * 0.8 + pow(nh, 10.) * 0.06) * float3(1., 0.95, 0.88) * (0.6 + 0.6 * uLight) + fr * env3 * 0.6) * (0.45 + 0.55 * uStyle);
        wax = mix(wax, w3c, uWax3); rp = mix(rp, p + n3.xy * Rd * 0.5, uWax3);
    }
    if (uMetal > 0.001) {
        float2 mw = float2(vnoiseL(q * 0.8 + float2(uTime * 0.05, 0.)) - 0.5, vnoiseL(q * 1.3 - float2(0., uTime * 0.04)) - 0.5);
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
    float ry = uLamp > 0.5 ? (rp.y - uGlass.y) / (uGlass.z - uGlass.y) : rp.y / uRes.y;
    float3 behind = mix(uLiqBot, uLiqTop, smoothstep(0., 1., ry)) + bulbc * lf * (0.07 * exp(-ry * 4.) + 0.1 * exp(-length(uBulb - rp) / (uRes.y * 0.3)));
    float3 seen = behind * (0.3 + 1.05 * waxc) + waxc * att * lf * (0.18 + 0.25 * (1. - thick)) * (1. - 0.5 * S * sh);
    float edgeb = 1. - smoothstep(1., 1.6, f);
    float tm = T * (0.97 - 0.45 * thick * (1. - T)) * (1. - 0.35 * edgeb) * (1. - 0.85 * uMetal);
    wax = mix(wax, seen, clamp(tm, 0., 0.95));
    float edge = smoothstep(mix(0.9, 0.96, uStyle), mix(1.1, 1.04, uStyle), f);
    float3 col = mix(liq, wax, edge);
    // air bubbles: little lenses of air in the oil. A dark refracting rim, a clear lensing centre that
    // magnifies the glow behind, a thin bright edge, a sharp catch-light (past white in HDR), a warm
    // crescent where the bulb shines up through them, a gentle wobble as they rise, and a ring when they pop.
    float3 bubAdd = float3(0.); float bubMul = 1.;
    float3 bulbTint = mix(float3(1., 0.95, 0.88), bulbc, 0.45);
    for (int j = 0; j < uNB; j++) {
        float4 c = BB[j]; float4 e = BX[j];
        float asp = floor(c.w) / 100.; float al = fract(c.w);
        float pop = e.y, seed = fract(e.x * 0.6180339);
        float2 rel = (p - c.xy) / c.z;
        if (dot(rel, rel) > 9.) continue;
        if (pop > 0.) {
            // popping: a fine ring races outward and fades, with a pin-prick flash at the centre
            float pr = 1. + pop * 1.8, d = length(rel);
            float ring = exp(-((d - pr) / (0.09 + 0.12 * pop)) * ((d - pr) / (0.09 + 0.12 * pop))) * (1. - pop) * (1. - pop);
            float flash = exp(-d * d * 7.) * max(0., 1. - pop * 2.5);
            bubAdd += bulbTint * (ring * 0.45 + flash * 0.8);
            continue;
        }
        // rising: squash along the motion, plus a soft shimmer around the edge
        float2 vel = e.zw; float vl = length(vel);
        float2 ax = vl > 0.5 ? vel / vl : float2(0., 1.);
        float2 q2 = float2(dot(rel, float2(ax.y, -ax.x)), dot(rel, ax));
        q2.x /= asp; q2.y *= asp;
        float ang = atan2(q2.y, q2.x);
        float wob = 1. + 0.045 * sin(ang * 3. + uTime * (4. + seed * 3.) + seed * 40.) + 0.03 * sin(ang * 2. - uTime * 5.3 + seed * 17.);
        float d = length(q2) * wob;
        float aa = 1.5 / c.z;
        float body = 1. - smoothstep(1. - aa, 1. + aa, d);
        if (body <= 0.) continue;
        float z = sqrt(max(0., 1. - d * d));                          // sphere depth
        float fres = pow(1. - z, 2.2);
        // refraction: a dark band toward the rim, a clear centre a touch brighter than the oil (it focuses the glow)
        float band = smoothstep(0.45, 0.96, d) * (1. - smoothstep(0.96, 1.02, d));
        float mul = mix(1., 0.42, band * 0.85) * (1. + 0.14 * z);
        bubMul *= mix(1., mul, body * al);
        // thin bright edge
        float edgeL = exp(-((d - 0.94) / 0.045) * ((d - 0.94) / 0.045));
        // catch-light: up and to the left, rotates a little with the wobble; a tiny second one opposite
        float2 hl = q2 - float2(-0.36, 0.42) * (1. + 0.05 * sin(uTime * 2. + seed * 9.));
        float spec = exp(-dot(hl, hl) * 34.);
        float2 hl2 = q2 - float2(0.4, -0.3);
        float spec2 = exp(-dot(hl2, hl2) * 90.) * 0.4;
        // the bulb below shines up through it: a warm crescent on the lower inside
        float cres = smoothstep(0.35, 0.9, d) * smoothstep(0.1, -0.7, q2.y) * (1. - smoothstep(0.92, 1., d));
        float3 add = float3(1.) * (edgeL * 0.22 + fres * 0.10) + bulbTint * cres * 0.35 * lf;
        add += float3(1., 0.98, 0.95) * (spec * 0.95 + spec2) * (0.6 + 0.4 * lf) * (1. + (min(uHead, 3.) - 1.) * uHDR * 0.8);
        bubAdd += add * body * al;
    }
    col = col * bubMul + bubAdd;
    float glowOut = 0.;
    if (uLamp > 0.5) {
        col *= mix(1., 1. - min(0.75, 0.25 + 0.4 * S), smoothstep(0.55, 1., dxn));
        float side = (p.x - uGlass.x) / hw;
        float vf = smoothstep(0., 0.1, y) * smoothstep(1., 0.88, y);
        col += float3(exp(-((side + 0.6) / 0.07) * ((side + 0.6) / 0.07)) * 0.11 + exp(-((side - 0.72) / 0.035) * ((side - 0.72) / 0.035)) * 0.05) * vf * lf;
        col += float3(0.08) * smoothstep(0.88, 1., dxn);
        constexpr sampler scs(filter::linear, address::clamp_to_edge);
        float uSceneOn = U.v.w, uRefl = U.i.w;
        if (uRefl > 0.5 && uSceneOn > 0.5) { float3 rs = pow(scene.sample(scs, scUV(float2((uGlass.x - side * uGlass.w * 2.2) / uRes.x, p.y / uRes.y))).rgb, float3(2.2)); col += rs * (0.03 + 0.5 * pow(clamp(dxn, 0., 1.), 4.)) * vf; }
        float3 lampc = mix(uCool, uHot, 0.6);
        float dxo = max(abs(p.x - uGlass.x) - uGlass.w * profL(y, uProf, uProfT), 0.);
        float dyo = max(max(uGlass.y - p.y, p.y - uGlass.z), 0.) * 0.38;
        float dist = length(float2(dxo, dyo));
        float3 room = uLiqTop * 0.3 + float3(0.008);
        room += lampc * exp(-dist / (uGlass.w * 1.1)) * (0.15 + 0.06 * uBreath) * lf;
        room += lampc * 0.075 * lf * exp(-dist / (uGlass.w * 6.5));
        float wsh = 1. - exp(-wf * 1.3), wht = clamp(wh / max(wf, 1e-4), 0., 1.);
        float pool = exp(-dist / (uGlass.w * 2.6)) * smoothstep(0., uGlass.w * 0.6, dist + uGlass.w * 0.2) * lf * smoothstep(uGlass.z + uGlass.w * 0.2, uGlass.z - uGlass.w * 0.6, pw.y);
        room += lampc * pool * 0.08 + mix(uCool, uHot, wht) * wsh * pool * (0.2 + 0.18 * T);
        if (uSceneOn > 0.5) {   // a scene behind the lamp, lit by it
            float3 scn = pow(scene.sample(scs, scUV(p / uRes)).rgb, float3(2.2));
            float3 li = float3(0.11) + lampc * (exp(-dist / (uGlass.w * 1.7)) * 0.95 + exp(-dist / (uGlass.w * 5.5)) * 0.4) * lf * (1. + 0.15 * uBreath);
            li += bulbc * 0.55 * lf * exp(-abs(p.x - uGlass.x) / (uGlass.w * 1.6)) * exp(-max(uGlass.y - p.y, 0.) / (uGlass.w * 2.)) * step(p.y, uGlass.y);
            room = scn * li + mix(uCool, uHot, wht) * wsh * pool * (0.12 + 0.1 * T);
        }
        col = mix(room, col, inside);
        glowOut = 1. - inside;
    }
    col *= mix(float3(1.), wtint, 0.35);
    float2 vq = sp / uRes - 0.5; col *= clamp(1. - 1.2 * pow(uVig, 1.75) * (0.8 + 0.4 * S) * pow(dot(vq, vq) * 2., 1.15), 0., 1.);

    // HDR: what would glow in real life (hot wax, the bulb's bloom, glints) can go past white
    if (uHDR > 0.001 && uHead > 1.01) {
        // only true highlights go past white (catch-lights, the hottest wax core, the bulb's hot spot), and gently
        float lum = dot(col, float3(0.2126, 0.7152, 0.0722));
        float hi = smoothstep(0.72, 1.0, lum); hi *= hi;
        float bloom = smoothstep(0.5, 1., dot(bulbLight, float3(0.33))) * (1. - edge) * (1. - glowOut);
        col *= 1. + (hi * 0.9 + bloom * 0.35) * (min(uHead, 3.) - 1.) * 0.5 * uHDR;
    }
    col += (hashL(sp + fract(uTime)) - 0.5) * (2. / 255.);
    return float4(col * U.i.x, 1.);
}

// dissolves: the kept picture, laid over the new one and melting away
fragment float4 freezeFragment(LavaVOut in [[stage_in]], texture2d<float> t [[texture(0)]], constant float &a [[buffer(0)]]) {
    return float4(t.read(uint2(in.pos.xy)).rgb, a);
}

// The lamp's cap, base and table reflection (a picture the page makes), drawn over the lava in the same pass and
// moved by the same glide, so frame and lava can never part. Premultiplied colour.
// rect: the patch of screen the picture covers (x, y, width, height; 0-1 from the top left)
fragment float4 frameFragment(LavaVOut in [[stage_in]], constant LavaU &U [[buffer(0)]], constant float4 &rect [[buffer(1)]], texture2d<float> t [[texture(0)]]) {
    constexpr sampler lin(filter::linear, mip_filter::linear, address::clamp_to_zero);
    float2 uRes = U.a.xy;
    float2 sp = float2(in.pos.x, uRes.y - in.pos.y), p = (sp - U.v.xy) / U.v.z;
    float2 f = float2(p.x / uRes.x, 1.0 - p.y / uRes.y);
    return t.sample(lin, (f - rect.xy) / rect.zw);
}
