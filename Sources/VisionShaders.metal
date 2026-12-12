#include <metal_stdlib>
using namespace metal;

// Real-time vision filters. Inputs per frame:
//   camera Y + CbCr planes (ARFrame.capturedImage), LiDAR depth (metres, r32Float),
//   LiDAR confidence (0/1/2 as r8Unorm).
// Every mode is a single full-screen pass at display rate.

struct VisionUniforms {
    float3x3 viewToImage;   // inverse of ARFrame.displayTransform: view UV -> camera image UV
    float2   viewSize;      // drawable size in pixels
    float2   depthSize;     // 256 x 192
    float    nearM;         // palette range start (metres)
    float    farM;          // palette range end (metres)
    float    time;
    float    gain;          // night-vision amplification
    int      mode;          // 0 thermal, 1 predator, 2 night, 3 sonar, 4 lidar-x
    float2   mlSize;        // RANGE+ AI depth map size
    int      boost;         // 1 = use AI depth beyond the LiDAR
};

struct VOut { float4 pos [[position]]; };

vertex VOut visionVertex(uint vid [[vertex_id]]) {
    // one oversized triangle covers the screen
    float2 p[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    VOut o; o.pos = float4(p[vid], 0, 1); return o;
}

static float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

// "Iron" thermal palette: black -> purple -> red -> orange -> yellow -> white
static float3 ironPalette(float t) {
    t = saturate(t);
    float3 c0 = float3(0.00, 0.00, 0.02);
    float3 c1 = float3(0.30, 0.00, 0.45);
    float3 c2 = float3(0.80, 0.05, 0.25);
    float3 c3 = float3(1.00, 0.45, 0.00);
    float3 c4 = float3(1.00, 0.85, 0.15);
    float3 c5 = float3(1.00, 1.00, 0.95);
    if (t < 0.2) return mix(c0, c1, t / 0.2);
    if (t < 0.45) return mix(c1, c2, (t - 0.2) / 0.25);
    if (t < 0.7) return mix(c2, c3, (t - 0.45) / 0.25);
    if (t < 0.88) return mix(c3, c4, (t - 0.7) / 0.18);
    return mix(c4, c5, (t - 0.88) / 0.12);
}

// Hunter palette: deep blue -> cyan -> green -> yellow -> red -> white hot core
static float3 hunterPalette(float t) {
    t = saturate(t);
    float3 a = float3(0.02, 0.02, 0.25), b = float3(0.0, 0.55, 0.9), c = float3(0.1, 0.95, 0.3);
    float3 d = float3(1.0, 0.95, 0.1), e = float3(1.0, 0.15, 0.05), f = float3(1.0, 1.0, 1.0);
    if (t < 0.2) return mix(a, b, t / 0.2);
    if (t < 0.4) return mix(b, c, (t - 0.2) / 0.2);
    if (t < 0.6) return mix(c, d, (t - 0.4) / 0.2);
    if (t < 0.85) return mix(d, e, (t - 0.6) / 0.25);
    return mix(e, f, (t - 0.85) / 0.15);
}

// r32Float isn't filterable on every GPU, so bilinear by hand; zero (no return) is ignored.
static float depthAt(texture2d<float, access::read> dt, float2 uv, float2 size) {
    float2 p = uv * size - 0.5;
    int2 i = int2(floor(p));
    float2 f = p - float2(i);
    int2 mx = int2(size) - 1;
    float d00 = dt.read(uint2(clamp(i, int2(0), mx))).r;
    float d10 = dt.read(uint2(clamp(i + int2(1, 0), int2(0), mx))).r;
    float d01 = dt.read(uint2(clamp(i + int2(0, 1), int2(0), mx))).r;
    float d11 = dt.read(uint2(clamp(i + int2(1, 1), int2(0), mx))).r;
    float4 d = float4(d00, d10, d01, d11);
    float4 w = float4((1 - f.x) * (1 - f.y), f.x * (1 - f.y), (1 - f.x) * f.y, f.x * f.y);
    w *= float4(d > 0.01);
    float ws = w.x + w.y + w.z + w.w;
    return ws > 1e-4 ? dot(d, w) / ws : 0.0;
}

// Edge-aware ("joint bilateral") upsampling: the 256x192 LiDAR depth is rebuilt at screen resolution,
// weighting each nearby depth sample by how much the camera image looks the same there.
// Result: depth edges snap to the real object outlines instead of smearing across them.
static float depthJBU(texture2d<float, access::read> dt, texture2d<float, access::sample> ty, sampler s,
                      float2 uv, float2 size, float lumHere) {
    float2 p = uv * size - 0.5;
    int2 base = int2(floor(p));
    int2 mx = int2(size) - 1;
    float wsum = 0.0, dsum = 0.0;
    for (int j = -1; j <= 2; j++) {
        for (int i = -1; i <= 2; i++) {
            int2 q = clamp(base + int2(i, j), int2(0), mx);
            float d = dt.read(uint2(q)).r;
            if (d <= 0.05) continue;
            float2 off = float2(base + int2(i, j)) - p;
            float ws = exp(-dot(off, off) / 1.2);                         // spatial: ~1 texel
            float2 quv = (float2(q) + 0.5) / size;
            float dl = ty.sample(s, quv).r - lumHere;
            float wr = exp(-(dl * dl) / (2.0 * 0.06 * 0.06)) + 0.02;      // range: same-looking surface
            float w = ws * wr;
            wsum += w; dsum += w * d;
        }
    }
    return wsum > 1e-5 ? dsum / wsum : 0.0;
}

fragment float4 visionFragment(VOut in [[stage_in]],
                               constant VisionUniforms &u [[buffer(0)]],
                               texture2d<float, access::sample> texY [[texture(0)]],
                               texture2d<float, access::sample> texCbCr [[texture(1)]],
                               texture2d<float, access::read> texDepth [[texture(2)]],
                               texture2d<float, access::read> texConf [[texture(3)]],
                               texture2d<float, access::read> texAI [[texture(4)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float2 viewUV = in.pos.xy / u.viewSize;
    float2 uv = (u.viewToImage * float3(viewUV, 1)).xy;

    // camera colour (BT.601 full range, as ARKit delivers it)
    float y = texY.sample(s, uv).r;
    float2 cbcr = texCbCr.sample(s, uv).rg - 0.5;
    float3 rgb = saturate(float3(y + 1.402 * cbcr.y,
                                 y - 0.344136 * cbcr.x - 0.714136 * cbcr.y,
                                 y + 1.772 * cbcr.x));
    float lum = y;

    // depth + local geometry
    float2 texel = 1.0 / u.depthSize;
    float2 h = texel * 0.5;
    float d  = depthJBU(texDepth, texY, s, uv, u.depthSize, lum);
    float dx = depthJBU(texDepth, texY, s, uv + float2(h.x, 0), u.depthSize, texY.sample(s, uv + float2(h.x, 0)).r)
             - depthJBU(texDepth, texY, s, uv - float2(h.x, 0), u.depthSize, texY.sample(s, uv - float2(h.x, 0)).r);
    float dy = depthJBU(texDepth, texY, s, uv + float2(0, h.y), u.depthSize, texY.sample(s, uv + float2(0, h.y)).r)
             - depthJBU(texDepth, texY, s, uv - float2(0, h.y), u.depthSize, texY.sample(s, uv - float2(0, h.y)).r);
    dx *= 2.0; dy *= 2.0;                                                 // same scale as a 1-texel difference
    if (u.boost == 1) {
        // RANGE+: calibrated AI depth takes over where the LiDAR has nothing or is fading (> 4 m)
        float ai = depthAt(texAI, uv, u.mlSize);
        if (ai > 0.05) {
            float w = d <= 0.05 ? 1.0 : smoothstep(4.0, 5.0, d);
            float aix = depthAt(texAI, uv + float2(1.0 / u.mlSize.x, 0), u.mlSize) - depthAt(texAI, uv - float2(1.0 / u.mlSize.x, 0), u.mlSize);
            float aiy = depthAt(texAI, uv + float2(0, 1.0 / u.mlSize.y), u.mlSize) - depthAt(texAI, uv - float2(0, 1.0 / u.mlSize.y), u.mlSize);
            d = mix(d, ai, w);
            dx = mix(dx, aix * (u.mlSize.x / u.depthSize.x), w);
            dy = mix(dy, aiy * (u.mlSize.y / u.depthSize.y), w);
        }
    }
    float conf = texConf.read(uint2(clamp(uv * u.depthSize, float2(0), u.depthSize - 1))).r * 255.0; // 0,1,2
    bool valid = d > 0.05;
    float edge = saturate(length(float2(dx, dy)) / max(d, 0.2) * 6.0);           // depth discontinuity
    float3 n = normalize(float3(-dx * u.depthSize.x * 0.25, -dy * u.depthSize.y * 0.25, max(d, 0.05) * 0.6));
    float shade = saturate(dot(n, normalize(float3(-0.4, -0.5, 0.75))));          // fake light for relief
    float t = valid ? 1.0 - saturate((d - u.nearM) / max(u.farM - u.nearM, 0.05)) : 0.0;   // near = hot
    float confW = conf >= 1.5 ? 1.0 : (conf >= 0.5 ? 0.75 : 0.45);

    float3 col;
    if (u.mode == 0) {
        // HEAT-MAP: distance-driven iron palette, camera brightness adds surface detail, edges outline.
        float heat = t * 0.82 + lum * 0.18;
        col = ironPalette(heat * confW);
        col += edge * 0.25;
    } else if (u.mode == 1) {
        // HUNTER: hunter palette, heat shimmer, scanlines, hot edge rim, slight channel split.
        float shimmer = sin(viewUV.y * 90.0 + u.time * 6.0) * 0.004;
        float2 uv2 = (u.viewToImage * float3(viewUV + float2(shimmer, 0), 1)).xy;
        float d2 = depthAt(texDepth, uv2, u.depthSize);
        float t2 = d2 > 0.05 ? 1.0 - saturate((d2 - u.nearM) / max(u.farM - u.nearM, 0.05)) : 0.0;
        float heat = t2 * 0.75 + lum * 0.25 + edge * 0.35;
        col = hunterPalette(heat);
        col.r = hunterPalette(heat + 0.03).r;
        float scan = 0.88 + 0.12 * sin(in.pos.y * 1.6);
        col *= scan;
        col += float3(1.0, 0.25, 0.1) * edge * 0.5;
    } else if (u.mode == 2) {
        // NIGHT: amplified luminance, phosphor green, grain, vignette.
        // LiDAR assist: where the camera sees nothing, relief-shaded depth shows the geometry anyway.
        float amp = 1.0 - exp(-lum * u.gain * 1.5);          // soft roll-off: no blown-out highlights
        float lidar = valid ? shade * (0.35 + 0.65 * t) : 0.0;
        // How dark the raw camera is: 0 = enough light, 1 = black. The darker, the more the laser takes over.
        float k = 1.0 - saturate((lum - 0.02) / 0.13);
        float v = mix(amp, lidar, k * 0.85) + edge * (0.2 + 0.3 * k);
        v += (hash12(in.pos.xy + fract(u.time) * 917.0) - 0.5) * (0.12 - 0.07 * k);
        float2 c = viewUV - 0.5;
        float vig = saturate(1.15 - dot(c, c) * 2.2);
        col = float3(0.12, 1.0, 0.28) * v * vig;
    } else if (u.mode == 3) {
        // SONAR: dark world, depth contour rings sweep outward from the phone, geometry edges glow.
        float base = valid ? shade * 0.10 : 0.0;
        float sweep = fract(d * 1.6 - u.time * 0.55);
        float ring = valid ? 1.0 - smoothstep(0.0, 0.035, abs(sweep - 0.5)) : 0.0;
        float contour = valid ? 1.0 - smoothstep(0.0, 0.03, 0.5 - abs(fract(d * 4.0) - 0.5)) : 0.0;
        col = float3(0.0, 0.08, 0.1) + float3(0.1, 0.9, 1.0) * (base + ring * 0.9 * t + contour * 0.25 + edge * 0.6);
    } else {
        // LIDAR-X: pure geometry from the laser, relief-lit, distance-tinted. Needs no light at all.
        float3 tint = mix(float3(0.15, 0.35, 1.0), float3(0.9, 0.95, 1.0), t);
        col = valid ? tint * (0.15 + 0.85 * shade) * confW : float3(0.0);
        col = mix(col, float3(0.6, 0.9, 1.0), edge * 0.7);
        float grid = 1.0 - smoothstep(0.0, 0.02, 0.5 - abs(fract(d * 2.0) - 0.5));
        col += grid * 0.12 * float(valid);
    }
    return float4(col, 1.0);
}
