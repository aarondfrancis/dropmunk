#include <metal_stdlib>
using namespace metal;

struct MercuryUniforms {
    float4 rect;      // (x, y_top, w, h) normalized [0..1] inside current bgTex
    float4 prevRect;  // (x, y_top, w, h) normalized [0..1] inside previous prevBgTex
    float2 cursor;    // cursor offset relative to center [-1.2..1.2], +Y up
    float  time;
    float  phase;     // integrated angular phase (zero speed-change glitches)
    float  hover;
    float  drag;
    float  upload;
    float  progress;
    float  pulse;
    float  error;
    float  gravity;
    float  bgLuma;
    float  hasTexture;
    float  blend;     // 0 -> 1 smooth crossfade from prevBgTex to bgTex
};

struct VertexOut {
    float4 position [[position]];
    float2 localP;    // [-1..1] left-to-right, bottom-to-top
    float2 uv;        // [0..1] left-to-right, top-to-bottom (Metal texture convention)
};

constant float PI  = 3.14159265;
constant float TAU = 6.28318530;

vertex VertexOut mercury_vertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    float2 pos = positions[vid];
    VertexOut out;
    out.position = float4(pos, 0.0, 1.0);
    out.localP = pos;
    out.uv = float2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);
    return out;
}

static inline float clockAngle01(float2 d) {
    // 0 at 12 o'clock (+Y), sweeping clockwise
    float a = atan2(d.x, d.y);
    return fract(a / TAU + 1.0);
}

static inline float3 sampleTex(
    texture2d<float> tex,
    sampler s,
    float2 uv,
    float4 rect,
    float2 localOffset
) {
    float2 shiftedUV = uv + float2(localOffset.x, -localOffset.y) * 0.5;
    float2 bgUV = clamp(rect.xy + shiftedUV * rect.zw, float2(0.001), float2(0.999));
    return tex.sample(s, bgUV).rgb;
}

static inline float3 sampleBackdrop(
    texture2d<float> bgTex,
    texture2d<float> prevBgTex,
    sampler s,
    float2 uv,
    constant MercuryUniforms &u,
    float2 localOffset
) {
    if (u.hasTexture <= 0.5) {
        float3 topCol = float3(0.11, 0.13, 0.22);
        float3 botCol = float3(0.24, 0.17, 0.28);
        return mix(topCol, botCol, clamp(uv.y, 0.0, 1.0));
    }

    float3 cur = sampleTex(bgTex, s, uv, u.rect, localOffset);
    if (u.blend < 0.999) {
        float3 prev = sampleTex(prevBgTex, s, uv, u.prevRect, localOffset);
        return mix(prev, cur, smoothstep(0.0, 1.0, u.blend));
    }
    return cur;
}

