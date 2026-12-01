use super::*;

/// A `w`x`h` RGB PNG: left half red, right half blue.
pub(crate) fn halves(w: u32, h: u32) -> Vec<u8> {
    let mut data = Vec::with_capacity((w * h * 3) as usize);
    for _ in 0..h {
        for x in 0..w {
            data.extend(if x < w / 2 { [255, 0, 0] } else { [0, 0, 255] });
        }
    }
    let mut out = Vec::new();
    let mut e = png::Encoder::new(&mut out, w, h);
    e.set_color(png::ColorType::Rgb);
    e.set_depth(png::BitDepth::Eight);
    e.write_header().unwrap().write_image_data(&data).unwrap();
    out
}

pub(crate) fn pixels(png_bytes: &[u8]) -> (u32, u32, Vec<u8>) {
    let mut reader = png::Decoder::new(std::io::Cursor::new(png_bytes)).read_info().unwrap();
    let mut buf = vec![0; reader.output_buffer_size()];
    let info = reader.next_frame(&mut buf).unwrap();
    buf.truncate(info.buffer_size());
    (info.width, info.height, buf)
}

#[test]
fn each_harness_gets_its_models_edge() {
    assert_eq!(limits(Some("claude")).max_edge, 1568);
    assert_eq!(limits(Some("codex")).max_edge, 2048);
    assert_eq!(limits(Some("opencode")), limits(Some("claude")));
    assert_eq!(limits(None).max_bytes, crate::prompt_uploads::INLINE_IMAGE_BYTES);
}

#[test]
fn a_large_png_is_scaled_to_the_edge_keeping_its_shape_and_colours() {
    let (bytes, w, h) = downscale(std::io::Cursor::new(halves(4000, 3000)), 1568).unwrap();
    assert_eq!((w, h), (1568, 1176));
    let (pw, ph, px) = pixels(&bytes);
    assert_eq!((pw, ph), (w, h));
    // The left edge is red and the right edge blue, as in the original.
    assert_eq!(&px[..3], &[255, 0, 0]);
    let last = px.len() - 3;
    assert_eq!(&px[last..], &[0, 0, 255]);
}

/// A `n`x`n` grey PNG of 1 px black and white: a checkerboard, or alternating rows.
fn black_and_white(n: u32, checker: bool) -> Vec<u8> {
    let data: Vec<u8> = (0..n * n)
        .map(|i| {
            let (x, y) = (i % n, i / n);
            let on = if checker { (x + y) % 2 == 0 } else { y % 2 == 0 };
            if on { 255 } else { 0 }
        })
        .collect();
    let mut out = Vec::new();
    let mut e = png::Encoder::new(&mut out, n, n);
    e.set_color(png::ColorType::Grayscale);
    e.set_depth(png::BitDepth::Eight);
    e.write_header().unwrap().write_image_data(&data).unwrap();
    out
}

/// Fine black and white detail (text, thin lines in a screenshot) keeps its light: half
/// black, half white is 188, not the 127 an average of sRGB codes gives
/// ("What every coder should know about gamma").
#[test]
fn a_model_copy_averages_light_not_srgb_codes() {
    for checker in [true, false] {
        for edge in [256, 128] {
            let (bytes, w, h) =
                downscale(std::io::Cursor::new(black_and_white(512, checker)), edge).unwrap();
            assert_eq!((w, h), (edge, edge));
            let px = pixels(&bytes).2;
            let off: Vec<u8> =
                px.iter().copied().filter(|v| !(187..=188).contains(v)).take(4).collect();
            assert!(off.is_empty(), "checker {checker} edge {edge}: {off:?}");
        }
    }
}

