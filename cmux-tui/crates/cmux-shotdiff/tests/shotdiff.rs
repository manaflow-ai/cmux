use cmux_shotdiff::store::{Status, collect_pngs};
use cmux_shotdiff::{
    BatchOptions, Mask, Rect, Region, Rgba, Spec, Store, Verdict, batch, compare, decode_png,
    encode_png,
};
use std::path::PathBuf;

fn scratch(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("cmux-shotdiff-test-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// A UI-ish picture: a sidebar, a title bar, text-like stripes.
fn screen(w: u32, h: u32) -> Rgba {
    let mut img = Rgba::new(w, h, [246, 246, 248, 255]);
    for y in 0..h {
        for x in 0..w.min(60) {
            img.set(x, y, [228, 230, 236, 255]);
        }
    }
    for y in 0..20.min(h) {
        for x in 0..w {
            img.set(x, y, [210, 212, 220, 255]);
        }
    }
    for row in 0..((h.saturating_sub(30)) / 12) {
        let y0 = 30 + row * 12;
        for y in y0..(y0 + 6).min(h) {
            for x in 70..w.saturating_sub(10) {
                if (x / 3 + row) % 5 != 0 {
                    img.set(x, y, [40, 40, 48, 255]);
                }
            }
        }
    }
    img
}

fn paint(img: &mut Rgba, x0: u32, y0: u32, w: u32, h: u32, p: [u8; 4]) {
    for y in y0..y0 + h {
        for x in x0..x0 + w {
            img.set(x, y, p);
        }
    }
}

#[test]
fn identical_images_pass_with_ssim_one() {
    let a = screen(200, 150);
    let v = compare(&a, &a.clone(), &Spec::default()).verdict;
    assert!(v.pass && v.identical);
    assert_eq!(v.changed_pixels, 0);
    assert_eq!(v.ssim, 1.0);
    assert!(v.boxes.is_empty());
}

#[test]
fn small_channel_noise_under_tolerance_passes() {
    let a = screen(200, 150);
    let mut b = a.clone();
    for i in (0..b.data.len()).step_by(4) {
        b.data[i] = b.data[i].saturating_add(((i / 4) % 7) as u8);
    }
    let v = compare(&a, &b, &Spec::default()).verdict;
    assert!(!v.identical);
    assert_eq!(v.changed_pixels, 0);
    assert!(v.pass, "{:?}", v.reasons);
}

#[test]
fn moved_block_fails_and_is_boxed() {
    let a = screen(200, 150);
    let mut b = a.clone();
    paint(&mut b, 100, 60, 40, 30, [0, 120, 255, 255]);
    let v = compare(&a, &b, &Spec::default()).verdict;
    assert!(!v.pass);
    assert_eq!(v.changed_pixels, 1200);
    assert!(v.reasons.iter().any(|r| r.starts_with("changed_ratio")));
    assert_eq!(v.boxes.len(), 1);
    let bx = v.boxes[0];
    assert!(bx.x <= 100 && bx.y <= 60 && bx.x + bx.w >= 140 && bx.y + bx.h >= 90);
}

#[test]
fn ignore_mask_hides_the_clock() {
    let a = screen(200, 150);
    let mut b = a.clone();
    paint(&mut b, 150, 2, 40, 14, [0, 0, 0, 255]);
    let spec = Spec {
        ignore: vec![Mask { x: 148, y: 0, w: 52, h: 20, why: "clock".into() }],
        ..Spec::default()
    };
    let v = compare(&a, &b, &spec).verdict;
    assert!(v.pass, "{:?}", v.reasons);
    assert_eq!(v.changed_pixels, 0);
    assert_eq!(v.ignored_pixels, 52 * 20);
    assert!(!compare(&a, &b, &Spec { max_changed_ratio: 0.001, ..Spec::default() }).verdict.pass);
}

#[test]
fn scale_maps_points_to_pixels() {
    let a = screen(200, 150);
    let mut b = a.clone();
    paint(&mut b, 150, 2, 40, 14, [0, 0, 0, 255]);
    let spec = Spec {
        scale: 2,
        ignore: vec![Mask { x: 74, y: 0, w: 26, h: 10, why: "clock, in points".into() }],
        ..Spec::default()
    };
    assert!(compare(&a, &b, &spec).verdict.pass);
}

#[test]
fn strict_region_fails_where_global_passes() {
    let a = screen(400, 300);
    let mut b = a.clone();
    paint(&mut b, 10, 100, 12, 12, [255, 0, 0, 255]);
    let loose = Spec { max_changed_ratio: 0.05, min_ssim: 0.9, ..Spec::default() };
    assert!(compare(&a, &b, &loose).verdict.pass);
    let spec = Spec {
        regions: vec![Region {
            name: "sidebar".into(),
            x: 0,
            y: 0,
            w: 60,
            h: 300,
            channel_tolerance: None,
            max_changed_ratio: Some(0.0),
            min_ssim: Some(0.999),
        }],
        ..loose
    };
    let v = compare(&a, &b, &spec).verdict;
    assert!(!v.pass);
    assert_eq!(v.regions.len(), 1);
    assert!(!v.regions[0].pass);
    assert_eq!(v.regions[0].changed_pixels, 144);
    assert!(v.reasons.iter().all(|r| r.starts_with("region sidebar")));
}

#[test]
fn region_tolerance_overrides_global() {
    let a = screen(200, 150);
    let mut b = a.clone();
    for y in 30..150 {
        for x in 0..60 {
            let p = b.pixel(x, y);
            b.set(x, y, [p[0] - 24, p[1] - 24, p[2] - 24, 255]);
        }
    }
    let base = Spec { min_ssim: 0.0, max_changed_ratio: 0.0, ..Spec::default() };
    assert!(!compare(&a, &b, &base).verdict.pass);
    let spec = Spec {
        regions: vec![Region {
            name: "glass".into(),
            x: 0,
            y: 0,
            w: 60,
            h: 150,
            channel_tolerance: Some(32),
            max_changed_ratio: None,
            min_ssim: None,
        }],
        ..base
    };
    assert!(compare(&a, &b, &spec).verdict.pass);
}

#[test]
fn ssim_catches_structure_the_pixel_ratio_misses() {
    // Text shifted by one pixel: few pixels pass tolerance changes at a loose ratio, SSIM drops.
    let a = screen(300, 200);
    let mut b = Rgba::new(300, 200, [246, 246, 248, 255]);
    for y in 0..200 {
        for x in 0..300 {
            b.set(x, y, a.pixel(if x >= 70 { x - 1 } else { x }, y));
        }
    }
    let v = compare(&a, &b, &Spec { max_changed_ratio: 1.0, ..Spec::default() }).verdict;
    assert!(v.ssim < 0.98, "ssim {}", v.ssim);
    assert!(!v.pass);
}

#[test]
fn size_mismatch_fails_without_diff() {
    let c = compare(&screen(200, 150), &screen(200, 151), &Spec::default());
    assert!(!c.verdict.pass);
    assert!(c.verdict.reasons[0].starts_with("size:"));
    assert!(c.diff_image.is_none());
}

#[test]
fn deterministic_verdict_and_diff_bytes() {
    let a = screen(257, 129);
    let mut b = a.clone();
    paint(&mut b, 33, 40, 70, 9, [10, 200, 30, 255]);
    let one = compare(&a, &b, &Spec::default());
    let two = compare(&a, &b, &Spec::default());
    assert_eq!(
        serde_json::to_string(&one.verdict).unwrap(),
        serde_json::to_string(&two.verdict).unwrap()
    );
    let d1 = encode_png(one.diff_image.as_ref().unwrap()).unwrap();
    let d2 = encode_png(two.diff_image.as_ref().unwrap()).unwrap();
    assert_eq!(d1, d2);
    assert_eq!(decode_png(&d1).unwrap(), *one.diff_image.as_ref().unwrap());
}

#[test]
fn content_hash_ignores_encoding() {
    let a = screen(64, 48);
    let rgba_png = encode_png(&a).unwrap();
    let mut rgb = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut rgb, 64, 48);
        enc.set_color(png::ColorType::Rgb);
        enc.set_depth(png::BitDepth::Eight);
        enc.set_compression(png::Compression::Best);
        let mut w = enc.write_header().unwrap();
        let data: Vec<u8> = a.data.chunks_exact(4).flat_map(|p| [p[0], p[1], p[2]]).collect();
        w.write_image_data(&data).unwrap();
    }
    assert_ne!(rgba_png, rgb);
    assert_eq!(
        decode_png(&rgba_png).unwrap().content_hash(),
        decode_png(&rgb).unwrap().content_hash()
    );
    assert_eq!(a.content_hash().len(), 64);
}

