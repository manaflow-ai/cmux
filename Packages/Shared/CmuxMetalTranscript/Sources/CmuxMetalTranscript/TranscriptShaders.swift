/// The transcript's one pipeline: instanced quads of six kinds (coverage glyph, color glyph, rounded rect, image, icon and
/// shadow). Compiled from source at startup so the package needs no metallib build step on either platform.
enum TranscriptShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Instance {
        float2 origin;   // top-left, pixels, viewport space
        float2 size;     // pixels
        float4 uv;       // atlas pixels: x, y, width, height; of a rect: its lower left corner's own radius (0: none), then zeros
        float4 color;    // straight sRGB
        float radius;    // pixels
        uint corners;    // 1 TL, 2 TR, 4 BR, 8 BL
        uint kind;       // 0 coverage glyph, 1 color glyph, 2 rect, 3 image, 4 tinted mask (icons), 5 shadow; from bit 8 on: its Band
        float stroke;    // pixels: a border inside the rect's edge; of a shadow, how far it blurs (its sigma)
        float4 strokeColor;
        float4 clip;     // pixels: left and right edge of its sideways box, and each edge's fade (below 0: an even one); right 0: none
    };

    // The boxes a run scrolls in: each one's top and bottom edge, and each edge's fade, in pixels; and the card whose foot
    // one is: its left and right edge, the radius of its corners there (0: none) and its foot.
    struct Band {
        float4 inner;
        float4 outer;
        float4 card;
    };

    struct Uniforms {
        float2 viewport; // pixels
    };

    struct Fragment {
        float4 position [[position]];
        float2 local;    // pixels from the quad's top-left
        float2 uv;
        float uvSpan;    // the instance's uv width: an image with none shows its whole texture
        float4 color;
        float2 size;
        float radius;
        uint corners;
        uint kind;
        float stroke;
        float4 strokeColor;
        float4 clip [[flat]];
        float4 inner [[flat]];
        float4 outer [[flat]];
        float4 card [[flat]];
    };

    vertex Fragment transcript_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                      const device Instance *instances [[buffer(0)]],
                                      constant Uniforms &uniforms [[buffer(1)]],
                                      const device Band *bands [[buffer(2)]]) {
        Instance i = instances[iid];
        Band band = bands[i.kind >> 8];
        float2 corner = float2(float(vid & 1), float((vid >> 1) & 1));
        float2 pixel = i.origin + corner * i.size;
        // A rect that ends inside a pixel covers part of it, which is drawn only when its middle is in the quad: half a pixel more all
        // round. Of one on whole pixels that shows nothing.
        bool grows = (i.kind & 0xFF) == 2 && i.size.x > 0 && i.size.y > 0;
        if (grows) pixel += corner - 0.5;
        if (i.clip.y > 0) {
            pixel.x = clamp(pixel.x, i.clip.x, i.clip.y);
            corner.x = i.size.x > 0 ? (pixel.x - i.origin.x) / i.size.x : 0;
        }
        if (i.kind >> 8) {
            float top = max(band.inner.x, band.outer.x);
            pixel.y = clamp(pixel.y, top, max(top, min(band.inner.y, band.outer.y)));
            corner.y = i.size.y > 0 ? (pixel.y - i.origin.y) / i.size.y : 0;
        }
        Fragment out;
        out.position = float4(pixel.x / uniforms.viewport.x * 2.0 - 1.0, 1.0 - pixel.y / uniforms.viewport.y * 2.0, 0, 1);
        out.local = grows ? pixel - i.origin : corner * i.size;
        out.uv = i.uv.xy + corner * i.uv.zw;
        out.uvSpan = i.uv.z;
        out.color = i.color;
        out.size = i.size;
        out.radius = i.radius;
        out.corners = i.corners;
        out.kind = i.kind & 0xFF;
        out.stroke = i.stroke;
        out.strokeColor = i.strokeColor;
        out.clip = i.clip;
        out.inner = band.inner;
        out.outer = band.outer;
        out.card = band.card;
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

    float rounded_coverage(float2 local, float2 size, float radius, uint corners) {
        return clamp(0.5 - rounded_distance(local, size, radius, corners), 0.0, 1.0);
    }

    // How much shows `d` pixels in from an edge that fades over `fade` (conversation.css `--cv-table-mask`).
    float edge_ink(float d, float fade) {
        if (fade < 0) return clamp(d / -fade, 0.0, 1.0);
        float t = fade > 0 ? d / fade : 1.0;
        if (t >= 1.0) return 1.0;
        if (t >= 0.6) return mix(0.8, 1.0, (t - 0.6) / 0.4);
        if (t >= 0.3) return mix(0.45, 0.8, (t - 0.3) / 0.3);
        return mix(0.0, 0.45, max(t, 0.0) / 0.3);
    }

    // How much shows at `y` in a box whose edges fade evenly while more lies past them.
    float band_ink(float y, float4 band) {
        float top = band.z > 0 ? clamp((y - band.x) / band.z, 0.0, 1.0) : 1.0;
        float bottom = band.w > 0 ? clamp((band.y - y) / band.w, 0.0, 1.0) : 1.0;
        return top * bottom;
    }

    // How much shows at `p` in the round corners of a card's foot.
    float corner_ink(float2 p, float4 card) {
        float2 q = float2(max(card.x + card.z - p.x, p.x - (card.y - card.z)), p.y - (card.w - card.z));
        return card.z > 0 && q.x > 0 && q.y > 0 ? clamp(0.5 - (length(q) - card.z), 0.0, 1.0) : 1.0;
    }

    // The error function, to within 5e-4 (Abramowitz and Stegun 7.1.27).
    float2 erf2(float2 x) {
        float2 a = abs(x), d = 1.0 + (0.278393 + (0.230389 + (0.000972 + 0.078108 * a) * a) * a) * a;
        d *= d;
        return sign(x) * (1.0 - 1.0 / (d * d));
    }

    // How dark a rounded box's shadow is at `p` from its middle, `extent` being half its size: a Gaussian blur of the box, exact along
    // each row, the rows in reach added up.
    float shadow_ink(float2 p, float2 extent, float radius, float sigma) {
        float from = clamp(-3.0 * sigma, p.y - extent.y, p.y + extent.y), to = clamp(3.0 * sigma, p.y - extent.y, p.y + extent.y);
        const int rows = 8;
        float height = (to - from) / float(rows), sum = 0.0;
        for (int row = 0; row < rows; row++) {
            float y = from + (float(row) + 0.5) * height;
            float past = min(extent.y - radius - abs(p.y - y), 0.0);
            float reach = extent.x - radius + sqrt(max(0.0, radius * radius - past * past));
            float2 ends = 0.5 + 0.5 * erf2((p.x + float2(-reach, reach)) * (sqrt(0.5) / sigma));
            sum += (ends.y - ends.x) * exp(-y * y / (2.0 * sigma * sigma)) / (2.5066283 * sigma) * height;
        }
        return sum;
    }

    float4 quad_ink(Fragment in, texture2d<float> mono, texture2d<float> colorAtlas, texture2d<float> image) {
        constexpr sampler nearest(coord::pixel, filter::nearest);
        constexpr sampler linear(coord::normalized, filter::linear, mip_filter::nearest);
        float4 c = in.color;
        switch (in.kind) {
        case 0: {
            float coverage = mono.sample(nearest, in.uv).r;
            return float4(c.rgb * c.a * coverage, c.a * coverage);
        }
        case 1: {
            return colorAtlas.sample(nearest, in.uv) * c.a;
        }
        case 4: {
            float coverage = colorAtlas.sample(nearest, in.uv).a;
            return float4(c.rgb * c.a * coverage, c.a * coverage);
        }
        case 5: {
            // The quad runs three sigmas past the box on every side.
            float2 extent = in.size * 0.5 - 3.0 * in.stroke;
            float ink = c.a * shadow_ink(in.local - in.size * 0.5, extent, min(in.radius, min(extent.x, extent.y)), in.stroke);
            return float4(c.rgb * ink, ink);
        }
        case 2: {
            bool own = in.uv.x > 0 && in.local.x <= in.size.x * 0.5 && in.local.y > in.size.y * 0.5;
            float d = rounded_distance(in.local, in.size, own ? in.uv.x : in.radius, in.corners);
            float outer = clamp(0.5 - d, 0.0, 1.0);
            float4 fill = float4(c.rgb * c.a, c.a);
            if (in.stroke > 0) {
                float inner = clamp(0.5 - (d + in.stroke), 0.0, 1.0);
                float4 s = float4(in.strokeColor.rgb * in.strokeColor.a, in.strokeColor.a);
                // Fill inside the border, the border over it, all clipped to the outer edge.
                float4 inside = fill * inner;
                return (s * (1.0 - inner) + inside) * outer;
            }
            return fill * outer;
        }
        default: {
            float coverage = rounded_coverage(in.local, in.size, in.radius, in.corners);
            // An image's uv is the normalized part of the texture it shows (a crop that keeps its aspect); zero
            // means all of it.
            float2 st = in.size.x > 0 && in.size.y > 0 ? in.local / in.size : float2(0);
            float2 at = (in.uvSpan > 0) ? in.uv : st;
            // One shown smaller is drawn from the smallest of its copies that is not smaller than it shows, as a browser's is.
            float2 texels = at * float2(image.get_width(), image.get_height());
            float step = max(length(dfdx(texels)), length(dfdy(texels)));
            float4 texel = image.sample(linear, at, level(floor(log2(max(step, 1.0)) + 0.01)));
            return texel * coverage;
        }
        }
    }

    fragment float4 transcript_fragment(Fragment in [[stage_in]],
                                        texture2d<float> mono [[texture(0)]],
                                        texture2d<float> colorAtlas [[texture(1)]],
                                        texture2d<float> image [[texture(2)]]) {
        float4 ink = quad_ink(in, mono, colorAtlas, image);
        ink *= band_ink(in.position.y, in.inner) * band_ink(in.position.y, in.outer) * corner_ink(in.position.xy, in.card);
        if (in.clip.y <= 0) return ink;
        return ink * edge_ink(in.position.x - in.clip.x, in.clip.z) * edge_ink(in.clip.y - in.position.x, in.clip.w);
    }
    """
}
