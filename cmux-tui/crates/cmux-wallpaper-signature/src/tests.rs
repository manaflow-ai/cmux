use super::*;
use std::collections::BTreeMap;

fn ids() -> impl Iterator<Item = String> {
    (0..5000).map(|i| format!("{i:08x}-session-{}", i * 7919))
}

#[test]
fn particles_manifest_is_read() {
    let s = Signer::particles();
    assert_ne!(s, Signer::fallback(), "the particles manifest did not parse");
    let names: Vec<&str> = s.looks.iter().map(|l| l.name.as_str()).collect();
    assert_eq!(names, ["Dust", "Star field", "Nebula"]);
}

#[test]
fn the_same_id_gives_the_same_glyph() {
    let s = Signer::particles();
    for id in ids().take(200) {
        assert_eq!(s.glyph(&id), s.glyph(&id));
        assert_eq!(s.glyph(&id), glyph(&id));
    }
    assert_ne!(s.glyph("a"), s.glyph("b"));
}

#[test]
fn every_glyph_has_5_to_9_dots_inside_the_circle_none_overlapping() {
    let s = Signer::particles();
    let mut counts = [0usize; MAX_DOTS + 1];
    for id in ids().chain(["".to_owned(), "a".to_owned()]) {
        let g = s.glyph(&id);
        let n = g.dots.len();
        assert!((MIN_DOTS..=MAX_DOTS).contains(&n), "{id}: {n} dots");
        counts[n] += 1;
        assert!((0.0..1.0).contains(&g.seed));
        for (i, a) in g.dots.iter().enumerate() {
            assert!(
                (f64::from(MIN_RADIUS)..=f64::from(MAX_RADIUS)).contains(&a.r),
                "{id}: r {}",
                a.r
            );
            assert!((0.0..=1.0).contains(&a.phase));
            let (cx, cy) = (a.x - 0.5, a.y - 0.5);
            assert!(
                (cx * cx + cy * cy).sqrt() + a.r <= f64::from(DISK_RADIUS) + 1e-3,
                "{id}: dot {i} leaves the circle"
            );
            for b in &g.dots[i + 1..] {
                let d = ((a.x - b.x).powi(2) + (a.y - b.y).powi(2)).sqrt();
                assert!(d >= a.r + b.r, "{id}: dots overlap ({d} < {} + {})", a.r, b.r);
            }
        }
    }
    // Every count is used.
    assert!(counts[MIN_DOTS..].iter().all(|&c| c > 0), "{counts:?}");
}

#[test]
fn every_variant_is_used_and_drift_is_its_speed() {
    let s = Signer::particles();
    let mut seen = BTreeMap::new();
    for id in ids().take(300) {
        let g = s.glyph(&id);
        seen.insert(g.variant.clone(), (g.accent.clone(), g.drift));
    }
    assert_eq!(seen.get("Dust"), Some(&("#3D7BFF".to_owned(), 1.0)));
    assert_eq!(seen.get("Star field"), Some(&("#E8A23A".to_owned(), 0.5)));
    assert_eq!(seen.get("Nebula"), Some(&("#D9576E".to_owned(), 0.6)));
}

#[test]
fn fnv1a64_matches_the_reference() {
    assert_eq!(fnv1a64(b""), 0xcbf2_9ce4_8422_2325);
    assert_eq!(fnv1a64(b"a"), 0xaf63_dc4c_8601_ec8c);
    assert_eq!(fnv1a64(b"foobar"), 0x8594_4171_f739_67e8);
}

#[test]
fn the_wire_shape_is_camel_case() {
    let v = serde_json::to_value(glyph("a")).unwrap_or_default();
    let keys: Vec<&str> =
        v.as_object().map(|o| o.keys().map(String::as_str).collect()).unwrap_or_default();
    assert_eq!(keys, ["accent", "dots", "drift", "seed", "variant"]);
    let dot = &v["dots"][0];
    assert!(dot["x"].is_number() && dot["y"].is_number());
    assert!(dot["r"].is_number() && dot["phase"].is_number());
}

/// Golden output: a change here changes every agent's glyph.
#[test]
fn golden_glyphs() {
    let json = |id: &str| serde_json::to_string(&glyph(id)).unwrap_or_default();
    assert_eq!(json("a"), GOLDEN_A);
    assert_eq!(json("01a1f1fd-638f-73f4-b295-534adfe6d7cc"), GOLDEN_UUID);
    assert_eq!(json(""), GOLDEN_EMPTY);
}

