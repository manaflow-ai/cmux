// Source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/TranscriptShaders.swift (feat-cmux-next-metal-transcript):
// the same instanced-quad pipeline compiled from source; here with per-instance clip, fade and rotation and three
// more kinds (tinted mask, soft shadow, spinner arc). Dedupe into one shared package later.
import simd

/// One quad as the shader reads it (128 bytes; `ListShaders.source`'s `Instance`, member for member).
struct ListQuad {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var uv: SIMD4<Float> = .zero
    var color: SIMD4<Float>
    var strokeColor: SIMD4<Float> = .zero
    var clip: SIMD4<Float> = ListQuad.noClip
    var fade: SIMD2<Float> = .zero
    var radius: Float = 0
    var stroke: Float = 0
    var rotation: Float = 0
    var param0: Float = 0
    var param1: Float = 0
    var corners: UInt32 = 15
    var kind: UInt32
    var pad: UInt32 = 0

    static let noClip = SIMD4<Float>(-1e9, -1e9, 1e9, 1e9)
    /// `corners`' bit for a continuous corner curve (`ListCornerCurve.continuous`); bits 1...8 name the corners.
    static let continuousCorners: UInt32 = 1 << 16

    /// `a` within `b`, both clips (minX, minY, maxX, maxY).
    @inline(__always)
    static func intersect(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4(Swift.max(a.x, b.x), Swift.max(a.y, b.y), Swift.min(a.z, b.z), Swift.min(a.w, b.w))
    }

    enum Kind: UInt32 {
        case coverageGlyph = 0, colorGlyph = 1, rect = 2, image = 3, mask = 4, shadow = 5, spinner = 6
    }

    init(origin: SIMD2<Float>, size: SIMD2<Float>, color: SIMD4<Float>, kind: Kind) {
        self.origin = origin
        self.size = size
        self.color = color
        self.kind = kind.rawValue
    }
}