/// An `n`x`n` grey baseline JPEG of 8 px black and white squares, one per DCT block, so each
/// block is flat and is its DC term alone (quantizer 1, the standard DC table, AC all EOB).
/// No JPEG encoder is a dependency; this one writes only what the test needs.
pub(crate) fn checker_jpeg(n: u32) -> Vec<u8> {
    let mut out = vec![0xff, 0xd8];
    let segment = |out: &mut Vec<u8>, marker: u8, body: &[u8]| {
        out.extend([0xff, marker]);
        out.extend(u16::try_from(body.len() + 2).unwrap().to_be_bytes());
        out.extend(body);
    };
    let mut dqt = vec![0u8];
    dqt.extend([1u8; 64]);
    segment(&mut out, 0xdb, &dqt);
    let (h, w) =
        (u16::try_from(n).unwrap().to_be_bytes(), u16::try_from(n).unwrap().to_be_bytes());
    segment(&mut out, 0xc0, &[8, h[0], h[1], w[0], w[1], 1, 1, 0x11, 0]);
    let mut dht = vec![0x00, 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0];
    dht.extend(0..=11u8);
    segment(&mut out, 0xc4, &dht);
    segment(&mut out, 0xc4, &[0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00]);
    segment(&mut out, 0xda, &[1, 1, 0x00, 0, 63, 0]);
    // The standard luminance DC codes by size category: (code, length).
    const DC: [(u16, u8); 12] = [
        (0b00, 2),
        (0b010, 3),
        (0b011, 3),
        (0b100, 3),
        (0b101, 3),
        (0b110, 3),
        (0b1110, 4),
        (0b11110, 5),
        (0b111110, 6),
        (0b1111110, 7),
        (0b11111110, 8),
        (0b111111110, 9),
    ];
    let (mut acc, mut bits, mut data) = (0u32, 0u8, Vec::new());
    let mut put = |value: u32, len: u8, data: &mut Vec<u8>| {
        for i in (0..len).rev() {
            acc = (acc << 1) | ((value >> i) & 1);
            bits += 1;
            if bits == 8 {
                data.push(acc as u8);
                if acc as u8 == 0xff {
                    data.push(0);
                }
                (acc, bits) = (0, 0);
            }
        }
    };
    let mut previous = 0i32;
    for by in 0..n / 8 {
        for bx in 0..n / 8 {
            let dc = if (bx + by).is_multiple_of(2) { 8 * 127 } else { -8 * 128 };
            let diff = dc - previous;
            previous = dc;
            let size = (32 - diff.unsigned_abs().leading_zeros()) as u8;
            let (code, len) = DC[size as usize];
            put(u32::from(code), len, &mut data);
            let extra = if diff < 0 { (diff - 1) as u32 } else { diff as u32 };
            put(extra & ((1 << size) - 1), size, &mut data);
            // AC: end of block, the one code of length 1.
            put(0, 1, &mut data);
        }
    }
    put(0x7f, 7, &mut data);
    out.extend(data);
    out.extend([0xff, 0xd9]);
    out
}

fn inline_block(bytes: &[u8], mime: &str) -> Value {
    let data = base64::engine::general_purpose::STANDARD.encode(bytes);
    json!({"type": "image", "mimeType": mime, "data": data, "name": "Screenshot.png"})
}

fn block_pixels(block: &Value) -> (u32, u32, Vec<u8>) {
    let data = block["data"].as_str().unwrap();
    pixels(&base64::engine::general_purpose::STANDARD.decode(data).unwrap())
}

/// The composer sends a pasted picture at its full size (no canvas scaling in the page), and
/// the daemon fits it: a 1 px black and white checkerboard twice the model's edge arrives as
/// the 188 grey that is half its light, not the 127 an sRGB average (the page's canvas
/// `drawImage`) gave ("What every coder should know about gamma").
#[test]
fn a_pasted_checkerboard_arrives_at_the_agent_as_half_its_light() {
    let limits = limits(Some("claude"));
    let text = json!({"type": "text", "text": "look"});
    let image = inline_block(&black_and_white(3136, true), "image/png");
    let out = fit_inline_blocking(limits, vec![text.clone(), image]);
    assert_eq!(out[0], text);
    assert_eq!(out[1]["mimeType"], "image/png");
    assert_eq!(out[1]["name"], "Screenshot.png");
    let (w, h, px) = block_pixels(&out[1]);
    assert_eq!((w, h), (1568, 1568));
    let off: Vec<u8> =
        px.iter().copied().filter(|v| !(187..=188).contains(v)).take(4).collect();
    assert!(off.is_empty(), "not half the light: {off:?}");
}