const GOLDEN_A: &str = r##"{"seed":0.6851174831390381,"variant":"Star field","accent":"#E8A23A","drift":0.5,"dots":[{"x":0.3511,"y":0.6258,"r":0.0769,"phase":0.528},{"x":0.7586,"y":0.2812,"r":0.0767,"phase":0.4514},{"x":0.3571,"y":0.2144,"r":0.0763,"phase":0.2944},{"x":0.6771,"y":0.6403,"r":0.066,"phase":0.5226},{"x":0.178,"y":0.3906,"r":0.0651,"phase":0.0509},{"x":0.5965,"y":0.4377,"r":0.0611,"phase":0.4506},{"x":0.5632,"y":0.8389,"r":0.06,"phase":0.7871},{"x":0.512,"y":0.3012,"r":0.06,"phase":0.7711}]}"##;
const GOLDEN_UUID: &str = r##"{"seed":0.7347151041030884,"variant":"Dust","accent":"#3D7BFF","drift":1.0,"dots":[{"x":0.4713,"y":0.2333,"r":0.0972,"phase":0.6566},{"x":0.5687,"y":0.8012,"r":0.0914,"phase":0.3661},{"x":0.8202,"y":0.4426,"r":0.0907,"phase":0.1697},{"x":0.2177,"y":0.5977,"r":0.073,"phase":0.4664},{"x":0.1861,"y":0.3676,"r":0.0718,"phase":0.5878}]}"##;
const GOLDEN_EMPTY: &str = r##"{"seed":0.79667067527771,"variant":"Nebula","accent":"#D9576E","drift":0.6,"dots":[{"x":0.382,"y":0.5823,"r":0.1117,"phase":0.7917},{"x":0.8013,"y":0.4328,"r":0.0847,"phase":0.1762},{"x":0.4354,"y":0.2316,"r":0.0823,"phase":0.3682},{"x":0.6471,"y":0.8003,"r":0.0822,"phase":0.9274},{"x":0.2317,"y":0.3317,"r":0.0789,"phase":0.3291},{"x":0.5946,"y":0.3516,"r":0.0708,"phase":0.9626},{"x":0.7733,"y":0.6576,"r":0.065,"phase":0.5856},{"x":0.5992,"y":0.5845,"r":0.06,"phase":0.6022}]}"##;

struct BaseRng(u64);
impl BaseRng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }
    fn unit(&mut self) -> f32 {
        (self.next() >> 40) as f32 / (1u32 << 24) as f32
    }
    fn in_disk(&mut self, reach: f32) -> (f32, f32) {
        let mut last = (0.0, 0.0);
        for _ in 0..4 {
            let p = ((self.unit() * 2.0 - 1.0) * reach, (self.unit() * 2.0 - 1.0) * reach);
            if p.0 * p.0 + p.1 * p.1 <= reach * reach {
                return p;
            }
            last = p;
        }
        let len = (last.0 * last.0 + last.1 * last.1).sqrt();
        if len > 0.0 { (last.0 * reach / len * 0.99, last.1 * reach / len * 0.99) } else { last }
    }
}

fn ref_dots(rng: &mut BaseRng, size: f32) -> Vec<Dot> {
    let count = MIN_DOTS + (rng.next() % (MAX_DOTS - MIN_DOTS + 1) as u64) as usize;
    let mut radii: Vec<f32> = (0..count)
        .map(|_| ((MIN_RADIUS + 0.05 * rng.unit()) * size).clamp(MIN_RADIUS, MAX_RADIUS))
        .collect();
    let area: f32 = radii.iter().map(|r| r * r).sum();
    let cap = AREA_SHARE * DISK_RADIUS * DISK_RADIUS;
    if area > cap {
        let k = (cap / area).sqrt();
        for r in &mut radii {
            *r = (*r * k).max(MIN_RADIUS);
        }
    }
    radii.sort_by(|a, b| b.total_cmp(a));
    let mut placed: Vec<Placed> = Vec::with_capacity(count);
    for r0 in radii {
        let phase = rng.unit();
        let mut r = r0;
        for _ in 0..SHRINKS {
            let reach = DISK_RADIUS - r;
            let mut best: Option<((f32, f32), f32)> = None;
            for _ in 0..CANDIDATES {
                let c = rng.in_disk(reach);
                let gap = placed
                    .iter()
                    .map(|d| {
                        let (dx, dy) = (c.0 - d.x, c.1 - d.y);
                        (dx * dx + dy * dy).sqrt() - r - d.r
                    })
                    .fold(f32::INFINITY, f32::min);
                if best.is_none_or(|(_, g)| gap > g) {
                    best = Some((c, gap));
                }
            }
            if let Some((x, y)) = best.filter(|(_, gap)| *gap >= MIN_GAP).map(|(c, _)| c) {
                placed.push(Placed { x, y, r, phase });
                break;
            }
            r = (r * 0.85).max(MIN_RADIUS);
        }
    }
    placed
        .into_iter()
        .map(|d| Dot {
            x: round4(0.5 + d.x),
            y: round4(0.5 + d.y),
            r: round4_down(d.r),
            phase: round4(d.phase),
        })
        .collect()
}