#[test]
fn spec_json_round_trip_and_validation() {
    let spec: Spec = serde_json::from_str(
        r#"{"min_ssim":0.95,"ignore":[{"x":1,"y":2,"w":3,"h":4,"why":"caret"}],
            "regions":[{"name":"tabs","x":0,"y":0,"w":10,"h":10,"max_changed_ratio":0}]}"#,
    )
    .unwrap();
    assert_eq!(spec.channel_tolerance, 16);
    assert_eq!(spec.min_ssim, 0.95);
    assert!(spec.validate().is_ok());
    assert!(serde_json::from_str::<Spec>(r#"{"min_sim":0.9}"#).is_err(), "typos are refused");
    let no_why: Spec =
        serde_json::from_str(r#"{"ignore":[{"x":0,"y":0,"w":1,"h":1,"why":" "}]}"#).unwrap();
    assert!(no_why.validate().is_err());
}

#[test]
fn store_bless_check_and_batch() {
    let root = scratch("store");
    let st = Store::open(root.join("goldens"));
    let home = screen(120, 90);
    let mut sheet = screen(120, 90);
    paint(&mut sheet, 20, 20, 30, 30, [90, 90, 200, 255]);
    st.bless("ios/home/light", &home, None).unwrap();
    let g = st.bless("ios/sheet", &sheet, None).unwrap();
    st.bless("ios/gone", &home, None).unwrap();
    // Same pixels: one object.
    let objects = collect_pngs(&root.join("goldens/objects")).unwrap();
    assert_eq!(objects.len(), 2);
    assert_eq!(st.get(&g.hash).unwrap(), sheet);

    let heads = root.join("heads");
    std::fs::create_dir_all(heads.join("ios/home")).unwrap();
    std::fs::write(heads.join("ios/home/light.png"), encode_png(&home).unwrap()).unwrap();
    let mut changed = sheet.clone();
    paint(&mut changed, 60, 40, 40, 40, [255, 0, 0, 255]);
    std::fs::write(heads.join("ios/sheet.png"), encode_png(&changed).unwrap()).unwrap();
    std::fs::write(heads.join("ios/new.png"), encode_png(&home).unwrap()).unwrap();

    let out = root.join("out");
    let report = batch(&st, &heads, Some(&out), BatchOptions::default()).unwrap();
    let status: Vec<(&str, Status)> =
        report.entries.iter().map(|e| (e.name.as_str(), e.status)).collect();
    assert_eq!(
        status,
        vec![
            ("ios/gone", Status::Missing),
            ("ios/home/light", Status::Identical),
            ("ios/new", Status::New),
            ("ios/sheet", Status::Fail),
        ]
    );
    assert!(!report.pass);
    assert!(out.join("report.json").exists());
    assert!(out.join("diff/ios/sheet.png").exists());
    assert!(!out.join("diff/ios/home/light.png").exists());
    let md = cmux_shotdiff::store::markdown(&report, "t");
    assert!(md.contains("`ios/sheet` | fail"));

    // Re-bless the sheet; a per-golden spec survives a later bless without one.
    let loose = Spec { max_changed_ratio: 1.0, min_ssim: 0.0, ..Spec::default() };
    st.bless("ios/sheet", &sheet, Some(loose.clone())).unwrap();
    st.bless("ios/sheet", &sheet, None).unwrap();
    assert_eq!(st.manifest().unwrap().goldens["ios/sheet"].spec, Some(loose));
    let report =
        batch(&st, &heads, None, BatchOptions { allow_new: true, require_all: false }).unwrap();
    assert!(report.pass, "{:?}", report.counts);
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn bad_names_are_refused() {
    let root = scratch("names");
    let st = Store::open(&root);
    let img = screen(8, 8);
    for bad in ["", "../x", "a//b", "a/./b", "a b"] {
        assert!(st.bless(bad, &img, None).is_err(), "{bad:?}");
    }
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn worst_tile_ssim_catches_a_short_label_change_the_ratio_misses() {
    // 800x600; erase one 24x6 text run (a shortened label): 144 px, 0.03% of the picture.
    let a = screen(800, 600);
    let mut b = a.clone();
    paint(&mut b, 300, 102, 24, 6, [246, 246, 248, 255]);
    let v = compare(&a, &b, &Spec::default()).verdict;
    assert!(v.pass, "the 1% ratio and mean SSIM let it through: {:?}", v.reasons);
    let t = v.worst_tile.expect("a worst tile");
    assert!(t.x <= 300 && 300 < t.x + 32 + 8 && t.y <= 108 && 102 < t.y + 32 + 8, "{t:?}");
    assert!(t.ssim < 0.9, "{t:?}");
    let strict = Spec { min_tile_ssim: 0.9, ..Spec::default() };
    let v = compare(&a, &b, &strict).verdict;
    assert!(!v.pass && v.reasons.iter().any(|r| r.starts_with("tile ")), "{:?}", v.reasons);
    // The same spec passes an identical picture.
    assert!(compare(&a, &a.clone(), &strict).verdict.pass);
}

/// Real Chrome renders of `tests/fixtures/chrome/html/*.html` (390x844, from the Python checker's fixtures,
/// cmux#57480) against the committed store in `tests/fixtures/chrome/store`. An identical re-render and a
/// SwiftShader re-render pass; a clock change under its ignore mask passes; a 6 px button nudge and a
/// shortened label (0.31% and 0.53% of pixels, under the 1% ratio) fail on their worst tile.
#[test]
fn chrome_renders_against_the_committed_store() {
    let fixtures = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/chrome");
    let st = Store::open(fixtures.join("store"));
    let same = batch(&st, &fixtures.join("same"), None, BatchOptions::default()).unwrap();
    assert!(same.pass, "{:?}", same.counts);

    let out = scratch("chrome");
    let changed =
        batch(&st, &fixtures.join("changed"), Some(&out), BatchOptions::default()).unwrap();
    let status: Vec<(&str, Status)> =
        changed.entries.iter().map(|e| (e.name.as_str(), e.status)).collect();
    assert_eq!(
        status,
        vec![
            ("web/clock", Status::Pass),
            ("web/settings", Status::Fail),
            ("web/settings-swiftshader", Status::Fail),
        ]
    );
    assert!(!changed.pass);
    assert!(out.join("diff/web/settings.png").exists());
    let _ = std::fs::remove_dir_all(&out);
}

/// Scalar reference implementation mirroring the original per-pixel and full-luma-buffer SSIM algorithm,
/// used to assert byte-for-byte identical verdicts and diff images across every fast path.
fn reference_compare(base: &Rgba, head: &Rgba, spec: &Spec) -> (Verdict, Rgba) {
    let round6 = |v: f64| (v * 1e6).round() / 1e6;
    let clip = |r: (u32, u32, u32, u32), scale: u32, w: u32, h: u32| {
        (
            r.0.saturating_mul(scale).min(w),
            r.1.saturating_mul(scale).min(h),
            r.0.saturating_add(r.2).saturating_mul(scale).min(w),
            r.1.saturating_add(r.3).saturating_mul(scale).min(h),
        )
    };
    let luma =
        |p: [u8; 4]| ((299 * p[0] as u32 + 587 * p[1] as u32 + 114 * p[2] as u32) as f64) / 1000.0;
    let ssim_window = |a: &[f64], b: &[f64]| {
        const C1: f64 = (0.01 * 255.0) * (0.01 * 255.0);
        const C2: f64 = (0.03 * 255.0) * (0.03 * 255.0);
        let n = a.len() as f64;
        let (mut sa, mut sb) = (0.0, 0.0);
        for (&x, &y) in a.iter().zip(b) {
            sa += x;
            sb += y;
        }
        let (ma, mb) = (sa / n, sb / n);
        let (mut va, mut vb, mut cov) = (0.0, 0.0, 0.0);
        for (&x, &y) in a.iter().zip(b) {
            let (da, db) = (x - ma, y - mb);
            va += da * da;
            vb += db * db;
            cov += da * db;
        }
        let denom = if n > 1.0 { n - 1.0 } else { 1.0 };
        let (va, vb, cov) = (va / denom, vb / denom, cov / denom);
        ((2.0 * ma * mb + C1) * (2.0 * cov + C2)) / ((ma * ma + mb * mb + C1) * (va + vb + C2))
    };
    let origins = |len: u32, win: u32| -> Vec<u32> {
        if len <= win {
            return vec![0];
        }
        let mut v: Vec<u32> = (0..=len - win).step_by(4).collect();
        if *v.last().unwrap_or(&0) != len - win {
            v.push(len - win);
        }
        v
    };

    let (w, h) = (base.width, base.height);
    let n = w as usize * h as usize;
    let base_info = compare::ImageInfo { hash: base.content_hash(), width: w, height: h };
    let head_info = compare::ImageInfo { hash: head.content_hash(), width: w, height: h };
    let identical = base_info.hash == head_info.hash;

    let mut ignored = vec![false; n];
    for m in &spec.ignore {
        let (x0, y0, x1, y1) = clip((m.x, m.y, m.w, m.h), spec.scale, w, h);
        for y in y0..y1 {
            for x in x0..x1 {
                ignored[y as usize * w as usize + x as usize] = true;
            }
        }
    }
    let regions: Vec<(u32, u32, u32, u32)> =
        spec.regions.iter().map(|r| clip((r.x, r.y, r.w, r.h), spec.scale, w, h)).collect();
    let mut tolerance = vec![spec.channel_tolerance; n];
    for (r, &(x0, y0, x1, y1)) in spec.regions.iter().zip(&regions) {
        if let Some(t) = r.channel_tolerance {
            for y in y0..y1 {
                for x in x0..x1 {
                    tolerance[y as usize * w as usize + x as usize] = t;
                }
            }
        }
    }

    let (base_px, head_px) = (base.data.as_chunks::<4>().0, head.data.as_chunks::<4>().0);
    let mut changed = vec![false; n];
    let (mut changed_count, mut compared, mut ignored_count) = (0u64, 0u64, 0u64);
    let mut acc = vec![(0u64, 0u64, 0.0f64, 0u64); regions.len()];
    for i in 0..n {
        if ignored[i] {
            ignored_count += 1;
            continue;
        }
        compared += 1;
        let delta =
            base_px[i].iter().zip(&head_px[i]).map(|(p, q)| p.abs_diff(*q)).max().unwrap_or(0);
        let is_changed = delta > tolerance[i];
        if is_changed {
            changed[i] = true;
            changed_count += 1;
        }
        let (x, y) = ((i % w as usize) as u32, (i / w as usize) as u32);
        for (r, a) in regions.iter().zip(acc.iter_mut()) {
            if x >= r.0 && x < r.2 && y >= r.1 && y < r.3 {
                a.1 += 1;
                if is_changed {
                    a.0 += 1;
                }
            }
        }
    }

    let la: Vec<f64> = base_px.iter().map(|p| luma(*p)).collect();
    let lb: Vec<f64> = head_px.iter().map(|p| luma(*p)).collect();
    let (ww, wh) = (8u32.min(w), 8u32.min(h));
    let (mut ssim_sum, mut ssim_n) = (0.0f64, 0u64);
    let tiles_x = w.div_ceil(32) as usize;
    let mut tiles = vec![(0.0f64, 0u64); tiles_x * h.div_ceil(32) as usize];
    let xs = origins(w, ww);
    for oy in origins(h, wh) {
        'win: for &ox in &xs {
            let mut wa = Vec::with_capacity((ww * wh) as usize);
            let mut wb = Vec::with_capacity((ww * wh) as usize);
            for y in oy..oy + wh {
                let s = y as usize * w as usize + ox as usize;
                let e = s + ww as usize;
                if ignored[s..e].iter().any(|&b| b) {
                    continue 'win;
                }
                wa.extend_from_slice(&la[s..e]);
                wb.extend_from_slice(&lb[s..e]);
            }
            let s = ssim_window(&wa, &wb);
            ssim_sum += s;
            ssim_n += 1;
            let (cx, cy) = (ox + ww / 2, oy + wh / 2);
            let t = (cy / 32) as usize * tiles_x + (cx / 32) as usize;
            tiles[t].0 += s;
            tiles[t].1 += 1;
            for (r, a) in regions.iter().zip(acc.iter_mut()) {
                if cx >= r.0 && cx < r.2 && cy >= r.1 && cy < r.3 {
                    a.2 += s;
                    a.3 += 1;
                }
            }
        }
    }

    let mean = |sum: f64, k: u64| if k == 0 { 1.0 } else { sum / k as f64 };
    let ratio = |c: u64, t: u64| if t == 0 { 0.0 } else { c as f64 / t as f64 };
    let ssim = round6(mean(ssim_sum, ssim_n));
    let changed_ratio = round6(ratio(changed_count, compared));
    let mut worst_tile: Option<compare::Tile> = None;
    for (t, &(sum, k)) in tiles.iter().enumerate() {
        if k == 0 {
            continue;
        }
        let ts = round6(sum / k as f64);
        if worst_tile.as_ref().is_none_or(|b| ts < b.ssim) {
            let (x, y) = ((t % tiles_x) as u32 * 32, (t / tiles_x) as u32 * 32);
            worst_tile =
                Some(compare::Tile { x, y, w: 32u32.min(w - x), h: 32u32.min(h - y), ssim: ts });
        }
    }
    let mut reasons = Vec::new();
    if changed_ratio > spec.max_changed_ratio {
        reasons.push(format!("changed_ratio {changed_ratio} > {}", spec.max_changed_ratio));
    }
    if ssim < spec.min_ssim {
        reasons.push(format!("ssim {ssim} < {}", spec.min_ssim));
    }
    if let Some(t) = worst_tile.as_ref().filter(|t| t.ssim < spec.min_tile_ssim) {
        reasons.push(format!("tile {},{} ssim {} < {}", t.x, t.y, t.ssim, spec.min_tile_ssim));
    }
    let mut region_verdicts = Vec::new();
    for (r, a) in spec.regions.iter().zip(&acc) {
        let max_ratio = r.max_changed_ratio.unwrap_or(spec.max_changed_ratio);
        let min_ssim = r.min_ssim.unwrap_or(spec.min_ssim);
        let cr = round6(ratio(a.0, a.1));
        let rs = round6(mean(a.2, a.3));
        let mut rr = Vec::new();
        if cr > max_ratio {
            rr.push(format!("changed_ratio {cr} > {max_ratio}"));
        }
        if rs < min_ssim {
            rr.push(format!("ssim {rs} < {min_ssim}"));
        }
        for reason in &rr {
            reasons.push(format!("region {}: {reason}", r.name));
        }
        region_verdicts.push(compare::RegionVerdict {
            name: r.name.clone(),
            pass: rr.is_empty(),
            changed_pixels: a.0,
            compared_pixels: a.1,
            changed_ratio: cr,
            ssim: rs,
            reasons: rr,
        });
    }

    let (tw, th) = (w.div_ceil(16), h.div_ceil(16));
    let mut tgrid = vec![false; (tw * th) as usize];
    for y in 0..h {
        for x in 0..w {
            if changed[y as usize * w as usize + x as usize] {
                tgrid[((y / 16) * tw + x / 16) as usize] = true;
            }
        }
    }
    let mut seen: Vec<bool> = tgrid.iter().map(|t| !t).collect();
    let mut boxes = Vec::new();
    for start in 0..seen.len() {
        if seen[start] {
            continue;
        }
        seen[start] = true;
        let (mut x0, mut y0, mut x1, mut y1) = (u32::MAX, u32::MAX, 0u32, 0u32);
        let mut stack = vec![start];
        while let Some(t) = stack.pop() {
            let (tx, ty) = (t as u32 % tw, t as u32 / tw);
            x0 = x0.min(tx);
            y0 = y0.min(ty);
            x1 = x1.max(tx);
            y1 = y1.max(ty);
            for (nx, ny) in [
                (tx.checked_sub(1), Some(ty)),
                (if tx + 1 < tw { Some(tx + 1) } else { None }, Some(ty)),
                (Some(tx), ty.checked_sub(1)),
                (Some(tx), if ty + 1 < th { Some(ty + 1) } else { None }),
            ] {
                if let (Some(nx), Some(ny)) = (nx, ny) {
                    let j = (ny * tw + nx) as usize;
                    if !seen[j] {
                        seen[j] = true;
                        stack.push(j);
                    }
                }
            }
        }
        boxes.push(Rect {
            x: x0 * 16,
            y: y0 * 16,
            w: ((x1 + 1) * 16).min(w) - x0 * 16,
            h: ((y1 + 1) * 16).min(h) - y0 * 16,
        });
        if boxes.len() == 64 {
            break;
        }
    }

    let mut out = Rgba::new(w, h, [0, 0, 0, 255]);
    for i in 0..n {
        let p = head_px[i];
        let gray = (170 + luma(p) as u32 / 3) as u8;
        let px = if changed[i] {
            [255, 0, 64, 255]
        } else if ignored[i] {
            [gray / 2, gray / 2 + 40, 255, 255]
        } else {
            [gray, gray, gray, 255]
        };
        out.data[i * 4..i * 4 + 4].copy_from_slice(&px);
    }
    let outline = [255, 160, 0, 255];
    for b in &boxes {
        let (x1, y1) = (b.x + b.w - 1, b.y + b.h - 1);
        for x in b.x..=x1 {
            out.set(x, b.y, outline);
            out.set(x, y1, outline);
        }
        for y in b.y..=y1 {
            out.set(b.x, y, outline);
            out.set(x1, y, outline);
        }
    }

    let verdict = Verdict {
        schema: compare::VERDICT_SCHEMA.into(),
        pass: reasons.is_empty(),
        identical,
        reasons,
        base: base_info,
        head: head_info,
        changed_pixels: changed_count,
        compared_pixels: compared,
        ignored_pixels: ignored_count,
        changed_ratio,
        ssim,
        worst_tile,
        boxes,
        regions: region_verdicts,
        spec: spec.clone(),
    };
    (verdict, out)
}

#[test]
fn optimized_compare_is_bit_exact_against_scalar_reference() {
    for k in 0u32..=255_000 {
        let float_gray = (170 + ((k as f64) / 1000.0) as u32 / 3) as u8;
        let int_gray = (170 + k / 3000) as u8;
        assert_eq!(int_gray, float_gray, "gray mismatch at scaled luma {k}");
    }

    let dims = [(1, 1), (5, 7), (8, 8), (13, 17), (32, 32), (65, 51), (128, 96)];
    for &(w, h) in &dims {
        let base = screen(w, h);
        let mut sparse = base.clone();
        if w >= 4 && h >= 4 {
            paint(&mut sparse, w / 3, h / 3, (w / 5).max(2), (h / 5).max(2), [0, 120, 255, 255]);
        }
        let mut noisy = base.clone();
        for (idx, chunk) in noisy.data.chunks_exact_mut(4).enumerate() {
            let d = ((idx.wrapping_mul(2654435761) >> 24) & 31) as u8;
            chunk[0] = chunk[0].wrapping_add(d.max(1));
            chunk[1] = chunk[1].wrapping_sub((d >> 1).max(1));
        }
        let mut sub_tol = base.clone();
        for (idx, chunk) in sub_tol.data.chunks_exact_mut(4).enumerate() {
            chunk[2] = chunk[2].saturating_add((idx % 5) as u8);
        }
        let mut alpha_only = base.clone();
        for (idx, chunk) in alpha_only.data.chunks_exact_mut(4).enumerate() {
            if idx % 3 == 0 {
                chunk[3] = 200;
            }
        }

        let specs = [
            Spec::default(),
            Spec {
                scale: 1,
                min_tile_ssim: 0.95,
                ignore: vec![
                    Mask { x: 1, y: 1, w: (w / 4).max(1), h: (h / 4).max(1), why: "m1".into() },
                    Mask {
                        x: w.saturating_sub(7),
                        y: h.saturating_sub(5),
                        w: 6,
                        h: 4,
                        why: "m2".into(),
                    },
                ],
                regions: vec![
                    Region {
                        name: "left".into(),
                        x: 0,
                        y: 0,
                        w: (w / 2).max(1),
                        h,
                        channel_tolerance: Some(4),
                        max_changed_ratio: Some(0.02),
                        min_ssim: Some(0.95),
                    },
                    Region {
                        name: "right".into(),
                        x: w / 3,
                        y: h / 4,
                        w: w.saturating_sub(w / 3),
                        h: h.saturating_sub(h / 4),
                        channel_tolerance: Some(32),
                        max_changed_ratio: Some(0.1),
                        min_ssim: Some(0.9),
                    },
                ],
                ..Spec::default()
            },
        ];

        for (label, head) in [
            ("identical", &base),
            ("sparse", &sparse),
            ("noisy", &noisy),
            ("sub_tol", &sub_tol),
            ("alpha_only", &alpha_only),
        ] {
            for (si, spec) in specs.iter().enumerate() {
                let got = compare(&base, head, spec);
                let (exp_verdict, exp_diff) = reference_compare(&base, head, spec);
                assert_eq!(
                    serde_json::to_string(&got.verdict).unwrap(),
                    serde_json::to_string(&exp_verdict).unwrap(),
                    "verdict mismatch for {w}x{h} {label} spec#{si}"
                );
                assert_eq!(
                    got.diff_image.as_ref().unwrap().data,
                    exp_diff.data,
                    "diff_image mismatch for {w}x{h} {label} spec#{si}"
                );
            }
        }
    }
}
