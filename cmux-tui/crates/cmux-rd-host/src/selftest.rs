//! `cmux-rd encode-selftest`: encode synthetic 4:2:0 frames through the `H264Encoder` trait
//! with no capture and no network, and report the per-frame encode cost and size. The
//! `marker` workload changes a 640x32 corner per frame; `text` scrolls a full screen of
//! glyph-like blocks by 13 rows per frame (a terminal scroll); `type` draws one 8x12 glyph
//! per frame at a moving cursor (a person typing: a few dozen bytes of change). Each frame
//! also converts a BGRX rectangle of the damaged size to I420 (`convert_ms`), the step the
//! X11 capture runs before the encode. `--threads N` sets the encoder's threads and slices
//! and `--convert-threads N` the converter's (both default to the shipped choice for this
//! machine's cores); `--openh264-options` takes the bench's `key=value` list. The output is
//! checked for Annex-B structure: SPS and PPS before the first IDR, then non-IDR slices.
//! `--split 2` (a measurement probe, off by default) cuts each picture into top and bottom
//! halves and encodes them at once on two threads, each through its own encoder session at
//! half the rate; `encode_ms` is then the wall time of both (the later half), the per-frame
//! latency a split stream would add.
//! `--scale F` (a measurement probe, VideoToolbox on macOS only, off by default) encodes the
//! picture at F times its size, scaled on the GPU first as the resolution ladder scales a
//! captured surface; `encode_ms` then counts the scale and the encode, and `scale_ms` is the
//! scale alone. `CMUX_RD_VT_CODEC=hevc` (also a measurement) has VideoToolbox encode HEVC; the
//! structure check then reads HEVC's NAL types.
//! `--scale F --prescale 1` (also a measurement, off by default) stands in for the capture
//! delivering the smaller picture itself (ScreenCaptureKit's output size): the picture is
//! scaled on the CPU outside the timed region and encoded by a session of the smaller size, so
//! `encode_ms` is the encode alone and `scale_ms` the untimed scale.

use crate::args::Opts;
use crate::clock::{now_ns, Rng};
use crate::encoder::{self, EncCfg};
use crate::Res;
use cmux_encode::{bgrx_rect_to_i420, I420};
use serde_json::json;

fn draw_text(pic: &mut I420, offset: usize, seed: u64) {
    let w = pic.width;
    let h = pic.y.len() / w;
    for row in 0..h {
        let line = (row + offset) / 16;
        let in_glyph = (row + offset) % 16 < 12;
        let mut rng = Rng::new(seed ^ (line as u64).wrapping_mul(0x9e37_79b9));
        let base = row * w;
        let mut col = 0;
        while col < w {
            let glyph = in_glyph && rng.range(0, 10) < 7;
            let v = if glyph { 30 } else { 230 };
            let end = (col + 8).min(w);
            pic.y[base + col..base + end].fill(v);
            col = end;
        }
    }
    pic.u.fill(128);
    pic.v.fill(128);
}

fn draw_marker(pic: &mut I420, counter: u32) {
    let w = pic.width;
    for cell in 0..20usize {
        let bit = if cell < 16 { (counter >> cell) & 1 == 1 } else { cell % 2 == 0 };
        let v = if bit { 235 } else { 16 };
        for row in 0..32 {
            let start = row * w + cell * 32;
            pic.y[start..start + 32].fill(v);
        }
    }
}

/// One glyph at the `i`th cell of a text grid of 8x16 cells, its ink alternating each
/// pass over the screen so every frame changes. Returns the damaged rect (x, y, w, h).
fn draw_typed(pic: &mut I420, i: usize) -> (usize, usize, usize, usize) {
    let w = pic.width;
    let (cols, rows) = (w / 8, pic.y.len() / w / 16);
    let (x, y) = ((i % cols) * 8, ((i / cols) % rows) * 16);
    let v = if (i / (cols * rows)).is_multiple_of(2) { 30 } else { 230 };
    for row in y + 2..y + 14 {
        pic.y[row * w + x..row * w + x + 8].fill(v);
    }
    (x, y, 8, 16)
}

