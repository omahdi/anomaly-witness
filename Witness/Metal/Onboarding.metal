#include <metal_stdlib>
using namespace metal;

// Onboarding: one small film set read as picture, depth, points and mesh.
//
// Every surface, line and point asks `onb_reading` which reading owns its place in the room, so a
// scan front moving through space is what turns one reading into the next. The picture is lit
// analytically (sun through the window, soft window light, one mirror bounce): no textures, no loops
// longer than the four fronts.
//
// Room dimensions are repeated from `OnboardingRoom` in OnboardingSceneGeometry.swift.

constant float3 onb_ink = float3(0.949f, 0.949f, 0.937f);
constant float3 onb_red = float3(1.0f, 0.271f, 0.227f);

constant float onb_leftWall = -1.9f;
constant float onb_backWall = -1.9f;
constant float onb_wallHeight = 3.8f;
constant float2 onb_windowLow = float2(-1.30f, 0.88f);   // z, y
constant float2 onb_windowHigh = float2(1.10f, 3.20f);
constant float2 onb_windowPanes = float2(4.0f, 5.0f);
constant float3 onb_benchLow = float3(-0.61f, 0.0f, -0.35f);
constant float3 onb_benchHigh = float3(0.61f, 0.91f, 0.35f);
constant float4 onb_chromeBall = float4(-0.30f, 1.14f, 0.00f, 0.135f);
constant float4 onb_greyBall = float4(0.29f, 1.14f, -0.06f, 0.135f);
constant float3 onb_toSun = float3(-0.8010f, 0.5134f, 0.3081f);

// MARK: - Shared types (byte-exact with OnboardingSceneView.swift)

struct onb_Frame {
    float4x4 viewProj;
    float4x4 phoneProj;
    float4 eye;         // xyz, exposure
    float4 phone;       // xyz, how far its picture is open (0...1)
    float4 viewport;    // width px, height px, px per pt, seconds
    float4 veil;        // axis xy, start px, end px
    float4 base;        // reading weights: picture, depth, points, mesh. All zero is the bare drawing.
    float4 frontPlace[4];   // origin xyz, radius (0 = unused)
    float4 frontReading[4];
    float4 points;      // share shown, size pt, strength, status bar height px
    float4 marks;       // metres per px at one metre, to stand sparse points clear of their surface. 0 leaves them.
};

struct onb_Surface {
    packed_float3 position;
    packed_float3 normal;
    packed_float2 bary;
    float material;     // 0 plain, 1 floor, 2 glass, 3 chrome, 4 matte ball, 5 thin bars
    float albedo;
};

struct onb_Line {
    packed_float3 a;
    float width;
    packed_float3 b;
    float alpha;
    float group;
    float start;        // 0...1 along the camera path
    float end;
    float pad;
};

struct onb_LineStyle {
    float4x4 model;
    float4 tint;        // rgb, alpha
    float4 trim;        // from, to, kind (0 set, 1 path, 2 phone), body scale. For the phone: how far its view is held open
    float4 lens;        // tan half width, tan half height, picture plane m, focus m
    float4 groupsA;
    float4 groupsB;
};

struct onb_Point {
    packed_float3 position;
    packed_float3 normal;
    float seed;
    float albedo;
};

struct onb_IrisStyle {
    float4 place;       // centre px, opening px, ring px
    float4 look;        // turn, ring alpha, sound, edge alpha
};

// MARK: - The picture

static float onb_windowMask(float2 q, float soft) {
    float2 inside = smoothstep(onb_windowLow - soft, onb_windowLow + soft, q)
        * (1.0f - smoothstep(onb_windowHigh - soft, onb_windowHigh + soft, q));
    float2 size = onb_windowHigh - onb_windowLow;
    float2 cell = (q - onb_windowLow) / size * onb_windowPanes;
    float2 toBar = abs(fract(cell + 0.5f) - 0.5f) * size / onb_windowPanes;
    float2 bars = smoothstep(float2(0.017f - soft), float2(0.017f + soft), toBar);
    return inside.x * inside.y * bars.x * bars.y;
}

static float onb_sun(float3 p) {
    float t = max((onb_leftWall - p.x) / onb_toSun.x, 0.0f);
    return onb_windowMask(p.zy + t * onb_toSun.zy, 0.005f + 0.009f * t);
}