/// An image within the model's edge and bytes goes as the composer sent it, byte for byte.
#[test]
fn an_inline_image_that_fits_is_left_as_sent() {
    let image = inline_block(&halves(800, 600), "image/png");
    let out = fit_inline_blocking(limits(None), vec![image.clone()]);
    assert_eq!(out, vec![image]);
    // Not an image it decodes: as sent too.
    let gif = json!({"type": "image", "mimeType": "image/gif", "data": "R0lGODlhAQABAAAAACw="});
    assert_eq!(fit_inline_blocking(limits(None), vec![gif.clone()]), vec![gif]);
}

/// A large JPEG (a photo) is fitted too, as a PNG within the model's bytes.
#[test]
fn a_large_inline_jpeg_is_fitted_in_linear_light() {
    let jpeg = checker_jpeg(2048);
    // The test's own encoder decodes to exact black and white.
    let (w, h) = jpeg_size(&jpeg).unwrap();
    assert_eq!((w, h), (2048, 2048));
    let out = fit_inline_blocking(limits(None), vec![inline_block(&jpeg, "image/jpeg")]);
    assert_eq!(out[0]["mimeType"], "image/png");
    let (w, h, px) = block_pixels(&out[0]);
    assert_eq!((w, h), (1568, 1568));
    // Half black, half white: half the light, measured as light.
    let light = px.iter().map(|v| f64::from(cmux_image_linear::to_linear(*v))).sum::<f64>()
        / px.len() as f64
        / f64::from(cmux_image_linear::to_linear(255));
    assert!((0.49..=0.51).contains(&light), "light {light}");
}

