/// The transcript's one pipeline: instanced quads of four kinds (coverage glyph, color glyph, rounded rect,
/// image). Compiled from source at startup so the package needs no metallib build step on either platform.
enum TranscriptShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Instance {
        float2 origin;   // top-left, pixels, viewport space
        float2 size;     // pixels
        float4 uv;       // atlas pixels: x, y, width, height
        float4 color;    // straight sRGB
        float radius;    // pixels
        uint corners;    // 1 TL, 2 TR, 4 BR, 8 BL
        uint kind;       // 0 coverage glyph, 1 color glyph, 2 rect, 3 image
        float pad;
    };

    struct Uniforms {
        float2 viewport; // pixels
    };

    struct Fragment {
        float4 position [[position]];
        float2 local;    // pixels from the quad's top-left
        float2 uv;
        float4 color;
        float2 size;
        float radius;
        uint corners;
        uint kind;
    };

    vertex Fragment transcript_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                      const device Instance *instances [[buffer(0)]],
                                      constant Uniforms &uniforms [[buffer(1)]]) {
        Instance i = instances[iid];
        float2 corner = float2(float(vid & 1), float((vid >> 1) & 1));
        float2 pixel = i.origin + corner * i.size;
        Fragment out;
        out.position = float4(pixel.x / uniforms.viewport.x * 2.0 - 1.0, 1.0 - pixel.y / uniforms.viewport.y * 2.0, 0, 1);
        out.local = corner * i.size;
        out.uv = i.uv.xy + corner * i.uv.zw;
        out.color = i.color;
        out.size = i.size;
        out.radius = i.radius;
        out.corners = i.corners;
        out.kind = i.kind;
        return out;
    }

    float rounded_coverage(float2 local, float2 size, float radius, uint corners) {
        float2 center = size * 0.5;
        float2 p = local - center;
        bool right = p.x > 0;
        bool bottom = p.y > 0;
        uint bit = bottom ? (right ? 4u : 8u) : (right ? 2u : 1u);
        float r = (corners & bit) != 0 ? min(radius, min(size.x, size.y) * 0.5) : 0.0;
        float2 q = abs(p) - (center - r);
        float distance = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
        return clamp(0.5 - distance, 0.0, 1.0);
    }

    fragment float4 transcript_fragment(Fragment in [[stage_in]],
                                        texture2d<float> mono [[texture(0)]],
                                        texture2d<float> colorAtlas [[texture(1)]],
                                        texture2d<float> image [[texture(2)]]) {
        constexpr sampler nearest(coord::pixel, filter::nearest);
        constexpr sampler linear(coord::normalized, filter::linear);
        float4 c = in.color;
        switch (in.kind) {
        case 0: {
            float coverage = mono.sample(nearest, in.uv).r;
            return float4(c.rgb * c.a * coverage, c.a * coverage);
        }
        case 1: {
            return colorAtlas.sample(nearest, in.uv) * c.a;
        }
        case 2: {
            float coverage = rounded_coverage(in.local, in.size, in.radius, in.corners);
            return float4(c.rgb * c.a * coverage, c.a * coverage);
        }
        default: {
            float coverage = rounded_coverage(in.local, in.size, in.radius, in.corners);
            float4 texel = image.sample(linear, in.local / in.size);
            return texel * coverage;
        }
        }
    }
    """
}