/// A `CMUX_RD_VT_CODEC=hevc` measurement: the stream is HEVC.
fn hevc_stream() -> bool {
    std::env::var("CMUX_RD_VT_CODEC").is_ok_and(|v| v.trim().eq_ignore_ascii_case("hevc"))
}

/// HEVC's NAL type as the H.264 type the structure check reads: SPS 7, PPS 8, IDR 5, other
/// slices 1; the VPS and the rest 0 (not checked).
fn hevc_as_h264(t: u8) -> u8 {
    match t {
        33 => 7,
        34 => 8,
        19 | 20 => 5,
        0..=9 | 21 => 1,
        _ => 0,
    }
}

/// NAL unit types in an Annex-B access unit (H.264's, HEVC's mapped by [`hevc_as_h264`]).
fn nal_types(au: &[u8]) -> Vec<u8> {
    let hevc = hevc_stream();
    let mut out = Vec::new();
    let mut i = 0;
    while i + 3 < au.len() {
        if au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1 {
            out.push(if hevc { hevc_as_h264((au[i + 3] >> 1) & 0x3f) } else { au[i + 3] & 0x1f });
            i += 3;
        } else {
            i += 1;
        }
    }
    out
}

fn pct(xs: &mut [f64]) -> serde_json::Value {
    if xs.is_empty() {
        return json!(null);
    }
    xs.sort_by(f64::total_cmp);
    let q = |p: f64| xs[((p / 100.0) * (xs.len() - 1) as f64).round() as usize];
    json!({"n": xs.len(), "p50": q(50.0), "p95": q(95.0), "p99": q(99.0), "max": xs[xs.len() - 1]})
}

