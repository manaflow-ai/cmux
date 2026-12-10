// Scratch probe (not for commit): does ultra's spend ceiling engage at 1080p60, 150 Mbps?
#[cfg(target_os = "macos")]
#[test]
#[ignore]
fn spend_probe() {
    use cmux_encode::H264Encoder;
    use cmux_encode::I420;
    use cmux_encode::videotoolbox::VideoToolbox;
    use std::time::{Duration, Instant};
    const W: usize = 1920;
    const H: usize = 1080;
    const FPS: u32 = 60;
    let KBPS: u32 =
        std::env::var("PROBE_KBPS").ok().and_then(|v| v.parse().ok()).unwrap_or(150_000);
    const FRAMES: usize = 600;
    let hash = |a: usize, b: usize| -> u64 {
        let mut x = (a as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15)
            ^ (b as u64).wrapping_mul(0xc2b2_ae3d_27d4_eb4f);
        x ^= x >> 29;
        x.wrapping_mul(0xbf58_476d_1ce4_e5b9) >> 32
    };
    let text = |pic: &mut I420, scroll: usize| {
        for y in 0..H {
            let page_y = y + scroll;
            let (line, row) = (page_y / 24, page_y % 24);
            for x in 0..W {
                let (cell, col) = (x / 12, x % 12);
                let h = hash(line, cell);
                let stroke = (h >> (row % 16)) & 1 == 1 && (h >> (8 + col)) & 1 == 1;
                let ink = (4..20).contains(&row) && (2..10).contains(&col) && h % 5 != 0 && stroke;
                pic.y[y * W + x] = if ink { 30 } else { 230 };
            }
        }
        pic.u.fill(128);
        pic.v.fill(128);
    };
    let mix = |key: u64| -> u64 {
        let mut z = key.wrapping_add(0x9e37_79b9_7f4a_7c15);
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    };
    let tile: Vec<u8> = (0..1024 * H).map(|k| 16 + (mix(k as u64) % 220) as u8).collect();
    let tile_c: Vec<u8> =
        (0..512 * H / 2).map(|k| 64 + (mix(k as u64 ^ 0xabc) % 128) as u8).collect();
    let pace = std::env::var("PROBE_PACE").map(|v| v == "1").unwrap_or(true);
    let mode = std::env::var("PROBE_MODE").unwrap_or_default();
    for guard in [true] {
        let mut enc = VideoToolbox::new(W as u32, H as u32, FPS, KBPS, false).expect("hw");
        enc.set_ultra(true);
        enc.set_guard(guard);
        let mut pic = I420::new(W, H);
        let mut au = Vec::new();
        let start = Instant::now();
        let mut total = 0usize;
        let mut line = String::new();
        for i in 0..FRAMES {
            let _ = &text;
            let j = mix(i as u64 ^ 0x6368_7572_6e00);
            let (dx, dy) = ((j % 1024) as usize, ((j >> 32) as usize % H) & !1);
            for y in 0..H {
                let ty = (y + dy) % H;
                for x in 0..W {
                    pic.y[y * W + x] = tile[ty * 1024 + (x + dx) % 1024];
                }
            }
            for y in 0..H / 2 {
                let ty = ((y * 2 + dy) % H) / 2;
                for x in 0..W / 2 {
                    pic.u[y * (W / 2) + x] = tile_c[ty * 512 + ((x + dx / 2) % 512)];
                    pic.v[y * (W / 2) + x] = tile_c[ty * 512 + ((x + dx / 2 + 211) % 512)];
                }
            }
            if mode.starts_with("mid") && i == 30 {
                enc.set_max_qp(Some(20));
                if mode == "mid-prepare" {
                    enc.prepare().expect("prepare");
                }
                if mode == "mid-rate" {
                    enc.set_bitrate(KBPS - 1000);
                }
                if mode == "mid-rate2" {
                    enc.set_bitrate(KBPS * 2);
                }
                if mode == "mid-rate-half" {
                    enc.set_bitrate(KBPS / 2);
                }
            }
            enc.set_changed_pixels((W * H) as u64);
            let t = Instant::now();
            let pts = i as i64 * 1_000_000 / i64::from(FPS);
            enc.encode(&pic, i == 0 || (mode == "mid-idr" && i == 31), pts, &mut au)
                .expect("encode");
            let ms = t.elapsed().as_secs_f64() * 1e3;
            total += au.len();
            line += &format!(
                " {}k/{:.0}ms/c{:?}/f{:?}",
                au.len() / 1000,
                ms,
                enc.spend_ceiling(),
                enc.guard().floor()
            );
            if i % 8 == 7 {
                eprintln!("guard={guard} #{i}:{line}");
                line.clear();
            }
            if pace {
                let due = Duration::from_micros((i as u64 + 1) * 1_000_000 / u64::from(FPS));
                if let Some(wait) = due.checked_sub(start.elapsed()) {
                    std::thread::sleep(wait);
                }
            }
        }
        eprintln!(
            "guard={guard}: {:.1} Mbps at {FPS} fps; budget/frame {:?} B; refused {}",
            total as f64 * 8.0 * f64::from(FPS) / FRAMES as f64 / 1e6,
            enc.ultra_frame_bytes(),
            enc.max_qp_refused()
        );
    }
}
