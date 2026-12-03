// The AR lamp's liquid: see-through, bending the room behind it like a glass of coloured water.
#include <metal_stdlib>
#include <RealityKit/RealityKit.h>
using namespace metal;

// The camera's picture (YCbCr, landscape) → RGB the way the screen shows it, so the liquid can look through it.
// xf maps a point on the screen (0…1, top-left) to the same point in the camera's picture.
kernel void lullCamToRGB(texture2d<float, access::sample> yTex [[texture(0)]],
                         texture2d<float, access::sample> cTex [[texture(1)]],
                         texture2d<float, access::write> out [[texture(2)]],
                         constant float3x3 &xf [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 v = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
    float2 i = (xf * float3(v, 1)).xy;
    float y = yTex.sample(s, i).r;
    float2 c = cTex.sample(s, i).rg - 0.5;
    float3 rgb = float3(y + 1.402 * c.y, y - 0.344136 * c.x - 0.714136 * c.y, y + 1.772 * c.x);
    out.write(float4(saturate(rgb), 1), gid);
}

// The liquid's far wall. Its colour down the glass is the base colour texture; the room (custom texture) shows
// through it, bent towards the middle like a lens, each colour bent a little differently (rainbow fringes at the edges).
// custom_parameter: x = how strongly it bends, y = how see-through (0 = the lamp's own colour, 1 = clear tinted water)
[[visible]]
void lullLiquidSurface(realitykit::surface_parameters params) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    auto g = params.geometry();
    float4 k = params.uniforms().custom_parameter();
    float2 uv = g.uv0();
    half3 liq = params.textures().base_color().sample(s, float2(0.5, 1.0 - uv.y)).rgb;

    float4x4 w2v = params.uniforms().world_to_view();
    float4x4 v2p = params.uniforms().view_to_projection();
    float3 n = normalize((w2v * float4(normalize(g.normal()), 0)).xyz);
    float4 clip = v2p * (w2v * float4(g.world_position(), 1));
    float2 p = float2(clip.x / clip.w * 0.5 + 0.5, 0.5 - clip.y / clip.w * 0.5);
    float2 off = float2(-n.x, n.y) * k.x;
    auto cam = params.textures().custom();
    float r = cam.sample(s, p + off * 1.06).r;
    float gg = cam.sample(s, p + off).g;
    float b = cam.sample(s, p + off * 0.94).b;
    float3 room = pow(float3(r, gg, b), 2.2);               // the camera's picture is gamma encoded; work in linear

    float3 l = float3(liq);
    float peak = max(max(l.r, l.g), max(l.b, 1e-3));
    float3 hue = l / peak;                                  // the liquid's colour at full strength: the tint it gives the room
    // mostly the lamp's own colour; the room behind adds to it, tinted by the liquid, so it never goes murky
    float3 col = l * (1.0 - 0.3 * k.y) + room * mix(float3(1), hue, 0.75) * k.y;
    // all of it as light of its own, so the room's lighting doesn't change it
    params.surface().set_base_color(half3(0));
    params.surface().set_metallic(0);
    params.surface().set_roughness(1);
    params.surface().set_specular(0);
    params.surface().set_emissive_color(half3(col));
}

// One rendered AR frame → a BGRA video frame (any size). Encodes to sRGB when the source holds linear colour.
kernel void lullFrameToVideo(texture2d<float, access::sample> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             constant uint &encode [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 c = saturate(src.sample(s, (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height())).rgb);
    if (encode != 0) c = select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
    dst.write(float4(c, 1), gid);
}