static float onb_ballBlocks(float3 p, float3 dir, float4 ball, float spread) {
    float3 to = ball.xyz - p;
    float along = dot(to, dir);
    if (along <= 0.0f) { return 0.0f; }
    float miss = sqrt(max(dot(to, to) - along * along, 0.0f));
    float soft = 0.004f + spread * along;
    return 1.0f - smoothstep(ball.w - soft, ball.w + soft, miss);
}

/// How much of the ray is blocked by the bench. The path length inside the box softens the edge.
static float onb_benchBlocks(float3 p, float3 dir, float reach) {
    float3 inv = 1.0f / (dir + select(float3(0.0f), float3(1e-5f), abs(dir) < 1e-5f));
    float3 a = (onb_benchLow - p) * inv;
    float3 b = (onb_benchHigh - p) * inv;
    float3 low = min(a, b);
    float3 high = max(a, b);
    float enter = max(max(low.x, low.y), max(low.z, 0.0f));
    float leave = min(min(high.x, high.y), min(high.z, reach));
    return smoothstep(0.0f, 0.035f, leave - enter);
}

static float onb_windowLight(float3 p, float3 n) {
    float3 v = float3(onb_leftWall, 2.0f, -0.1f) - p;
    float d2 = dot(v, v);
    float3 l = v * rsqrt(d2);
    float facing = saturate(dot(n, l) * 0.72f + 0.28f);
    return facing * (0.18f + 0.82f * saturate(-l.x)) * 5.2f / (d2 + 2.6f);
}

static float onb_corners(float3 p, float3 n) {
    float left = 1.0f - 0.5f * exp(-3.2f * (p.x - onb_leftWall)) * (1.0f - abs(n.x));
    float back = 1.0f - 0.5f * exp(-3.2f * (p.z - onb_backWall)) * (1.0f - abs(n.z));
    float ground = 1.0f - 0.45f * exp(-3.4f * p.y) * (1.0f - abs(n.y));
    float2 away = max(abs(p.xz) - onb_benchHigh.xz, 0.0f);
    float bench = 1.0f - 0.62f * exp(-5.5f * length(away)) * saturate(n.y) * step(p.y, 0.1f);
    return left * back * ground * bench;
}

static float onb_joints(float2 xz, float2 fw, float every, float halfWidth) {
    float2 d = abs(fract(xz / every + 0.5f) - 0.5f) * every;
    float2 cover = 1.0f - smoothstep(float2(halfWidth), halfWidth + max(fw, float2(1e-4f)) * 1.2f, d);
    cover *= 1.0f - smoothstep(float2(0.12f), float2(0.4f), fw / every);
    return max(cover.x, cover.y);
}

/// What the mirror ball sees: one bounce into the same room.
static float onb_mirror(float3 o, float3 d) {
    const float never = 1e6f;
    float tx = d.x < -1e-4f ? (onb_leftWall - o.x) / d.x : never;
    float tz = d.z < -1e-4f ? (onb_backWall - o.z) / d.z : never;
    float ty = d.y < -1e-4f ? -o.y / d.y : never;
    float tb = d.y < -1e-4f ? (onb_benchHigh.y - o.y) / d.y : never;
    float2 bench = abs(o.xz + d.xz * tb);
    if (tb < never && bench.x < onb_benchHigh.x && bench.y < onb_benchHigh.z) {
        float3 h = o + d * tb;
        return 0.44f * (onb_windowLight(h, float3(0, 1, 0)) + 1.5f * onb_sun(h));
    }
    float t = min(tx, min(ty, tz));
    if (t >= never) { return 0.015f + 0.05f * saturate(d.y); }
    float3 h = o + d * t;
    if (h.y > onb_wallHeight) { return 0.015f; }
    if (t == tx) {
        return mix(0.10f, 2.6f, onb_windowMask(h.zy, 0.01f));
    }
    float3 n = t == tz ? float3(0, 0, 1) : float3(0, 1, 0);
    float albedo = t == tz ? 0.60f : 0.36f;
    return albedo * onb_corners(h, n) * (0.05f + onb_windowLight(h, n) + 1.9f * onb_sun(h));
}