/// The after side of webviews/bench/composer-image-fit.bench.ts: what the agent gets from the
/// composer's full-size picture, written as PNGs (a 1 px checkerboard and
/// docs/assets/screenshot.png), and the daemon's fit of a 5K screenshot timed.
/// Run: `GAMMA_OUT=DIR cargo test --release -p acpmux --lib model_copies::tests::composer_fit_after -- --ignored --nocapture`.
#[test]
#[ignore = "writes after PNGs and timings; run by hand"]
fn composer_fit_after() {
    let out = PathBuf::from(std::env::var("GAMMA_OUT").unwrap_or_else(|_| "gamma-out".into()));
    std::fs::create_dir_all(&out).unwrap();
    let limits = limits(Some("claude"));
    let (board, _, _) = fitted(&black_and_white(3136, true), limits).unwrap();
    let (w, h, px) = pixels(&board);
    let mean = px.iter().map(|v| f64::from(*v)).sum::<f64>() / px.len() as f64;
    println!("checkerboard 3136 -> {w}x{h}: mean {mean:.1}");
    std::fs::write(out.join("checker-after-acpmux.png"), &board).unwrap();
    let shot =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../docs/assets/screenshot.png");
    match std::fs::read(&shot).ok().and_then(|bytes| fitted(&bytes, limits)) {
        Some((bytes, w, h)) => {
            println!("screenshot -> {w}x{h}");
            std::fs::write(out.join("screenshot-after-acpmux.png"), bytes).unwrap();
        }
        None => println!("no screenshot at {}", shot.display()),
    }
    // A 5K screenshot (5120x2880) as the bench makes it: a dark gradient, noise over a band.
    let (sw, sh) = (5120u32, 2880u32);
    let mut seed = 0x9e37_79b9_u32;
    let mut rgb = Vec::with_capacity((sw * sh * 3) as usize);
    for y in 0..sh {
        for x in 0..sw {
            if (600..1500).contains(&y) {
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                rgb.extend([seed as u8; 3]);
            } else {
                let t = (x + y) as f32 / (sw + sh) as f32;
                rgb.extend([
                    (27.0 + t * 30.0) as u8,
                    (29.0 + t * 70.0) as u8,
                    (36.0 + t * 110.0) as u8,
                ]);
            }
        }
    }
    let mut png_bytes = Vec::new();
    let mut e = png::Encoder::new(&mut png_bytes, sw, sh);
    e.set_color(png::ColorType::Rgb);
    e.set_depth(png::BitDepth::Eight);
    e.write_header().unwrap().write_image_data(&rgb).unwrap();
    let block = inline_block(&png_bytes, "image/png");
    let mut runs: Vec<f64> = (0..7)
        .map(|_| {
            let t = std::time::Instant::now();
            std::hint::black_box(fit_inline_blocking(limits, vec![block.clone()]));
            t.elapsed().as_secs_f64() * 1000.0
        })
        .collect();
    runs.sort_by(f64::total_cmp);
    let sent = fit_inline_blocking(limits, vec![block]);
    println!(
        "5K screenshot {:.2} MB PNG -> fit_inline (base64 decode, PNG decode, linear downscale, PNG encode, base64): median {:.0} ms, best {:.0} ms; agent gets {:.2} MB base64",
        png_bytes.len() as f64 / 1048576.0,
        runs[runs.len() / 2],
        runs[0],
        sent[0]["data"].as_str().unwrap().len() as f64 / 1048576.0
    );
    // What the daemon does first as it takes the prompt (`image_privacy::sanitize_prompt`):
    // the metadata out, lossless, no pixel decoded.
    let median = |mut runs: Vec<f64>| {
        runs.sort_by(f64::total_cmp);
        (runs[runs.len() / 2], runs[0])
    };
    let time = |f: &dyn Fn()| {
        median(
            (0..7)
                .map(|_| {
                    let t = std::time::Instant::now();
                    f();
                    t.elapsed().as_secs_f64() * 1000.0
                })
                .collect(),
        )
    };
    let shot_block = inline_block(&png_bytes, "image/png");
    let (m, b) = time(&|| {
        let mut blocks = vec![shot_block.clone()];
        crate::image_privacy::sanitize_blocks(&mut blocks);
        std::hint::black_box(blocks);
    });
    println!(
        "5K screenshot PNG -> sanitize (base64 decode, chunks, base64): median {m:.0} ms, best {b:.0} ms"
    );
    let photo = checker_jpeg(4096);
    let photo_block = inline_block(&photo, "image/jpeg");
    let (m, b) = time(&|| {
        let mut blocks = vec![photo_block.clone()];
        crate::image_privacy::sanitize_blocks(&mut blocks);
        std::hint::black_box(blocks);
    });
    println!(
        "4096 px JPEG {:.2} MB -> sanitize: median {m:.0} ms, best {b:.0} ms",
        photo.len() as f64 / 1048576.0
    );
    let (m, b) = time(&|| {
        std::hint::black_box(fit_inline_blocking(limits, vec![photo_block.clone()]));
    });
    println!(
        "4096 px JPEG -> fit_inline (JPEG decode, linear downscale, PNG encode): median {m:.0} ms, best {b:.0} ms"
    );
}

#[test]
fn a_file_uri_decodes_to_its_path() {
    assert_eq!(
        file_uri_path("file:///tmp/up%20loads/a%2Bb.png"),
        Some(PathBuf::from("/tmp/up loads/a+b.png"))
    );
    assert_eq!(file_uri_path("https://example.com/a.png"), None);
    assert_eq!(file_uri_path("file://host/a.png"), None);
    assert_eq!(file_uri_path("file:///bad%zz"), None);
}

#[test]
fn a_png_too_large_to_decode_quickly_gets_no_copy() {
    assert!(copyable(8000, 8000) && copyable(10_000, 10_000));
    assert!(!copyable(20_000, 10_000) && !copyable(100_000, 100_000));
    assert!(!copyable(0, 10) && !copyable(10, 0));
}

