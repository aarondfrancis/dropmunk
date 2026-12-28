#include <metal_stdlib>
using namespace metal;

struct MercuryUniforms {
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
    float  hasWallpaper;
    float  watching;   // file drag on this display, outside the well
    float  tuck;       // 1 at upload start, 0 once the page has been eaten
    float  feedback;   // 1 while an upload message is up
    float2 centerOffset; // uses the transparent margin near a desktop edge
    float  awake;      // shows his face at rest, without growing or moving him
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

static inline float3 sampleWallpaper(
    texture2d<float> texture, sampler s, float2 uv, float2 offset
) {
    return texture.sample(s, uv + float2(offset.x, -offset.y) * 0.5).rgb;
}

// All distances below are in head radii. The face uses +Y down, as in the artwork.
static inline float sq(float x) { return x * x; }
static inline float falloff(float x) { return exp(-sq(x)); }
static inline float mask(float d, float feather) { return 1.0 - smoothstep(-feather, feather, d); }

static inline void paint(thread float4 &surface, float3 color, float coverage) {
    // Source-over, premultiplied throughout (including the clear glass path).
    surface = mix(surface, float4(color, 1.0), saturate(coverage));
}

static inline float2 earSpace(float2 p) {
    float2 e = float2(abs(p.x) - 0.715, p.y + 0.765);
    return float2(0.829 * e.x + 0.559 * e.y, 0.829 * e.y - 0.559 * e.x);
}

static inline float headDistance(float2 p) {
    float head = length(p) - 1.0;
    float ear = length(earSpace(p) * float2(1.20, 1.0)) - 0.205;
    // Round the join where each ear meets the head.
    float blend = max(0.13 - abs(head - ear), 0.0);
    return min(head, ear) - sq(blend) / (4.0 * 0.13);
}

static inline float stripe(float2 p, float length, float width) {
    float t = saturate(p.y / length);
    float inset = width * (1.0 - t * t);
    return max(abs(p.x) - inset, max(-p.y, p.y - length)) +
           0.022 * falloff(p.y / 0.045) * sq(p.x / width);
}

static inline float crown(float2 p) {
    float2 middle = float2(p.x, p.y + 0.889);
    float2 side = float2(abs(p.x) - 0.247 - 0.014 * sin(p.y * 6.0), p.y + 0.845);
    return min(stripe(middle, 0.64, 0.064), stripe(side, 0.465, 0.054));
}

// Paired shadow and glint keep the engraving visible on both light and dark desktops.
static inline void engrave(thread float4 &out, float distance, float offsetDistance,
                           float width, float opacity, float awake) {
    float ink = mask(distance, width);
    float glint = max(0.0, mask(offsetDistance, width) - ink);
    paint(out, float3(1.0, 0.96, 0.88), glint * opacity * 0.83);
    paint(out, mix(float3(0.07, 0.04, 0.025), float3(0.32, 0.073, 0.012), awake),
          opacity * ink * (0.45 + 0.34 * glint + 0.18 * falloff((distance + 0.024) / 0.032)));
}

static inline float3 bead(float2 p) {
    return mix(float3(0.09, 0.036, 0.017), float3(0.39, 0.145, 0.048),
               falloff(length(p - float2(0.14, 0.65)) / 0.72));
}

static inline void expression(
    thread float4 &out, float2 p, float aa, float2 gaze, float cheeks, float blink, float error, float jaw
) {
    // Two soft, rounded cheek pouches. They fill from the inside as the upload advances.
    float2 halfFace = float2(abs(p.x), p.y);
    float2 c = halfFace - float2(0.465, 0.495 - 0.040 * cheeks);
    c = float2(0.97 * c.x - 0.243 * c.y, 0.243 * c.x + 0.97 * c.y);
    c /= float2(0.412 + 0.12 * cheeks, 0.319 + 0.122 * cheeks);
    float cheek = length(c);
    float lit = length(c + float2(0.19, 0.26));
    float roundness = 1.0 - smoothstep(0.60, 1.18, cheek);
    paint(out, float3(0.43, 0.067, 0.01), 0.30 * (1.0 - roundness) *
          (1.0 - smoothstep(0.69, 1.4, length(c - float2(0.08, 0.20)))));
    paint(out, float3(1.0, 0.84, 0.66), roundness * (0.43 + 0.2 * cheeks + 0.25 * falloff(lit)));
    paint(out, float3(1.0, 0.96, 0.84), (0.47 + 0.12 * cheeks) *
          falloff((cheek - 0.855) / 0.22) * saturate(-c.y - 0.18 * c.x));
    paint(out, float3(1.0, 0.37, 0.14), 0.26 * falloff(length(c - float2(0.34, -0.13)) / 0.43));

    // A swept stripe behind each eye, tapering toward the bridge of the nose.
    float sx = halfFace.x - 0.56;
    float brow = p.y - 0.018 - 0.69 * sq(sx);
    float stripeWidth = 0.064 * saturate(1.0 - sq(sx / 0.433));
    float band = max(abs(brow) - stripeWidth, abs(sx) - 0.433);
    paint(out, float3(0.37, 0.075, 0.014), 0.46 * mask(band, max(aa, 0.019)));
    paint(out, float3(1.0, 0.86, 0.65), 0.40 * falloff((brow - stripeWidth - 0.018) / 0.022)
          * smoothstep(0.0, 0.041, stripeWidth));

    // Move the eyes together, including the reflected light. Lids close into happy arcs.
    float2 eye = p - float2(copysign(0.414, p.x), -0.014) - 0.075 * gaze;
    float lidY = -0.033 + 0.052 * sq(clamp(eye.x / 0.11, -1.0, 1.0));
    float2 local = float2(eye.x, eye.y - blink * lidY);
    float2 radii = float2(0.112, mix(0.118, 0.017, blink));
    float dist = (length(local / radii) - 1.0) * radii.y;
    // Bound the lid horizontally even when it is only a few pixels high.
    float lid = length(float2(max(abs(eye.x) - 0.096, 0.0), local.y)) - 0.017;
    dist = mix(dist, lid, smoothstep(0.58, 0.93, blink));
    paint(out, float3(1.0, 0.86, 0.65), (0.61 - 0.29 * blink) * mask(dist - 0.010, aa + 0.006));
    paint(out, bead(local / radii), mask(dist, aa));
    float shine = length(local + float2(0.037, 0.045)) - 0.033;
    paint(out, float3(1.0, 0.99, 0.98), mask(shine, aa) * (1.0 - smoothstep(0.0, 0.55, blink)));

    float2 nose = float2(p.x, p.y - 0.32) / float2(0.084, 0.064);
    nose.x *= 1.0 + 0.37 * clamp(nose.y, -0.8, 0.8);
    float noseD = (length(nose) - 1.0) * 0.07;
    paint(out, bead(nose), mask(noseD, aa));
    paint(out, float3(1.0, 0.94, 0.84), 0.78 * mask(length((nose + float2(0.27, 0.47)) *
          float2(0.62, 1.0)) * 0.06 - 0.009, aa));

    float mouthX = min(halfFace.x, 0.131);
    float smile = 0.421 + 0.048 * (1.0 - sq((mouthX - 0.066) / 0.066));
    float mouth = mix(smile, 0.434 + 2.3 * sq(mouthX), error);
    float2 gape = (p - float2(0.0, 0.48 + 0.05 * jaw)) / float2(0.19, 0.052 + 0.092 * jaw);
    paint(out, float3(0.19,0.036,0.014), smoothstep(0.02,0.51,jaw) * mask(length(gape)-1.0, aa * 6));
    float2 tooth = float2(abs(halfFace.x - 0.026) - 0.014, abs(p.y - 0.482) - 0.038);
    float toothD = min(max(tooth.x, tooth.y), 0.0) + length(max(tooth, float2(0.0))) - 0.010;
    paint(out, float3(1.0, 0.981, 0.915), (1.0 - error) * mask(max(toothD, mouth - p.y), aa));
    float lip = length(float2(halfFace.x - mouthX, p.y - mouth)) - 0.012;
    paint(out, float3(0.245, 0.075, 0.020), mask(lip, aa));
}

// Seconds from Chomp.wav onset. The paper advances only as the jaw closes.
struct Chew {
    float time, bite, open, eaten, swallow;
};

constant float4 impacts = float4(0.31, 0.66, 0.97, 1.405);

static inline Chew chewAt(float remaining) {
    float t = 2.1 * (1.0 - remaining);
    float4 delta = t - impacts;
    float4 hit = (delta - 0.022) / 0.068;
    float4 ready = (delta + 0.105) / 0.079;
    float4 one = float4(1);
    return { t, dot(exp(-hit * hit), one), dot(exp(-ready * ready), one),
             dot(smoothstep(float4(-0.087), float4(0.026), delta), one) * 0.25,
             falloff((t - 1.835) / 0.084) };
}

static inline void eatPage(thread float4 &out, float2 q, float aa, Chew c) {
    float catchUp = smoothstep(0.0, 0.19, c.time);
    float show = smoothstep(0.0, 0.07, c.time) * (1.0 - smoothstep(1.39, 1.44, c.time));
    float angle = -0.28 * (1.0 - catchUp) + 0.085 * sin(c.eaten * 13.0 + 0.4);
    float2 axis = float2(sin(angle), cos(angle));
    float2 p = q - float2(-0.065 * (1.0 - catchUp), 0.475 + 0.025 * c.bite);
    float y = dot(p, axis);
    float x = dot(p, float2(axis.y, -axis.x)) + 0.04 * sin(y * 6.0) * c.open;
    float end = 0.754 * (1.0 - c.eaten) - 0.35 * (1.0 - catchUp);
    float v = end - y;
    float lip = -y - 0.54 * x * x;
    float fold = x - 0.129 - v;
    float page = max(max(abs(x) - 0.267, -v), fold * 0.707);
    float shape = max(page, lip);
    paint(out, float3(0.25,0.046,0.01), show * 0.47 * mask(shape - 0.02, 0.071));
    float3 paper = mix(float3(1.0,0.99,0.96), float3(0.91,0.70,0.54), falloff(y / 0.091));
    paper -= float3(0.13,0.095,0.067) * falloff((v - 0.155) / 0.063);
    float ink = min(abs(v - 0.32), min(abs(v - 0.412), abs(v - 0.504)));
    paper = mix(paper, float3(0.39,0.45,0.57), mask(max(ink - 0.021, abs(x) - 0.173), aa));
    paper = mix(paper, float3(0.92,0.25,0.13), mask(max(abs(v - 0.193) - 0.045, abs(x + 0.071) - 0.106), aa));
    paper = mix(paper, float3(0.73,0.79,0.87), mask(max(0.129 - x, v - 0.138), aa));
    paint(out, paper, show * mask(shape, aa));

    // Keep the incisors in front of the paper as its top edge slides behind them.
    float2 tooth = float2(abs(abs(q.x) - 0.034) - 0.016, abs(q.y - 0.503) - 0.036);
    float teeth = min(max(tooth.x, tooth.y), 0.0) + length(max(tooth, float2(0.0))) - 0.012;
    paint(out, float3(0.28,0.059,0.012), show * 0.51 * mask(teeth - 0.012, aa));
    paint(out, float3(1.0,0.981,0.915), show * mask(teeth, aa));

    // Tiny fingers grip the edges and follow the last scrap up to the teeth.
    float grip = catchUp * (1.0 - smoothstep(1.41, 1.61, c.time));
    float2 paw = float2(abs(x) - 0.271, y - min(0.256, end * 0.52) - 0.12 * (1.0 - grip));
    paw.y -= paw.x * 0.38;
    float dist = length(paw * float2(1.0, 0.84)) - 0.133 * grip;
    paint(out, float3(0.33,0.056,0.005), grip * 0.55 * mask(dist - 0.015, 0.043));
    float3 fur = mix(float3(0.76,0.18,0.02), float3(1,0.64,0.29), saturate(0.54 - 3.8 * paw.y));
    fur += 0.15 * falloff(length(paw + float2(0.045,0.072)) / 0.065);
    fur *= 1.0 - 0.31 * mask(abs(abs(paw.y) - 0.038) - 0.009, aa) * saturate(-paw.x * 12.0);
    paint(out, fur, grip * mask(dist, aa));

    for (int i = 0; i < 4; ++i) {
        float u = (c.time - impacts[i]) / 0.285;
        if (u <= 0 || u >= 1) continue;
        for (int j = 0; j < 4; ++j) {
            float side = j % 2 == 0 ? -1.0 : 1.0;
            float2 pos = float2(side * (0.16 + (0.37 + 0.09 * j) * u),
                                0.46 - (0.71 + 0.19 * j) * u + 1.07 * u * u);
            float2 bit = q - pos;
            float a = 8.0 * u + float(i + j);
            float2 dir = float2(cos(a),sin(a));
            float2 chip = abs(float2(dot(bit,dir),dot(bit,float2(-dir.y,dir.x))));
            paint(out, float3(1,0.96,0.79), (1-u) * mask(max(chip.x - 0.038, chip.y - 0.023),aa));
        }
    }
}

fragment float4 mercury_fragment(
    VertexOut in [[stage_in]],
    constant MercuryUniforms &u [[buffer(0)]],
    texture2d<float> wallpaper [[texture(0)]]
) {
    constexpr sampler bgSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 p = in.localP - u.centerOffset;
    float2 gaze = u.cursor / max(1.0, length(u.cursor));
    Chew c = {};
    if (u.tuck > 0.0) c = chewAt(u.tuck);
    // Fade in as well as out. Without a drag he's still glass when the upload starts.
    float chewing = smoothstep(0.0, 0.115, u.tuck) * smoothstep(0.0, 0.2, c.time);
    float engaged = saturate(u.drag + u.upload + chewing);
    float happy = smoothstep(0.07, 0.49, u.pulse);
    float worried = smoothstep(0.14, 0.65, u.error);
    float awake = smoothstep(0.0, 1.0, saturate(engaged + u.watching + happy + worried + u.feedback + u.awake));
    float blink = smoothstep(0.57, 0.71, u.pulse) * (1.0 - smoothstep(0.78, 0.93, u.pulse));
    float puff = max(u.upload * (0.14 + 0.86 * u.progress), smoothstep(0.51, 1.0, u.pulse));
    blink = max(blink * (1.0 - chewing), max(smoothstep(0.38, 0.91, c.bite), c.swallow));
    puff = max(puff, chewing * (0.76 * c.eaten + 0.36 * c.bite + 0.34 * c.swallow));
    float active = max(max(engaged, smoothstep(0.0, 1.0, u.feedback)), max(happy, worried));
    float elastic = sin((1.0 - u.pulse) * 13.0) * sq(u.pulse);
    float radius = 0.48 + 0.046 * u.hover * (1.0 - active) + 0.10 * active
                 + 0.036 * u.drag + 0.027 * elastic + 0.006 * sin(u.time * 3.2) * engaged;
    float2 d = p - gaze * (0.027 * u.hover + 0.069 * u.drag);
    float2 warped = d - gaze * dot(d, gaze) * 0.060 * u.drag;
    float2 q = float2(warped.x, -warped.y) / radius;
    float squash = 0.098 * c.bite - 0.048 * c.open - 0.066 * c.swallow;
    q *= float2(1.0 - 0.66 * squash, 1.0 + squash);
    q.y -= 0.089 * c.bite - 0.041 * c.open + 0.083 * c.swallow;
    float edge = headDistance(q);
    float2 gradient = float2(dfdx(edge), dfdy(edge));
    float aa = 0.64 * fwidth(q.x);
    float2 normal = gradient / max(1.3 * aa, length(gradient));
    float inside = mask(edge, aa);
    // Below the original 0.40× baseline, flatten the resting well down to a
    // faint outline. Hover and file activity bring its full contrast back.
    float shallow = saturate(u.gravity / 0.40);
    float relief = mix(shallow, 1.0, max(awake, u.hover));
    float detail = mix(0.35, 1.0, relief);
    float depth = saturate((u.gravity - 0.40) / 1.40);
    float edgeGuard = 1.0 - smoothstep(0.89, 1.0, max(length(p), max(abs(in.localP.x), abs(in.localP.y))));
    float4 out = float4(0.0);

    // Wallpaper is sampled only while resting on the matching display. Glass
    // compositing below doesn't need to know what's behind the panel.
    if (u.hasWallpaper > 0.5 && shallow > 0.0) {
        float rn = saturate(1.0 + edge);
        float2 direction = normalize(warped + 0.0001);
        float2 wall = float2(normal.x, -normal.y);
        float2 bend = mix(direction, wall, smoothstep(0.55, 0.95, rn));
        float2 offset = bend * u.gravity * (0.78 * sq(rn) * (1.0 - rn) - 0.065 * falloff(edge / 0.20));
        float2 dispersion = bend * 0.010 * shallow * sin(rn * PI);
        float3 color;
        color.r = sampleWallpaper(wallpaper, bgSampler, in.uv, offset + dispersion).r;
        color.g = sampleWallpaper(wallpaper, bgSampler, in.uv, offset).g;
        color.b = sampleWallpaper(wallpaper, bgSampler, in.uv, offset - dispersion).b;
        paint(out, color, mask(edge, 0.067) * shallow);
    }

    float light = dot(normal, float2(0.615, 0.789)) * smoothstep(-0.165, -0.054, edge);
    float top = max(-light, 0.0);
    float bottom = max(light, 0.0);
    float shadow = falloff((edge + 0.050) / (0.20 - 0.07 * depth));
    float contact = falloff((edge + 0.018) / 0.055);
    float gleam = falloff((edge + 0.011) / max(0.014, aa * 1.2));
    float dark = (0.075 + depth * 0.070 + 0.09 * u.hover) * inside +
                 (0.093 * contact + 0.124 * falloff((edge + 0.05) / 0.21)) * (1.0 - awake) +
                 top * (shadow * (0.15 + 0.15 * depth) + contact * (0.12 + 0.15 * depth));
    paint(out, float3(0.044, 0.047, 0.06), dark * mix(0.12, 1.0, relief));
    paint(out, float3(0.99, 0.98, 0.97), sq(bottom) * shadow * (0.17 + 0.14 * depth) * relief);

    if (awake > 0.0 && inside > 0.0) {
        float browLight = falloff(length(q + float2(0.26, 0.55)) / 0.84);
        float3 copper = mix(float3(0.76, 0.185, 0.035), float3(1.0, 0.395, 0.08),
                            saturate(0.38 + 0.51 * q.y + 0.33 * browLight));
        copper *= 1.0 - top * (0.30 * shadow + 0.14 * contact);
        paint(out, copper, inside * awake * 0.90);
        float4 face = out;
        expression(face, q, aa, float2(gaze.x, -gaze.y) * saturate(u.watching + u.drag), puff, blink, worried, c.open);
        out = mix(out, face, awake * inside);
        float2 innerEar = earSpace(q) + float2(0.0, 0.017);
        paint(out, float3(0.38, 0.066, 0.008), 0.44 * awake * mask(
            length(innerEar * float2(1.25, 1.0)) - 0.099, max(0.024, aa)));
    }

    // The three tapered cuts are the only facial details at rest.
    float2 cut = float2(0.020, 0.027) * relief;
    engrave(out, crown(q), crown(q - cut), max(aa, 0.015), (0.67 + 0.20 * awake) * detail, awake);

    float shimmer = 0.94 + 0.06 * cos(q.x * 4.0 + u.phase);
    float3 rim = mix(float3(1.0, 0.985, 0.975), float3(1.0, 0.31, 0.22), u.error);
    float strength = 0.17 + 0.14 * u.hover + 0.65 * u.error;
    strength *= 1.0 - 0.38 * u.hasWallpaper * u.bgLuma * shallow;
    paint(out, rim, (strength * contact * 0.35 + bottom * contact * (0.25 + 0.26 * awake)) * relief
          + (strength + sq(bottom) * (0.78 + depth * 0.21)) * gleam * shimmer * detail);
    paint(out, float3(1.0, 0.83, 0.63), awake * bottom * falloff(edge / 0.125) * 0.28);

    if (u.upload > 0.01) {
        // Orbit outside both ears with a dark keyline for bright wallpapers.
        float distance = abs(length(d) - radius * 1.325);
        float sweep = clockAngle01(d);
        float filled = 1.0 - smoothstep(u.progress - 0.004, u.progress + 0.004, sweep);
        if (u.progress >= 0.999) filled = 1.0;
        float thickness = max(0.014, aa * radius);
        paint(out, float3(0.15, 0.047, 0.01), 0.53 * u.upload * mask(distance - thickness - 0.014, 0.013));
        paint(out, mix(float3(0.72, 0.72, 0.75), float3(1.0, 0.405, 0.08), filled),
              (0.49 + 0.51 * filled) * u.upload * mask(distance - thickness, 0.008));
    }
    if (u.tuck > 0.0) eatPage(out, q, aa, c);
    if (u.pulse > 0.0) {
        float wave = falloff((length(d) - mix(0.94, 0.63, u.pulse)) / 0.042);
        paint(out, float3(0.47, 0.99, 0.76), 0.68 * u.pulse * wave);
    }
    return out * edgeGuard;
}