static float onb_picture(float3 p, float3 n, float3 toEye, float material, float albedo, float2 fw) {
    float light;
    if (material > 1.5f && material < 2.5f) {
        light = 1.35f + 0.35f * saturate((p.y - 0.8f) / 2.4f);
    } else if (material > 2.5f && material < 3.5f) {
        float3 r = reflect(-toEye, n);
        float rim = pow(1.0f - saturate(dot(n, toEye)), 4.0f);
        light = onb_mirror(p, r) * (0.82f + 0.18f * rim);
        float glint = saturate(dot(r, onb_toSun));
        light += 3.0f * smoothstep(0.985f, 0.998f, glint);
    } else {
        float3 lifted = p + n * 0.004f;
        float sun = saturate(dot(n, onb_toSun));
        if (sun > 0.0f) {
            sun *= onb_sun(p);
            if (material < 3.5f || material > 4.5f) {
                sun *= 1.0f - onb_ballBlocks(lifted, onb_toSun, onb_chromeBall, 0.012f);
                sun *= 1.0f - onb_ballBlocks(lifted, onb_toSun, onb_greyBall, 0.012f);
                sun *= 1.0f - onb_benchBlocks(lifted, onb_toSun, 20.0f);
            }
        }
        if (material > 0.5f && material < 1.5f) {
            albedo *= 1.0f - 0.5f * onb_joints(p.xz, fw, 1.2f, 0.005f);
            albedo *= 1.0f - smoothstep(1.3f, 3.3f, length(p.xz + 0.35f));
        }
        light = albedo * onb_corners(p, n) * (0.05f + onb_windowLight(p, n) + 3.1f * sun);
    }
    return sqrt(1.0f - exp(-1.55f * light));
}

// MARK: - Readings

/// Weights for picture, depth, points and mesh at one place. Later fronts paint over earlier ones.
static float4 onb_reading(float3 p, constant onb_Frame &f, float soft) {
    float4 w = f.base;
    for (int i = 0; i < 4; i++) {
        float radius = f.frontPlace[i].w;
        if (radius <= 0.0f) { continue; }
        float behind = radius - distance(p, f.frontPlace[i].xyz);
        w = mix(w, f.frontReading[i], smoothstep(-soft, soft, behind));
    }
    return w;
}

/// The part of the room the phone is filming. x: covered, y: distance to the frame edge in frame units.
static float2 onb_filmed(float3 p, float3 n, constant onb_Frame &f) {
    float open = f.phone.w;
    if (open <= 0.001f) { return float2(0.0f, -1.0f); }
    float4 q = f.phoneProj * float4(p, 1.0f);
    if (q.w <= 0.02f) { return float2(0.0f, -1.0f); }
    float2 ndc = abs(q.xy / q.w) / open;
    float inside = 1.0f - max(ndc.x, ndc.y);
    if (inside < -0.05f) { return float2(0.0f, inside); }
    // Only the bench hides things from the phone. What the two balls hide would read as holes in the wall.
    float3 to = f.phone.xyz - p;
    float reach = length(to);
    float3 dir = to / reach;
    float seen = smoothstep(0.0f, 0.04f, dot(n, dir));
    seen *= 1.0f - onb_benchBlocks(p + n * 0.006f, dir, reach);
    return float2(seen, inside);
}

/// The set runs out of room at two ends. It fades there instead of showing a cut.
static float onb_ends(float3 p) {
    return 1.0f - smoothstep(1.5f, 2.3f, max(p.x, p.z));
}

static float onb_veil(float2 pixel, constant onb_Frame &f) {
    float status = mix(0.30f, 1.0f, smoothstep(f.points.w * 0.55f, f.points.w * 1.35f, pixel.y));
    return f.eye.w * status * (1.0f - smoothstep(f.veil.z, f.veil.w, dot(pixel, f.veil.xy)));
}

// MARK: - Surfaces

struct onb_SurfaceOut {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float2 bary;
    float material [[flat]];
    float albedo [[flat]];
};