pub fn run(opts: &Opts) -> Res<()> {
    let width: u32 = opts.num_or("width", 1920)?;
    let height: u32 = opts.num_or("height", 1080)?;
    let frames: usize = opts.num_or("frames", 300)?;
    let codec = opts.str_or("codec", "videotoolbox");
    let workload = opts.str_or("workload", "marker");
    let kbps: u32 = opts.num_or("kbps", 8000)?;
    let profile = opts.str_or("profile", "high");
    // A pause before each frame, as between key presses (the encoder idles in it); 0: back to back.
    let gap_ms: u64 = opts.num_or("gap-ms", 0)?;
    let threads: u16 = opts.num_or("threads", encoder::default_threads())?;
    let convert_threads: usize = opts.num_or("convert-threads", cmux_encode::convert_threads())?;
    if width < 640 || height < 64 || width % 2 == 1 || height % 2 == 1 {
        return Err("encode-selftest needs an even size of at least 640x64".into());
    }
    let scale: f64 = opts.num_or("scale", 1.0)?;
    if scale != 1.0 {
        return run_scaled(opts, scale, width, height, frames, &workload, kbps, &profile, gap_ms);
    }
    let split: usize = opts.num_or("split", 1)?;
    if split > 1 {
        return run_split(
            opts, split, width, height, frames, &codec, &workload, kbps, &profile, gap_ms, threads,
        );
    }
    let cfg = EncCfg {
        width,
        height,
        fps: 60,
        kbps,
        threads,
        codec: &codec,
        screen_content: true,
        preset: "ultrafast",
        profile: &profile,
        openh264_lib: opts.get("openh264-lib"),
        sharp_text: false,
    };
    let mut enc = encoder::open_with(&cfg, opts.get("openh264-options"))?;
    let (w, h) = (width as usize, height as usize);
    let mut pic = I420::new(w, h);
    draw_text(&mut pic, 0, 7);
    let mut au = Vec::new();
    // The capture's readback of the damaged rect, converted into a picture of its own.
    let bgrx: Vec<u8> = (0..w * h * 4).map(|i| (i * 37) as u8).collect();
    let mut converted = I420::new(w, h);
    let (mut encode_ms, mut convert_ms, mut sizes) = (Vec::new(), Vec::new(), Vec::new());
    let (mut idrs, mut empty) = (0usize, 0usize);
    let mut structure_ok = true;
    let rewarm_ms: Option<u64> = std::env::var("CMUX_RD_VT_REWARM_IDLE_MS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|ms| *ms > 0);
    let (mut scratch, mut rewarm_frames, mut rewarm_encode_ms) = (Vec::new(), 0usize, Vec::new());
    for i in 0..frames {
        let (dx, dy, dw, dh) = match workload.as_str() {
            "text" => {
                draw_text(&mut pic, i * 13, 7);
                (0, 0, w, h)
            }
            "type" => draw_typed(&mut pic, i),
            _ => {
                draw_marker(&mut pic, i as u32);
                (0, 0, 640, 32)
            }
        };
        if gap_ms > 0 {
            // With CMUX_RD_VT_REWARM_IDLE_MS, the gap is slept in slices of the threshold and the
            // encoder asked to re-warm after each, as a media loop would while the screen is
            // still; the repeats are timed apart from the presses.
            let gap = std::time::Duration::from_millis(gap_ms);
            let start = std::time::Instant::now();
            match rewarm_ms {
                Some(slice) if i > 0 => loop {
                    let left = gap.saturating_sub(start.elapsed());
                    if left.is_zero() {
                        break;
                    }
                    std::thread::sleep(left.min(std::time::Duration::from_millis(slice)));
                    if start.elapsed() >= gap {
                        break;
                    }
                    let t0 = now_ns();
                    if enc.rewarm_if_idle(&mut scratch)? {
                        rewarm_frames += 1;
                        rewarm_encode_ms.push((now_ns() - t0) as f64 / 1e6);
                    }
                },
                _ => std::thread::sleep(gap),
            }
        }
        let t0 = now_ns();
        bgrx_rect_to_i420(&bgrx[..dw * dh * 4], &mut converted, dx, dy, dw, dh, convert_threads);
        convert_ms.push((now_ns() - t0) as f64 / 1e6);
        let t0 = now_ns();
        // Capture time in microseconds at 60 fps.
        let idr = enc.encode(&pic, i == 0, i as i64 * 16_667, &mut au)?;
        encode_ms.push((now_ns() - t0) as f64 / 1e6);
        if au.is_empty() {
            empty += 1;
            continue;
        }
        sizes.push(au.len() as f64);
        let types = nal_types(&au);
        if idr {
            idrs += 1;
            structure_ok &= types.contains(&7) && types.contains(&8) && types.contains(&5);
        } else {
            structure_ok &= types.contains(&1) || types.contains(&5);
        }
        if i == 0 {
            structure_ok &= idr;
        }
    }
    let total_bytes: f64 = sizes.iter().sum();
    println!(
        "{}",
        json!({
            "encoder": enc.name(),
            "workload": workload,
            "size": format!("{width}x{height}"),
            "frames": frames,
            "gap_ms": gap_ms,
            "power_efficient": std::env::var("CMUX_RD_VT_POWER_EFFICIENT").ok(),
            "keepwarm": std::env::var("CMUX_RD_VT_KEEPWARM").ok(),
            "codec": std::env::var("CMUX_RD_VT_CODEC").ok(),
            "rewarm_idle_ms": std::env::var("CMUX_RD_VT_REWARM_IDLE_MS").ok(),
            "rewarm_frames": rewarm_frames,
            "rewarm_encode_ms": pct(&mut rewarm_encode_ms),
            "cores": std::thread::available_parallelism().map_or(1, |n| n.get()),
            "threads": threads,
            "convert_threads": convert_threads,
            "convert_ms": pct(&mut convert_ms),
            "encode_ms": pct(&mut encode_ms),
            "bytes_per_frame": pct(&mut sizes),
            "kbit_per_s_at_60": total_bytes * 8.0 / 1000.0 / (frames as f64 / 60.0),
            "idr_frames": idrs,
            "empty_frames": empty,
            "annexb_structure_ok": structure_ok,
        })
    );
    if !structure_ok {
        return Err("encoder output failed the Annex-B structure check".into());
    }
    Ok(())
}

/// Rows `[top, top + rows)` of `pic` as a picture of their own (`top` and `rows` even).
/// Nearest-sample scale of `pic` (`h` rows) into `out` (`oh` rows), for `--prescale`.
#[cfg(target_os = "macos")]
fn downscale(pic: &I420, h: usize, out: &mut I420, oh: usize) {
    fn plane(src: &[u8], sw: usize, sh: usize, dst: &mut [u8], dw: usize, dh: usize) {
        for r in 0..dh {
            let sr = r * sh / dh;
            for c in 0..dw {
                dst[r * dw + c] = src[sr * sw + c * sw / dw];
            }
        }
    }
    let (w, ow) = (pic.width, out.width);
    plane(&pic.y, w, h, &mut out.y, ow, oh);
    plane(&pic.u, w / 2, h / 2, &mut out.u, ow / 2, oh / 2);
    plane(&pic.v, w / 2, h / 2, &mut out.v, ow / 2, oh / 2);
}

fn copy_band(pic: &I420, top: usize, rows: usize, out: &mut I420) {
    let w = pic.width;
    out.y.copy_from_slice(&pic.y[top * w..(top + rows) * w]);
    let (cw, ct, cr) = (w / 2, top / 2, rows / 2);
    out.u.copy_from_slice(&pic.u[ct * cw..(ct + cr) * cw]);
    out.v.copy_from_slice(&pic.v[ct * cw..(ct + cr) * cw]);
}

/// `--split N`: N horizontal bands, N encoder sessions, encoded concurrently (one thread
/// each); a measurement of whether splitting the picture cuts the per-frame encode latency.
#[allow(clippy::too_many_arguments)]
fn run_split(
    opts: &Opts,
    split: usize,
    width: u32,
    height: u32,
    frames: usize,
    codec: &str,
    workload: &str,
    kbps: u32,
    profile: &str,
    gap_ms: u64,
    threads: u16,
) -> Res<()> {
    let band = (height as usize / split) & !1;
    if split > 8 || band < 64 || band * split != height as usize {
        return Err(
            "encode-selftest --split needs 2-8 even bands of at least 64 rows that tile the height"
                .into(),
        );
    }
    let cfg = EncCfg {
        width,
        height: band as u32,
        fps: 60,
        kbps: (kbps / split as u32).max(1),
        threads,
        codec,
        screen_content: true,
        preset: "ultrafast",
        profile,
        openh264_lib: opts.get("openh264-lib"),
        sharp_text: false,
    };
    let mut encs = (0..split)
        .map(|_| encoder::open_with(&cfg, opts.get("openh264-options")))
        .collect::<Res<Vec<_>>>()?;
    let (w, h) = (width as usize, height as usize);
    let mut pic = I420::new(w, h);
    draw_text(&mut pic, 0, 7);
    let mut parts: Vec<I420> = (0..split).map(|_| I420::new(w, band)).collect();
    let mut aus: Vec<Vec<u8>> = vec![Vec::new(); split];
    let (mut encode_ms, mut slowest_band_ms, mut copy_ms, mut sizes) =
        (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    let mut structure_ok = true;
    for i in 0..frames {
        match workload {
            "text" => draw_text(&mut pic, i * 13, 7),
            "type" => {
                draw_typed(&mut pic, i);
            }
            _ => {
                draw_marker(&mut pic, i as u32);
            }
        }
        if gap_ms > 0 {
            std::thread::sleep(std::time::Duration::from_millis(gap_ms));
        }
        let t0 = now_ns();
        for (k, part) in parts.iter_mut().enumerate() {
            copy_band(&pic, k * band, band, part);
        }
        copy_ms.push((now_ns() - t0) as f64 / 1e6);
        let t0 = now_ns();
        let results: Vec<Res<(bool, f64)>> = std::thread::scope(|s| {
            let handles: Vec<_> = encs
                .iter_mut()
                .zip(parts.iter())
                .zip(aus.iter_mut())
                .map(|((enc, part), au)| {
                    s.spawn(move || {
                        let t = now_ns();
                        let idr = enc.encode(part, i == 0, i as i64 * 16_667, au)?;
                        Ok((idr, (now_ns() - t) as f64 / 1e6))
                    })
                })
                .collect();
            handles
                .into_iter()
                .map(|h| h.join().unwrap_or_else(|_| Err("split encode thread panicked".into())))
                .collect()
        });
        encode_ms.push((now_ns() - t0) as f64 / 1e6);
        let mut slowest = 0f64;
        let mut bytes = 0usize;
        for (r, au) in results.into_iter().zip(aus.iter()) {
            let (idr, ms) = r?;
            slowest = slowest.max(ms);
            bytes += au.len();
            if !au.is_empty() {
                let types = nal_types(au);
                structure_ok &= if idr {
                    types.contains(&7) && types.contains(&8) && types.contains(&5)
                } else {
                    types.contains(&1) || types.contains(&5)
                };
                if i == 0 {
                    structure_ok &= idr;
                }
            }
        }
        slowest_band_ms.push(slowest);
        sizes.push(bytes as f64);
    }
    println!(
        "{}",
        json!({
            "encoder": encs[0].name(),
            "workload": workload,
            "size": format!("{width}x{height}"),
            "frames": frames,
            "gap_ms": gap_ms,
            "split": split,
            "power_efficient": std::env::var("CMUX_RD_VT_POWER_EFFICIENT").ok(),
            "keepwarm": std::env::var("CMUX_RD_VT_KEEPWARM").ok(),
            "rewarm_idle_ms": null,
            "rewarm_frames": 0,
            "cores": std::thread::available_parallelism().map_or(1, |n| n.get()),
            "threads": threads,
            "split_copy_ms": pct(&mut copy_ms),
            "slowest_band_ms": pct(&mut slowest_band_ms),
            "encode_ms": pct(&mut encode_ms),
            "bytes_per_frame": pct(&mut sizes),
            "annexb_structure_ok": structure_ok,
        })
    );
    if !structure_ok {
        return Err("split encoder output failed the Annex-B structure check".into());
    }
    Ok(())
}

/// `--scale F` on a non-Mac: VideoToolbox's GPU scaler is the probe's subject.
#[cfg(not(target_os = "macos"))]
#[allow(clippy::too_many_arguments)]
fn run_scaled(
    _opts: &Opts,
    _scale: f64,
    _width: u32,
    _height: u32,
    _frames: usize,
    _workload: &str,
    _kbps: u32,
    _profile: &str,
    _gap_ms: u64,
) -> Res<()> {
    Err("encode-selftest --scale needs macOS (VideoToolbox)".into())
}

/// `--scale F`: one VideoToolbox session at F times the size, fed the full-size picture scaled
/// on the GPU each frame (the resolution ladder's path for a captured surface); a measurement
/// of what fewer pixels save per frame, the scale included. With `CMUX_RD_VT_KEEPWARM`, the
/// warm-up frames go through the same scaled path first.
#[cfg(target_os = "macos")]
#[allow(clippy::too_many_arguments)]
fn run_scaled(
    _opts: &Opts,
    scale: f64,
    width: u32,
    height: u32,
    frames: usize,
    workload: &str,
    kbps: u32,
    profile: &str,
    gap_ms: u64,
) -> Res<()> {
    if !(0.1..1.0).contains(&scale) {
        return Err("encode-selftest --scale needs a factor from 0.1 to under 1".into());
    }
    let even = |v: u32| ((f64::from(v) * scale).round() as u32) & !1;
    let (sw, sh) = (even(width), even(height));
    let prescale = _opts.flag("prescale");
    // With --prescale the session is the smaller size; otherwise full size, scaled on the GPU.
    let (vw, vh) = if prescale { (sw, sh) } else { (width, height) };
    let mut vt =
        cmux_encode::videotoolbox::VideoToolbox::new(vw, vh, 60, kbps, profile == "baseline")?;
    if !prescale {
        vt.set_picture_size(Some((sw, sh)));
    }
    let (w, h) = (width as usize, height as usize);
    let mut pic = I420::new(w, h);
    draw_text(&mut pic, 0, 7);
    let mut small = I420::new(sw as usize, sh as usize);
    let mut au = Vec::new();
    let step = |vt: &mut cmux_encode::videotoolbox::VideoToolbox,
                pic: &I420,
                small: &mut I420,
                idr: bool,
                pts: i64,
                au: &mut Vec<u8>|
     -> Res<(bool, f64, f64)> {
        if prescale {
            let t = now_ns();
            downscale(pic, h, small, sh as usize);
            let sms = (now_ns() - t) as f64 / 1e6;
            let t0 = now_ns();
            let idr = cmux_encode::H264Encoder::encode(vt, small, idr, pts, au)?;
            Ok((idr, sms, (now_ns() - t0) as f64 / 1e6))
        } else {
            let t0 = now_ns();
            let (idr, sms) = vt.encode_i420_scaled(pic, idr, pts, au)?;
            Ok((idr, sms, (now_ns() - t0) as f64 / 1e6))
        }
    };
    let warm: usize = match std::env::var("CMUX_RD_VT_KEEPWARM").ok().as_deref().map(str::trim) {
        Some("1") => 12,
        Some(n) => n.parse::<usize>().map_or(0, |n| n.min(60)),
        None => 0,
    };
    for i in 0..warm {
        step(&mut vt, &pic, &mut small, i == 0, i as i64 * 16_667, &mut au)?;
    }
    let base_pts = warm as i64 * 16_667;
    let (mut encode_ms, mut scale_ms, mut sizes) = (Vec::new(), Vec::new(), Vec::new());
    let mut structure_ok = true;
    for i in 0..frames {
        match workload {
            "text" => draw_text(&mut pic, i * 13, 7),
            "type" => {
                draw_typed(&mut pic, i);
            }
            _ => {
                draw_marker(&mut pic, i as u32);
            }
        }
        if gap_ms > 0 {
            std::thread::sleep(std::time::Duration::from_millis(gap_ms));
        }
        let (idr, sms, ems) =
            step(&mut vt, &pic, &mut small, i == 0, base_pts + i as i64 * 16_667, &mut au)?;
        encode_ms.push(ems);
        scale_ms.push(sms);
        if au.is_empty() {
            continue;
        }
        sizes.push(au.len() as f64);
        let types = nal_types(&au);
        structure_ok &= if idr {
            types.contains(&7) && types.contains(&8) && types.contains(&5)
        } else {
            types.contains(&1) || types.contains(&5)
        };
        if i == 0 {
            structure_ok &= idr;
        }
    }
    println!(
        "{}",
        json!({
            "encoder": cmux_encode::H264Encoder::name(&vt),
            "workload": workload,
            "size": format!("{width}x{height}"),
            "encoded_size": format!("{sw}x{sh}"),
            "scale": scale,
            "prescale": prescale,
            "frames": frames,
            "gap_ms": gap_ms,
            "power_efficient": std::env::var("CMUX_RD_VT_POWER_EFFICIENT").ok(),
            "keepwarm": std::env::var("CMUX_RD_VT_KEEPWARM").ok(),
            "codec": std::env::var("CMUX_RD_VT_CODEC").ok(),
            "rewarm_idle_ms": null,
            "rewarm_frames": 0,
            "scale_ms": pct(&mut scale_ms),
            "encode_ms": pct(&mut encode_ms),
            "bytes_per_frame": pct(&mut sizes),
            "annexb_structure_ok": structure_ok,
        })
    );
    if !structure_ok {
        return Err("scaled encoder output failed the Annex-B structure check".into());
    }
    Ok(())
}