/// The list's one pipeline, compiled from source at startup so the package needs no metallib step on either
/// platform.
enum ListShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Instance {
        float2 origin;      // top-left, pixels, viewport space (before rotation)
        float2 size;        // pixels
        float4 uv;          // atlas pixels: x, y, width, height
        float4 color;       // straight sRGB; .a is the opacity
        float4 strokeColor;
        float4 clip;        // pixels: minX, minY, maxX, maxY
        float2 fade;        // pixels: x at full alpha, x at none (equal: no fade)
        float radius;       // pixels
        float stroke;       // pixels: a border inside the edge
        float rotation;     // radians around the quad's centre, clockwise on screen
        float param0;       // shadow: blur; spinner: line width
        float param1;       // spinner: sweep, a fraction of a turn
        uint corners;       // 1 TL, 2 TR, 4 BR, 8 BL; 16: continuous curve
        uint kind;          // 0 coverage glyph, 1 colour glyph, 2 rect, 3 image, 4 tinted mask, 5 shadow, 6 spinner
        uint pad;
    };

    struct Fragment {
        float4 position [[position]];
        float2 local;       // pixels from the quad's top-left, unrotated
        float2 uv;
        float4 color;
        float4 strokeColor;
        float4 clip;
        float2 fade;
        float2 size;
        float radius;
        float stroke;
        float param0;
        float param1;
        uint corners;
        uint kind;
    };

    vertex Fragment list_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                const device Instance *instances [[buffer(0)]],
                                constant float2 &viewport [[buffer(1)]]) {
        Instance i = instances[iid];
        float2 corner = float2(float(vid & 1), float((vid >> 1) & 1));
        float2 local = corner * i.size;
        float2 center = i.size * 0.5;
        float s = sin(i.rotation), c = cos(i.rotation);
        float2 d = local - center;
        float2 turned = float2(d.x * c - d.y * s, d.x * s + d.y * c);
        float2 pixel = i.origin + center + turned;
        Fragment out;
        out.position = float4(pixel.x / viewport.x * 2.0 - 1.0, 1.0 - pixel.y / viewport.y * 2.0, 0, 1);
        out.local = local;
        out.uv = i.uv.xy + corner * i.uv.zw;
        out.color = i.color;
        out.strokeColor = i.strokeColor;
        out.clip = i.clip;
        out.fade = i.fade;
        out.size = i.size;
        out.radius = i.radius;
        out.stroke = i.stroke;
        out.param0 = i.param0;
        out.param1 = i.param1;
        out.corners = i.corners;
        out.kind = i.kind;
        return out;
    }

    float rounded_distance(float2 local, float2 size, float radius, uint corners) {
        float2 center = size * 0.5;
        float2 p = local - center;
        bool right = p.x > 0;
        bool bottom = p.y > 0;
        uint bit = bottom ? (right ? 4u : 8u) : (right ? 2u : 1u);
        float r = (corners & bit) != 0 ? min(radius, min(size.x, size.y) * 0.5) : 0.0;
        float2 q = abs(p) - (center - r);
        return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    }

    // Apple's continuous corner (ListContinuousCorner): the unit fields sampled in the corner's square, scaled by the
    // radius; the straight edges past it are the box's. A corner that does not fit (1.528 r past half the shorter side)
    // takes the measured shapes for its fit ratio, between the two nearest slices (a capsule is slice 0).
    float continuous_distance(float2 local, float2 size, float radius, uint corners, texture2d_array<float> field) {
        float2 center = size * 0.5;
        float2 p = local - center;
        bool right = p.x > 0;
        bool bottom = p.y > 0;
        uint bit = bottom ? (right ? 4u : 8u) : (right ? 2u : 1u);
        float halfSide = min(size.x, size.y) * 0.5;
        float r = (corners & bit) != 0 ? min(radius, halfSide) : 0.0;
        float2 q = abs(p) - (center - r);
        float circular = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
        if (r < 0.01) { return circular; }
        float2 e = center - abs(p);
        float extent = \(ListContinuousCorner.extent) * r;
        if (e.x >= extent || e.y >= extent) { return circular; }
        constexpr sampler fieldSampler(coord::normalized, filter::linear, address::clamp_to_edge);
        const float side = \(Double(ListContinuousCorner.side));
        const float last = \(Double(ListContinuousCorner.slices - 1));
        float fit = clamp((halfSide / r - 1.0) / (\(ListContinuousCorner.extent) - 1.0), 0.0, 1.0) * last;
        uint lower = uint(floor(fit));
        uint upper = min(lower + 1u, uint(last));
        float2 uv = (min(max(e, 0.0) / r, \(ListContinuousCorner.span)) / \(ListContinuousCorner.span)) * ((side - 1.0) / side) + 0.5 / side;
        float low = field.sample(fieldSampler, uv, lower, level(0)).r;
        float high = field.sample(fieldSampler, uv, upper, level(0)).r;
        float unit = mix(low, high, fit - float(lower)) * \(2 * ListContinuousCorner.range) - \(ListContinuousCorner.range);
        return unit * r + length(min(e, 0.0));
    }

    float shape_distance(float2 local, float2 size, float radius, uint corners, texture2d_array<float> field) {
        return (corners & \(ListQuad.continuousCorners)u) != 0 ? continuous_distance(local, size, radius, corners, field)
                                    : rounded_distance(local, size, radius, corners);
    }

    fragment float4 list_fragment(Fragment in [[stage_in]],
                                  texture2d<float> mono [[texture(0)]],
                                  texture2d<float> colorAtlas [[texture(1)]],
                                  texture2d_array<float> cornerField [[texture(2)]]) {
        constexpr sampler pixelLinear(coord::pixel, filter::linear, address::clamp_to_edge);
        float2 p = in.position.xy;
        float clipAlpha = saturate(p.x - in.clip.x + 0.5) * saturate(in.clip.z - p.x + 0.5)
                        * saturate(p.y - in.clip.y + 0.5) * saturate(in.clip.w - p.y + 0.5);
        if (in.fade.x != in.fade.y) {
            clipAlpha *= 1.0 - saturate((p.x - in.fade.x) / (in.fade.y - in.fade.x));
        }
        if (clipAlpha <= 0.0) { discard_fragment(); }
        float4 c = in.color;
        float4 out;
        switch (in.kind) {
        case 0: {
            float coverage = mono.sample(pixelLinear, in.uv).r;
            out = float4(c.rgb * c.a * coverage, c.a * coverage);
            break;
        }
        case 1: {
            out = colorAtlas.sample(pixelLinear, in.uv) * c.a;
            break;
        }
        case 3: {
            float coverage = saturate(0.5 - shape_distance(in.local, in.size, in.radius, in.corners, cornerField));
            out = colorAtlas.sample(pixelLinear, in.uv) * c.a * coverage;
            break;
        }
        case 4: {
            float coverage = colorAtlas.sample(pixelLinear, in.uv).a;
            out = float4(c.rgb * c.a * coverage, c.a * coverage);
            break;
        }
        case 5: {
            float blur = max(in.param0, 0.5);
            float d = shape_distance(in.local - blur, in.size - 2.0 * blur, in.radius, in.corners, cornerField);
            float a = c.a * (1.0 - smoothstep(-blur, blur, d));
            out = float4(c.rgb * a, a);
            break;
        }
        case 6: {
            float2 q = in.local - in.size * 0.5;
            float lw = in.param0;
            float r = min(in.size.x, in.size.y) * 0.5 - lw * 0.5;
            float ring = saturate(0.5 - (abs(length(q) - r) - lw * 0.5));
            // 0 at the top, growing clockwise on screen.
            float angle = atan2(q.x, -q.y);
            if (angle < 0.0) { angle += 2.0 * M_PI_F; }
            float sweep = clamp(in.param1, 0.0, 1.0) * 2.0 * M_PI_F;
            float arc = saturate((sweep - angle) * r + 0.5) * saturate(angle * r + 0.5);
            float2 e0 = float2(0.0, -r);
            float2 e1 = float2(sin(sweep) * r, -cos(sweep) * r);
            float caps = max(saturate(0.5 - (length(q - e0) - lw * 0.5)), saturate(0.5 - (length(q - e1) - lw * 0.5)));
            float a = c.a * max(ring * arc, caps);
            out = float4(c.rgb * a, a);
            break;
        }
        default: {
            float d = shape_distance(in.local, in.size, in.radius, in.corners, cornerField);
            float outer = saturate(0.5 - d);
            float4 fill = float4(c.rgb * c.a, c.a);
            if (in.stroke > 0) {
                float inner = saturate(0.5 - (d + in.stroke));
                float4 s = float4(in.strokeColor.rgb * in.strokeColor.a, in.strokeColor.a);
                out = (s * (1.0 - inner) + fill * inner) * outer;
            } else {
                out = fill * outer;
            }
            break;
        }
        }
        return out * clipAlpha;
    }
    """
}