fragment float4 mercury_fragment(
    VertexOut in [[stage_in]],
    constant MercuryUniforms &u [[buffer(0)]],
    texture2d<float> bgTex [[texture(0)]],
    texture2d<float> prevBgTex [[texture(1)]]
) {
    constexpr sampler bgSampler(
        coord::normalized,
        address::clamp_to_edge,
        filter::linear
    );

    float2 p = in.localP;
    float pLen = length(p);
    float edgeGuard = smoothstep(0.99, 0.76, pLen);

    float elastic = sin((1.0 - u.pulse) * 15.0) * u.pulse * u.pulse;
    float2 lean = u.cursor * (0.055 * u.hover + 0.125 * u.drag);
    float2 d = p - lean;

    float ang = atan2(d.y, d.x);
    float wobble = (
        sin(ang * 3.0 - u.time * 1.1) * 0.010 +
        cos(ang * 2.0 + u.time * 0.85) * 0.009
    ) * (0.5 + 0.85 * u.drag + 0.65 * u.upload);

    float cursorLen = length(u.cursor);
    float2 cDir = u.cursor / max(cursorLen, 0.0001);
    float stretch = dot(d, cDir) * 0.10 * u.drag * min(cursorLen, 1.0);
    float2 warpedD = d - cDir * stretch;

    float r = length(warpedD) + wobble;
    float2 dir = d / max(length(d), 0.0001);

    float wellR = 0.48 + 0.05 * u.hover + 0.13 * u.drag + 0.08 * u.upload + elastic * 0.02;
    float insideWell = smoothstep(wellR + 0.032, wellR - 0.042, r);
    float rn = clamp(r / max(wellR, 0.001), 0.0, 1.0);

    // Gentle concave meniscus sloping inward from outside the lip (zero pinch at center)
    float lipFall = smoothstep(0.94, wellR * 0.88, r) * smoothstep(0.0, wellR * 0.55, r) * edgeGuard;
    float outerDip = (0.045 + 0.15 * u.drag + 0.10 * u.upload) * u.gravity * lipFall * lipFall;

    // CONCAVE curvature: positive outward-sampling pulls wallpaper lines INWARD into recessed dimple
    float collapse = clamp(u.hover * 0.14 + u.drag * 0.98 + u.upload * 0.94, 0.0, 1.0);
    float concaveSlope = pow(rn, 1.35) * (1.0 - rn) * (0.62 + 0.42 * collapse) * u.gravity;
    float sinkPull = (0.28 * collapse * u.gravity) * smoothstep(1.0, 0.12, rn);

    float waveR = mix(wellR * 0.35, 0.95, 1.0 - u.pulse);
    float wave = exp(-pow((r - waveR) / 0.065, 2.0)) * u.pulse * edgeGuard;

    // When screen capture isn't available (e.g., before Screen Recording is granted),
    // render a true transparent liquid-glass concave well instead of an opaque cutout.
    if (u.hasTexture <= 0.5) {
        float2 normWarped = normalize(warpedD + float2(0.0001));
        float topLeftWall = max(0.0, dot(normWarped, normalize(float2(-0.65, 0.76))));
        float bottomRightWall = max(0.0, dot(normWarped, normalize(float2(0.65, -0.76))));

        float basinDepth = smoothstep(1.0, 0.08, rn) * insideWell;
        float lipRing = exp(-pow((r - wellR * 0.94) / 0.042, 2.0));
        float rimSharp = exp(-pow((r - wellR * 0.96) / (0.017 + 0.009 * collapse), 2.0));
        float outerHairline = exp(-pow((r - wellR * 1.015) / 0.018, 2.0));
        float innerCatch = pow(bottomRightWall, 4.4) * rimSharp;

        float glassDarkAlpha =
            basinDepth * (0.14 + 0.12 * u.hover) +
            insideWell * 0.05 +
            topLeftWall * lipRing * (0.28 + 0.14 * collapse) +
            outerHairline * (0.16 + 0.12 * collapse);

        float coreR = mix(0.06, 0.62, collapse);
        float coreMask = smoothstep(coreR + 0.18, max(coreR - 0.10, 0.01), rn) * insideWell * pow(collapse, 1.15);

        float shimmer = 0.78 + 0.22 * cos(ang * 2.0 - u.phase * 0.95);
        float3 silverTint = mix(float3(0.86, 0.91, 0.99), float3(0.50, 0.95, 0.78), wave * 0.88);
        silverTint = mix(silverTint, float3(1.0, 0.44, 0.42), u.error * 0.9);

        float rimGlowAlpha = rimSharp * (0.26 + 0.18 * u.hover + 0.36 * collapse) * shimmer;
        float catchAlpha = innerCatch * (0.58 + 0.24 * collapse);

        float baseAlpha = clamp(max(glassDarkAlpha, coreMask * 0.95), 0.0, 0.96);
        float3 premul = mix(float3(0.045, 0.052, 0.072), float3(0.011, 0.013, 0.019), coreMask) * baseAlpha;

        float hiAlpha = clamp(rimGlowAlpha + catchAlpha, 0.0, 0.92);
        float3 hiCol = min(
            (silverTint * rimGlowAlpha + float3(0.96, 0.98, 1.0) * catchAlpha) / max(hiAlpha, 0.0001),
            float3(1.0)
        );
        premul = hiCol * hiAlpha + premul * (1.0 - hiAlpha);
        float outAlpha = hiAlpha + baseAlpha * (1.0 - hiAlpha);

        if (u.upload > 0.01) {
            float ca = clockAngle01(warpedD);
            float pMask = smoothstep(u.progress + 0.012, u.progress - 0.012, ca);
            float pRing = exp(-pow((r - (wellR + 0.025)) / 0.014, 2.0));
            float pAlpha = pRing * (0.25 + 0.75 * pMask) * u.upload;
            float3 pCol = float3(0.76, 0.88, 1.0);
            premul = pCol * pAlpha + premul * (1.0 - pAlpha);
            outAlpha = pAlpha + outAlpha * (1.0 - pAlpha);
        }

        float waveAlpha = wave * 0.65;
        premul = float3(0.50, 0.95, 0.78) * waveAlpha + premul * (1.0 - waveAlpha);
        outAlpha = waveAlpha + outAlpha * (1.0 - waveAlpha);

        outAlpha = clamp(outAlpha * edgeGuard, 0.0, 1.0);
        return float4(premul * edgeGuard, outAlpha);
    }

    float2 tang = float2(-dir.y, dir.x);
    float2 refractOff =
        dir * (insideWell * (concaveSlope - sinkPull) - outerDip + sin((r - waveR) * 30.0) * 0.035 * wave)
        + tang * insideWell * (0.14 * collapse + 0.24 * u.upload) * smoothstep(1.0, 0.12, rn);

    // Subtle cool metallic dispersion along the concave inner wall
    float wallZone = sin(rn * PI) * insideWell;
    float chroma = (0.010 + 0.026 * collapse) * wallZone;
    float3 col;
    col.r = sampleBackdrop(bgTex, prevBgTex, bgSampler, in.uv, u, refractOff + dir * chroma).r;
    col.g = sampleBackdrop(bgTex, prevBgTex, bgSampler, in.uv, u, refractOff).g;
    col.b = sampleBackdrop(bgTex, prevBgTex, bgSampler, in.uv, u, refractOff - dir * chroma).b;

    // Subtle recessed depth shading at idle (smoked translucent pool, adapts cleanly to light vs dark grounds)
    float basinDepth = smoothstep(1.0, 0.08, rn) * insideWell;
    float idleShade = mix(0.24, 0.15, u.bgLuma);
    col = mix(col, col * float3(0.76, 0.80, 0.88) * 0.62, basinDepth * idleShade);

    // Recessed top-left inner shadow lip (stronger definition on bright/white grounds so it reads as concave glass)
    float2 normWarped = normalize(warpedD + float2(0.0001));
    float topLeftWall = max(0.0, dot(normWarped, normalize(float2(-0.65, 0.76))));
    float lipRing = exp(-pow((r - wellR * 0.94) / 0.038, 2.0));
    col *= 1.0 - topLeftWall * lipRing * mix(0.32, 0.30, u.bgLuma) * (1.0 + 0.35 * collapse);

    // Collapsing liquid-mercury pitch-black singularity at the bottom of the dimple
    float coreR = mix(0.06, 0.60, collapse);
    float coreMask = smoothstep(coreR + 0.18, max(coreR - 0.10, 0.01), rn) * insideWell * pow(collapse, 1.15);
    col = mix(col, float3(0.011, 0.013, 0.019), coreMask);

    // Inverted specular catchlight on bottom-right inner wall (tightened & luma-adapted)
    float bottomRightWall = max(0.0, dot(normWarped, normalize(float2(0.65, -0.76))));
    float rimSharp = exp(-pow((r - wellR * 0.96) / (0.015 + 0.009 * collapse), 2.0));
    float innerCatch = pow(bottomRightWall, 4.8) * rimSharp;
    float lumaDamp = mix(1.0, 0.44, u.bgLuma);

    // Cool liquid-silver meniscus sheen
    float shimmer = 0.78 + 0.22 * cos(ang * 2.0 - u.phase * 0.95);
    float3 silverTint = mix(float3(0.84, 0.89, 0.98), float3(0.50, 0.95, 0.78), wave * 0.88);
    silverTint = mix(silverTint, float3(1.0, 0.44, 0.42), u.error * 0.9);

    col += silverTint * rimSharp * (0.08 + 0.16 * u.hover + 0.36 * collapse) * shimmer * lumaDamp;
    col += float3(0.95, 0.98, 1.0) * innerCatch * (0.38 + 0.16 * collapse) * mix(1.0, 0.58, u.bgLuma);

    // Crisp orbital upload progress ring riding the meniscus lip
    float progAlpha = 0.0;
    if (u.upload > 0.01) {
        float ca = clockAngle01(warpedD);
        float pMask = smoothstep(u.progress + 0.012, u.progress - 0.012, ca);
        float pRing = exp(-pow((r - (wellR + 0.025)) / 0.014, 2.0));
        float3 progCol = mix(float3(0.86, 0.92, 1.0), float3(0.24, 0.46, 0.88), u.bgLuma * 0.65);
        col = mix(col, progCol, pRing * (0.18 + 0.82 * pMask) * u.upload);
        progAlpha = pRing * u.upload;
    }

    col += float3(0.54, 0.95, 0.78) * wave * 0.28;

    // Seamless transparent outer feathering so live macOS content passes natively outside the lens!
    float wellAlpha = smoothstep(0.95, wellR * 0.90, r) * edgeGuard;
    float outAlpha = clamp(max(max(wellAlpha, wave * 0.88), progAlpha), 0.0, 1.0);

    // Premultiplied alpha output for CAMetalLayer compositing (zero dark fringe on light wallpapers)
    return float4(col * outAlpha, outAlpha);
}