vertex onb_SurfaceOut onb_surface_vertex(
    const device onb_Surface *vertices [[buffer(0)]],
    constant onb_Frame &f [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    onb_Surface v = vertices[vid];
    onb_SurfaceOut out;
    out.world = float3(v.position);
    out.position = f.viewProj * float4(out.world, 1.0f);
    out.normal = float3(v.normal);
    out.bary = float2(v.bary);
    out.material = v.material;
    out.albedo = v.albedo;
    return out;
}

fragment float4 onb_surface_fragment(
    onb_SurfaceOut in [[stage_in]],
    constant onb_Frame &f [[buffer(1)]]
) {
    float3 p = in.world;
    float3 n = normalize(in.normal);
    float3 toEye = normalize(f.eye.xyz - p);
    float px = f.viewport.z;
    float2 fwXZ = fwidth(p.xz);
    float3 bary = float3(in.bary, 1.0f - in.bary.x - in.bary.y);
    float3 fwBary = fwidth(bary);
    float range = distance(p, f.phone.xyz);
    float fwRange = max(fwidth(range), 1e-5f);
    float facing = saturate(dot(n, toEye));
    float fwFacing = max(fwidth(facing), 1e-4f);
    float2 filmed = onb_filmed(p, n, f);
    float fwFilmed = max(fwidth(filmed.y), 1e-5f);

    float veil = onb_veil(in.position.xy, f);
    if (veil <= 0.002f) { return float4(0, 0, 0, 1); }

    float4 w = onb_reading(p, f, 0.004f);
    float bare = saturate(1.0f - w.x - w.y - w.z - w.w);
    bool glass = in.material > 1.5f && in.material < 2.5f;
    bool ball = in.material > 2.5f && in.material < 4.5f;

    float covered = filmed.x * smoothstep(-0.5f, 0.5f, filmed.y / fwFilmed);
    float picture = 0.0f;
    if (w.x + w.w + covered > 0.002f) {
        picture = onb_picture(p, n, toEye, in.material, in.albedo, fwXZ);
    }

    // Depth: flat steps of tone with a hairline at every step.
    float steps = range / 0.125f;
    float fwSteps = fwRange / 0.125f;
    float nearest = abs(fract(steps + 0.5f) - 0.5f) / fwSteps;
    float major = abs(fract(steps * 0.25f + 0.5f) - 0.5f) / (fwSteps * 0.25f);
    float fine = 1.0f - smoothstep(0.16f, 0.42f, fwSteps);
    float ring = (1.0f - smoothstep(0.20f * px, 0.20f * px + 1.0f, nearest)) * 0.42f * fine;
    ring = max(ring, (1.0f - smoothstep(0.30f * px, 0.30f * px + 1.0f, major)) * 0.95f);
    float tone = 0.30f * exp(-0.55f * (floor(steps) * 0.125f));
    float falloff = exp(-0.16f * max(range - 1.5f, 0.0f));
    float depth = glass ? 0.0f : tone + (in.material > 4.5f ? 0.0f : ring * falloff);

    // Mesh: the scanned triangles, lit by what they were scanned from.
    float3 toEdge = bary / max(fwBary, float3(1e-5f));
    float edge = min(toEdge.x, min(toEdge.y, toEdge.z));
    float wire = (1.0f - smoothstep(0.12f * px, 0.12f * px + 1.0f, edge))
        * (1.0f - smoothstep(0.25f, 0.6f, max(fwBary.x, max(fwBary.y, fwBary.z))));
    float mesh = glass ? 0.0f : wire * (0.20f + 0.62f * picture);

    // Bare: floor squares and the outline of the two balls.
    float drawing = 0.0f;
    if (in.material > 0.5f && in.material < 1.5f) {
        drawing = 0.20f * onb_joints(p.xz, fwXZ, 0.5f, 0.0008f) * (1.0f - smoothstep(1.4f, 3.4f, length(p.xz + 0.2f)));
    }
    float rim = ball ? 1.0f - smoothstep(0.7f * px, 0.7f * px + 1.0f, facing / fwFacing) : 0.0f;

    float value = w.x * picture + w.y * depth + w.w * mesh + max(bare, 0.5f * w.z) * drawing;
    value = max(value, rim * (0.75f * bare + 0.5f * w.y + 0.5f * w.w + 0.35f * w.z));

    // The phone's own frame: the picture where it points, with a crisp border.
    value = mix(value, picture, covered);
    float border = abs(filmed.y) / fwFilmed;
    value = max(value, filmed.x * (1.0f - smoothstep(0.34f * px, 0.34f * px + 1.0f, border)) * step(0.001f, f.phone.w));

    // The scan fronts: one bright line and three quieter ones behind it.
    for (int i = 0; i < 4; i++) {
        float radius = f.frontPlace[i].w;
        if (radius <= 0.0f) { continue; }
        float d = distance(p, f.frontPlace[i].xyz);
        float fw = max(fwidth(d), 1e-5f);
        float behind = radius - d;
        float line = 1.0f - smoothstep(0.5f * px, 0.5f * px + 1.0f, abs(behind) / fw);
        float echo = 0.0f;
        if (behind > 0.02f && behind < 0.24f) {
            float k = behind / 0.06f;
            float at = abs(fract(k + 0.5f) - 0.5f) * 0.06f / fw;
            echo = (1.0f - smoothstep(0.2f * px, 0.2f * px + 1.0f, at)) * (0.55f - 0.12f * round(k));
        }
        value = max(value, max(line, echo));
    }

    return float4(onb_ink * saturate(value * veil * onb_ends(p)), 1.0f);
}

// MARK: - The phone's body: black, so the lines behind it stay behind it

vertex float4 onb_body_vertex(
    constant onb_Frame &f [[buffer(1)]],
    constant onb_LineStyle &style [[buffer(2)]],
    constant float4 *box [[buffer(3)]],
    uint vid [[vertex_id]]
) {
    // Two triangles per face, three faces per triple of axes, both signs.
    uint face = vid / 6;
    uint corner = vid % 6;
    float2 uv = float2(corner == 1 || corner == 2 || corner == 4, corner == 2 || corner == 4 || corner == 5) * 2.0f - 1.0f;
    float side = face < 3 ? 1.0f : -1.0f;
    uint axis = face % 3;
    float3 c = axis == 0 ? float3(side, uv) : axis == 1 ? float3(uv.x, side, uv.y) : float3(uv, side);
    float3 local = (box[0].xyz + c * box[1].xyz) * style.trim.w;
    return f.viewProj * (style.model * float4(local, 1.0f));
}

fragment float4 onb_body_fragment() {
    return float4(0, 0, 0, 1);
}

// MARK: - Lines

struct onb_LineOut {
    float4 position [[position]];
    float2 local [[center_no_perspective]];
    float3 world;
    float along;
    float2 shape [[flat]];      // length px, half width px
    float alpha [[flat]];
};

static float onb_wave(float x, float t) {
    float v = 0.50f * sin(x * 18.85f + t * 5.1f) + 0.32f * sin(x * 43.98f - t * 7.3f) + 0.24f * sin(x * 87.96f + t * 11.7f);
    float swell = 0.55f + 0.45f * sin(t * 1.9f + x * 6.2832f);
    return abs(v) * swell;
}

vertex onb_LineOut onb_line_vertex(
    const device onb_Line *lines [[buffer(0)]],
    constant onb_Frame &f [[buffer(1)]],
    constant onb_LineStyle &style [[buffer(2)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    onb_Line l = lines[iid];
    float3 a = float3(l.a);
    float3 b = float3(l.b);
    float alpha = l.alpha * style.tint.a;
    float width = l.width;
    bool onTop = false;

    if (style.trim.z > 1.5f) {
        int group = int(l.group + 0.5f);
        alpha *= group < 4 ? style.groupsA[group] : style.groupsB[group - 4];
        float2 lens = style.lens.xy;
        if (group == 0) {
            a *= style.trim.w;
            b *= style.trim.w;
        } else if (group == 1) {
            float2 open = lens * max(f.phone.w, style.trim.x);
            a = float3(a.xy * open * a.z, -a.z) * style.lens.z;
            b = float3(b.xy * open * b.z, -b.z) * style.lens.z;
        } else if (group == 2 || group == 3) {
            float2 wide = float2(0.36f, 0.56f);
            float reach = 0.40f * (group == 2 ? style.groupsA.z : style.groupsA.w);
            a = float3(a.xy * wide * a.z, a.z) * reach;
            b = float3(b.xy * wide * b.z, b.z) * reach;
        } else if (group == 4) {
            // Focus is a reading, not an object: it draws over the set.
            float focus = style.lens.w * style.groupsB.x;
            a = float3(a.xy, -a.z * focus);
            b = float3(b.xy, -b.z * focus);
            onTop = true;
        } else if (group == 5) {
            float reach = style.groupsB.y;
            float wave = onb_wave(l.start, f.viewport.w) * reach;
            float radius = 0.27f * (0.86f + 0.14f * reach);
            b = a * (radius + 0.010f + 0.085f * wave);
            a = a * radius;
        } else {
            a = float3(a.xy * lens * a.z, -a.z) * 7.0f;
            b = float3(b.xy * lens * b.z, -b.z) * 7.0f;
        }
        a = (style.model * float4(a, 1.0f)).xyz;
        b = (style.model * float4(b, 1.0f)).xyz;
    } else if (style.trim.z > 0.5f) {
        if (l.end > l.start) {
            float from = saturate((style.trim.x - l.start) / (l.end - l.start));
            float to = saturate((style.trim.y - l.start) / (l.end - l.start));
            float3 span = b - a;
            b = a + span * to;
            a = a + span * from;
            if (to <= from) { alpha = 0.0f; }
        } else {
            // Drop lines and beads grow in as the camera passes them.
            float grown = smoothstep(0.0f, 0.03f, style.trim.y - l.start) * smoothstep(-0.03f, 0.0f, l.start - style.trim.x);
            b = mix(a, b, grown);
            width *= grown;
            alpha *= grown;
        }
    }

    // A hair towards the eye, so lines win over the surfaces they lie on.
    a += (f.eye.xyz - a) * 0.0022f;
    b += (f.eye.xyz - b) * 0.0022f;

    float4 ca = f.viewProj * float4(a, 1.0f);
    float4 cb = f.viewProj * float4(b, 1.0f);
    const float nearW = 0.08f;

    onb_LineOut out;
    if (alpha <= 0.003f || (ca.w < nearW && cb.w < nearW)) {
        out.position = float4(0, 0, -2, 1);
        out.local = 0; out.world = 0; out.along = 0; out.shape = 0; out.alpha = 0;
        return out;
    }
    if (ca.w < nearW) {
        float k = (nearW - ca.w) / (cb.w - ca.w);
        ca = mix(ca, cb, k); a = mix(a, b, k);
    } else if (cb.w < nearW) {
        float k = (nearW - cb.w) / (ca.w - cb.w);
        cb = mix(cb, ca, k); b = mix(b, a, k);
    }

    float2 halfSize = f.viewport.xy * 0.5f;
    float2 pa = ca.xy / ca.w * halfSize;
    float2 pb = cb.xy / cb.w * halfSize;
    float2 dir = pb - pa;
    float length2 = length(dir);
    dir = length2 > 1e-3f ? dir / length2 : float2(1, 0);
    float2 across = float2(-dir.y, dir.x);
    float halfWidth = 0.5f * width * f.viewport.z;
    float pad = halfWidth + 1.0f;
    bool far = (vid & 1) != 0;
    float side = (vid & 2) != 0 ? 1.0f : -1.0f;
    float4 c = far ? cb : ca;
    float2 at = (far ? pb : pa) + dir * (far ? pad : -pad) + across * side * pad;

    out.position = float4(at / halfSize * c.w, onTop ? 0.0f : c.z, c.w);
    out.local = float2(far ? length2 + pad : -pad, side * pad);
    out.world = far ? b : a;
    out.along = far ? l.end : l.start;
    out.shape = float2(length2, halfWidth);
    out.alpha = alpha;
    return out;
}

static float onb_stroke(onb_LineOut in) {
    float x = clamp(in.local.x, 0.0f, in.shape.x);
    float d = length(in.local - float2(x, 0.0f));
    return saturate(in.shape.y + 0.5f - d) * min(1.0f, in.shape.y * 2.0f);
}

/// Edges of the set. They belong to the drawing, so the picture has none and the mesh has them all.
fragment float4 onb_edge_fragment(
    onb_LineOut in [[stage_in]],
    constant onb_Frame &f [[buffer(1)]],
    constant onb_LineStyle &style [[buffer(2)]]
) {
    float4 w = onb_reading(in.world, f, 0.02f);
    float bare = saturate(1.0f - w.x - w.y - w.z - w.w);
    float show = 0.72f * bare + 0.16f * w.y + 0.14f * w.z + 1.0f * w.w;
    if (f.phone.w > 0.001f) {
        float4 q = f.phoneProj * float4(in.world, 1.0f);
        float2 ndc = abs(q.xy / max(q.w, 0.02f)) / f.phone.w;
        show *= q.w > 0.02f && max(ndc.x, ndc.y) < 1.0f ? 0.0f : 1.0f;
    }
    float floorFade = in.world.y < 0.02f ? 1.0f - smoothstep(1.6f, 3.4f, length(in.world.xz + 0.2f)) : 1.0f;
    float alpha = in.alpha * show * floorFade * onb_ends(in.world) * onb_stroke(in) * onb_veil(in.position.xy, f);
    return float4(style.tint.rgb * alpha, alpha);
}

/// The camera path and the phone.
fragment float4 onb_line_fragment(
    onb_LineOut in [[stage_in]],
    constant onb_Frame &f [[buffer(1)]],
    constant onb_LineStyle &style [[buffer(2)]]
) {
    float alpha = in.alpha * onb_stroke(in) * onb_veil(in.position.xy, f);
    return float4(style.tint.rgb * alpha, alpha);
}

// MARK: - Points

struct onb_PointOut {
    float4 position [[position]];
    float size [[point_size]];
    float diameter [[flat]];    // point_size cannot be read back in the fragment stage
    float alpha [[flat]];
};

vertex onb_PointOut onb_point_vertex(
    const device onb_Point *points [[buffer(0)]],
    constant onb_Frame &f [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    onb_Point pt = points[vid];
    float3 p = float3(pt.position);
    float3 n = float3(pt.normal);

    onb_PointOut out;
    out.position = float4(0, 0, -2, 1);
    out.size = 1.0f;
    out.diameter = 1.0f;
    out.alpha = 0.0f;

    // Seen from the side, the bench top would gather sparse points into a solid patch.
    bool sparse = f.marks.x > 0.0f;
    bool onBench = n.y > 0.5f && p.y > 0.5f && p.y < 1.0f;
    float share = f.points.x * (sparse && onBench ? 0.45f : 1.0f);

    float show = onb_reading(p, f, 0.05f).z * smoothstep(0.0f, 0.02f, share - pt.seed);
    if (f.phone.w > 0.001f && show > 0.01f) {
        // The phone's picture is solid, so it has no points on it. Nor do the far sides of the balls in it.
        float2 filmed = onb_filmed(p, n, f);
        float toBall = min(distance(p, onb_chromeBall.xyz), distance(p, onb_greyBall.xyz));
        float solid = sparse && toBall < onb_greyBall.w + 0.01f ? 1.0f : filmed.x;
        show *= 1.0f - solid * step(0.0f, filmed.y);
    }
    if (show <= 0.01f) { return out; }

    // A fresh reading is noisy: each point settles along its ray just behind the front.
    float fresh = 0.0f;
    for (int i = 0; i < 4; i++) {
        float radius = f.frontPlace[i].w;
        if (radius <= 0.0f || f.frontReading[i].z <= 0.0f) { continue; }
        float3 from = p - f.frontPlace[i].xyz;
        float d = length(from);
        float behind = radius - d;
        if (behind <= -0.05f) { continue; }
        float k = exp(-4.2f * max(behind, 0.0f));
        float scatter = fract(pt.seed * 917.31f) - 0.5f;
        p += from / d * scatter * 0.55f * k;
        fresh = max(fresh, k);
    }

    float light = onb_picture(float3(pt.position), n, normalize(f.eye.xyz - p), 4.0f, pt.albedo, float2(0.01f));
    p += (f.eye.xyz - p) * 0.0016f;
    float4 clip = f.viewProj * float4(p, 1.0f);
    if (clip.w < 0.1f) { return out; }
    float floorFade = p.y < 0.02f ? 1.0f - smoothstep(1.3f, 3.2f, length(p.xz + 0.3f)) : 1.0f;

    out.position = clip;
    out.size = clamp(f.points.y * f.viewport.z * clamp(4.2f / clip.w, 0.55f, 1.8f) * (1.0f + 0.5f * fresh), 1.6f, 14.0f);
    out.diameter = out.size;
    if (sparse) {
        // Sparse points are big enough for a floor seen at a shallow angle to cut them in half.
        float3 toEye = normalize(f.eye.xyz - p);
        float facing = dot(n, toEye);
        float slope = sqrt(saturate(1.0f - facing * facing)) / max(facing, 0.05f);
        float lift = facing > 0.0f ? min(0.5f * out.size * f.marks.x * clip.w * slope, 0.12f) : 0.0f;
        out.position = f.viewProj * float4(p + toEye * lift, 1.0f);
    }
    out.alpha = saturate((0.30f + 1.05f * light + 0.5f * fresh) * show * f.points.z) * floorFade * onb_ends(p);
    return out;
}

fragment float4 onb_point_fragment(
    onb_PointOut in [[stage_in]],
    float2 at [[point_coord]],
    constant onb_Frame &f [[buffer(1)]]
) {
    float d = length(at - 0.5f) * in.diameter;
    float alpha = saturate(0.5f * in.diameter - d) * in.alpha * onb_veil(in.position.xy, f);
    return float4(onb_ink * alpha, alpha);
}

// MARK: - The shutter

vertex float4 onb_iris_vertex(uint vid [[vertex_id]]) {
    return float4(vid == 1 ? 3.0f : -1.0f, vid == 2 ? 3.0f : -1.0f, 0.0f, 1.0f);
}

/// Nine blades drawn as black faces with hairline edges, inside a ring that carries the sound.
fragment float4 onb_iris_fragment(
    float4 position [[position]],
    constant onb_Frame &f [[buffer(1)]],
    constant onb_IrisStyle &iris [[buffer(2)]]
) {
    const int blades = 9;
    const float slice = 6.2831853f / 9.0f;
    float px = f.viewport.z;
    float2 p = position.xy - iris.place.xy;
    float open = iris.place.z;
    float ringRadius = iris.place.w;
    float reach = length(p);

    // Bending the pixel's angle with its distance from the opening bows the straight blade edges.
    float turn = iris.look.x + 0.62f * (reach - open) / ringRadius;
    float s = sin(turn);
    float c = cos(turn);
    float2 q = float2(c * p.x - s * p.y, s * p.x + c * p.y);

    float outside = -1e6f;
    float seam = 1e6f;
    float start = -open * tan(slice * 0.5f);
    for (int i = 0; i < blades; i++) {
        float angle = slice * float(i);
        float2 n = float2(cos(angle), sin(angle));
        float d = dot(q, n) - open;
        outside = max(outside, d);
        if (q.y * n.x - q.x * n.y > start) { seam = min(seam, abs(d)); }
    }
    float cover = smoothstep(-0.7f, 0.7f, outside);

    float within = 1.0f - smoothstep(ringRadius - 0.5f, ringRadius + 0.5f, reach);
    float value = 0.42f * (1.0f - smoothstep(0.22f * px, 0.22f * px + 1.0f, seam)) * within * cover;
    value = max(value, iris.look.w * (1.0f - smoothstep(0.42f * px, 0.42f * px + 1.0f, abs(outside))));

    float ring = 0.85f * (1.0f - smoothstep(0.40f * px, 0.40f * px + 1.0f, abs(reach - ringRadius)));
    float outer = 0.30f * (1.0f - smoothstep(0.18f * px, 0.18f * px + 1.0f, abs(reach - ringRadius - 5.0f * px)));

    const float count = 144.0f;
    float around = atan2(p.x, -p.y) / 6.2831853f + 0.5f;
    float slot = around * count;
    float index = floor(slot);
    float gap = abs(fract(slot) - 0.5f) * 6.2831853f * reach / count;
    float major = fmod(index, 12.0f) < 0.5f ? 1.0f : 0.0f;
    float tall = (3.5f + 3.5f * major + 15.0f * iris.look.z * onb_wave(index / count, f.viewport.w)) * px;
    float inner = ringRadius + 9.0f * px;
    float tick = (1.0f - smoothstep(0.24f * px, 0.24f * px + 1.0f, gap))
        * smoothstep(inner - 0.5f, inner + 0.5f, reach) * (1.0f - smoothstep(inner + tall - 0.5f, inner + tall + 0.5f, reach));
    value = max(value, iris.look.y * max(max(ring, outer), tick * (0.45f + 0.45f * major)));

    // The index mark on the lens barrel.
    float2 m = float2(p.x, p.y + ringRadius - 3.0f * px);
    float mark = (1.0f - smoothstep(0.8f * px, 0.8f * px + 1.0f, abs(m.x)))
        * (1.0f - smoothstep(4.5f * px, 4.5f * px + 1.0f, abs(m.y - 4.5f * px)));
    mark *= iris.look.y;

    float3 rgb = mix(onb_ink * value, onb_red, mark);
    float alpha = max(cover, max(value, mark));
    return float4(rgb * alpha * f.eye.w, alpha);
}