/// A 2x1 PNG of `color` from `data`, with `palette` and `trns` when given.
fn two_pixels(color: png::ColorType, data: &[u8], palette: Option<(&[u8], &[u8])>) -> Vec<u8> {
    let mut out = Vec::new();
    let mut e = png::Encoder::new(&mut out, 2, 1);
    e.set_color(color);
    e.set_depth(png::BitDepth::Eight);
    if let Some((plte, trns)) = palette {
        e.set_palette(plte.to_vec());
        e.set_trns(trns.to_vec());
    }
    e.write_header().unwrap().write_image_data(data).unwrap();
    out
}

#[test]
fn a_transparent_pixel_does_not_tint_the_opaque_one_it_is_averaged_with() {
    // Opaque red and fully transparent blue: red, half covered (not translucent purple).
    let rgba = two_pixels(png::ColorType::Rgba, &[255, 0, 0, 255, 0, 0, 255, 0], None);
    // White and transparent black, as grey with alpha.
    let grey = two_pixels(png::ColorType::GrayscaleAlpha, &[255, 255, 0, 0], None);
    // The same red and blue from a palette whose blue is transparent (tRNS).
    let plte: &[u8] = &[255, 0, 0, 0, 0, 255];
    let indexed = two_pixels(png::ColorType::Indexed, &[0, 1], Some((plte, &[255, 0])));
    for (png_bytes, want) in
        [(rgba, [255, 0, 0, 127]), (grey, [255, 255, 255, 127]), (indexed, [255, 0, 0, 127])]
    {
        let (bytes, w, h) = downscale(std::io::Cursor::new(png_bytes), 1).unwrap();
        assert_eq!((w, h), (1, 1));
        assert_eq!(pixels(&bytes).2, want);
    }
}

#[test]
fn a_copys_base64_is_left_out_of_the_log_in_any_shape() {
    let (bytes, _, _) = downscale(std::io::Cursor::new(halves(4000, 3000)), 1568).unwrap();
    let data = base64::engine::general_purpose::STANDARD.encode(&bytes);
    // Another PNG, a screenshot sent inline, is logged as it was.
    let other = base64::engine::general_purpose::STANDARD.encode(halves(64, 64));
    let mut acp = json!({"method": "session/prompt", "params": {"prompt": [
        {"type": "image", "mimeType": "image/png", "data": data},
        {"type": "image", "mimeType": "image/png", "data": other},
    ]}});
    let mut claude = json!({"type": "user", "message": {"content": [
        {"type": "image", "source": {"type": "base64", "data": data}},
    ]}});
    scrub_logged(&mut acp);
    scrub_logged(&mut claude);
    assert_eq!(acp["params"]["prompt"][0]["data"], OMITTED);
    assert_eq!(acp["params"]["prompt"][1]["data"], other);
    assert_eq!(claude["message"]["content"][0]["source"]["data"], OMITTED);
    assert!(!is_copy("iVBORw0KGgo") && !is_copy("not base64 at all, long enough to be read"));
}

#[test]
fn a_png_within_the_edge_is_never_scaled_up() {
    let (_, w, h) = downscale(std::io::Cursor::new(halves(640, 480)), 1568).unwrap();
    assert_eq!((w, h), (640, 480));
    assert!(downscale(std::io::Cursor::new(b"not a png".to_vec()), 1568).is_none());
}

/// A model-sized copy saved beside its upload (#41372 review F5): held past its home check
/// and the home replaced, the copy lands in the held home and the new one gets nothing.
#[cfg(unix)]
#[test]
fn a_model_copy_save_held_past_its_check() {
    use crate::lost_home_race_tests::{forced, isolated, nothing};
    isolated(
        module_path!(),
        "a_model_copy_save_held_past_its_check",
        |home| {
            let dir = home.join("uploads").join("chat-a").join(uuid::Uuid::now_v7().to_string());
            std::fs::create_dir_all(&dir).unwrap();
            let saved = dir.join(".model-1568.png");
            let kept = saved.strip_prefix(home).unwrap().to_string_lossy().into_owned();
            let target = saved.clone();
            forced(home, target, nothing, Some(&kept), move || save(&saved, b"png bytes"));
        },
        |_, _| {},
    );
}