fn ref_glyph_from_signer(signer: &Signer, session_id: &str) -> Glyph {
    let seed64 = fnv1a64(session_id.as_bytes());
    let len = signer.looks.len().max(1) as u64;
    let fallback = Look {
        name: String::new(),
        accent: FALLBACK_ACCENT.to_owned(),
        size: 1.0,
        speed: 1.0,
        drift: 1.0,
    };
    let look = signer.looks.get((seed64 % len) as usize).unwrap_or(&fallback);
    let mut rng = BaseRng(seed64);
    Glyph {
        seed: (seed64 >> 40) as f64 / f64::from(1u32 << 24),
        variant: look.name.clone(),
        accent: look.accent.clone(),
        drift: round4(look.speed),
        dots: ref_dots(&mut rng, look.size),
    }
}

fn hash_glyph(h: &mut u64, g: &Glyph) {
    let mix = |h: &mut u64, bytes: &[u8]| {
        for &b in bytes {
            *h ^= u64::from(b);
            *h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
    };
    mix(h, &g.seed.to_bits().to_le_bytes());
    mix(h, g.variant.as_bytes());
    mix(h, g.accent.as_bytes());
    mix(h, &g.drift.to_bits().to_le_bytes());
    mix(h, &(g.dots.len() as u64).to_le_bytes());
    for d in &g.dots {
        mix(h, &d.x.to_bits().to_le_bytes());
        mix(h, &d.y.to_bits().to_le_bytes());
        mix(h, &d.r.to_bits().to_le_bytes());
        mix(h, &d.phase.to_bits().to_le_bytes());
    }
}

#[test]
fn differential_parity_over_5000_ids_and_custom_manifests() {
    let s = Signer::particles();
    let fresh = Signer::from_manifest_json(PARTICLES_MANIFEST_JSON.as_bytes()).unwrap();
    assert_eq!(s, fresh);

    let mut opt_hash = 0xcbf2_9ce4_8422_2325_u64;
    let mut ref_hash = 0xcbf2_9ce4_8422_2325_u64;
    for id in ids().chain([
        "".to_owned(),
        "a".to_owned(),
        "01a1f1fd-638f-73f4-b295-534adfe6d7cc".to_owned(),
    ]) {
        let got = s.glyph(&id);
        let expected = ref_glyph_from_signer(&s, &id);
        assert_eq!(got, expected, "mismatch for {id}");
        hash_glyph(&mut opt_hash, &got);
        hash_glyph(&mut ref_hash, &expected);
    }
    assert_eq!(opt_hash, ref_hash);

    // Custom manifests with extreme sizes, missing accent, missing params, and empty variants.
    let extreme = br##"{"params":[{"name":"size","default":2.5},{"name":"speed","default":0.25},{"name":"size","default":0.1}],"variants":[{"name":"Big","params":{}},{"name":"Tiny","accent":"#112233","params":{"size":0.3,"speed":2.0,"unused":99.0}}]}"##;
    let custom = Signer::from_manifest_json(extreme).unwrap();
    for id in ids().take(500) {
        assert_eq!(custom.glyph(&id), ref_glyph_from_signer(&custom, &id));
    }
    let empty_variants = Signer::from_manifest_json(br##"{"params":[],"variants":[]}"##).unwrap();
    assert_eq!(empty_variants, Signer::fallback());
    assert!(Signer::from_manifest_json(b"not json").is_none());
}

#[test]
fn utf8_and_empty_session_ids_match_reference_deterministically() {
    let s = Signer::particles();
    for id in ["", " ", "café-🚀", "日本語セッション", "a".repeat(512).as_str()] {
        let got = s.glyph(id);
        assert_eq!(got, ref_glyph_from_signer(&s, id), "mismatch for {id:?}");
        assert!((MIN_DOTS..=MAX_DOTS).contains(&got.dots.len()));
    }
}
