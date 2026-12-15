use std::time::Instant;

use super::*;
use crate::desktop::Point;

fn solid_rgba(w: u32, h: u32, r: u8, g: u8, b: u8) -> Vec<u8> {
    let mut buf = vec![0_u8; (w * h * 4) as usize];
    for px in buf.chunks_exact_mut(4) {
        px[0] = r;
        px[1] = g;
        px[2] = b;
        px[3] = 255;
    }
    buf
}

fn paint_rect(rgba: &mut [u8], size: (u32, u32), rect: (u32, u32, u32, u32), rgb: [u8; 3]) {
    let (w, h) = size;
    let (x0, y0, rw, rh) = rect;
    let x1 = x0.saturating_add(rw).min(w);
    let y1 = y0.saturating_add(rh).min(h);
    for y in y0..y1 {
        let row = (y * w * 4) as usize;
        for x in x0..x1 {
            let off = row + (x * 4) as usize;
            rgba[off] = rgb[0];
            rgba[off + 1] = rgb[1];
            rgba[off + 2] = rgb[2];
            rgba[off + 3] = 255;
        }
    }
}

/// Deterministic rich UI frame: sidebar, top bar, content cards, and text-like stripes.
fn ui_frame(w: u32, h: u32) -> Vec<u8> {
    let mut buf = solid_rgba(w, h, 28, 30, 36);
    paint_rect(&mut buf, (w, h), (0, 0, w / 5, h), [20, 22, 27]);
    paint_rect(&mut buf, (w, h), (w / 5, 0, w - w / 5, h / 12), [42, 46, 56]);
    paint_rect(&mut buf, (w, h), (w / 4, h / 6, w / 2, h / 4), [225, 228, 235]);
    paint_rect(&mut buf, (w, h), (w / 4 + 12, h / 6 + 16, w / 3, 12), [32, 36, 44]);
    paint_rect(&mut buf, (w, h), (w / 4 + 12, h / 6 + 38, w / 4, 12), [60, 68, 82]);
    paint_rect(&mut buf, (w, h), (w / 4, h / 2, w / 2, h / 3), [240, 242, 246]);
    paint_rect(&mut buf, (w, h), (w / 4 + 16, h / 2 + 20, w / 3, 14), [25, 90, 210]);
    buf
}

fn add_codec_jitter(base: &[u8], seed: u32, amplitude: i16) -> Vec<u8> {
    let mut out = base.to_vec();
    let mut state = seed.wrapping_mul(1664525).wrapping_add(1013904223);
    for px in out.chunks_exact_mut(4) {
        state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        let delta = ((state >> 24) as i16 % (amplitude * 2 + 1)) - amplitude;
        for ch in px.iter_mut().take(3) {
            *ch = (i16::from(*ch) + delta).clamp(0, 255) as u8;
        }
    }
    out
}

#[test]
fn static_stream_with_codec_noise_and_caret_blink_skips_over_95_percent() {
    let mut gate = KeyframeGate::new(GateConfig::default());
    let base = ui_frame(640, 360);

    let first = gate.evaluate_rgba(&base, 640, 360, 0).unwrap();
    assert_eq!(first.action, GateAction::EmitKeyframe);
    assert_eq!(first.reason, "initial_frame");

    // 119 subsequent frames at ~120 Hz: small codec jitter + 1 blinking caret tile.
    for i in 1..120_u32 {
        let mut frame = add_codec_jitter(&base, i, 3);
        if i % 2 == 0 {
            paint_rect(&mut frame, (640, 360), (200, 100, 2, 14), [255, 255, 255]);
        }
        let outcome = gate.evaluate_rgba(&frame, 640, 360, u64::from(i) * 8).unwrap();
        assert_eq!(
            outcome.action,
            GateAction::SkipStatic,
            "frame {i} should skip static noise, got {:?} ({})",
            outcome.action,
            outcome.reason
        );
    }

    let stats = gate.stats();
    assert_eq!(stats.frames_evaluated, 120);
    assert_eq!(stats.keyframes_emitted, 1);
    assert_eq!(stats.frames_skipped, 119);
    assert!(stats.skip_ratio() > 0.99);
}

#[test]
fn real_ui_mutation_emits_keyframe_with_tight_changed_roi() {
    let mut gate = KeyframeGate::new(GateConfig::default());
    let base = ui_frame(640, 360);
    gate.evaluate_rgba(&base, 640, 360, 0).unwrap();

    // Paint a dialog modal in the bottom-right quadrant.
    let mut mutated = base.clone();
    paint_rect(&mut mutated, (640, 360), (400, 200, 200, 120), [250, 90, 60]);

    let outcome = gate.evaluate_rgba(&mutated, 640, 360, 16).unwrap();
    assert_eq!(outcome.action, GateAction::EmitKeyframe);

    let delta = outcome.delta.expect("delta present after initial frame");
    assert!(delta.changed_tiles >= 2);
    assert!(delta.mean_ssim < 0.99);

    let roi = delta.changed_roi.expect("changed ROI present");
    let px = roi.to_pixel_rect(640, 360);
    assert!(px.x <= 400.5 && px.x + px.width >= 599.5, "unexpected x span: {px:?}");
    assert!(px.y <= 200.5 && px.y + px.height >= 319.5, "unexpected y span: {px:?}");
    assert!(roi.width < 0.5 && roi.height < 0.5);
}

#[test]
fn detects_cached_view_disappearing_and_transient_blank_flash() {
    let mut gate = KeyframeGate::new(GateConfig::default());
    let content = ui_frame(640, 360);
    let blank = solid_rgba(640, 360, 4, 4, 6);

    let f0 = gate.evaluate_rgba(&content, 640, 360, 0).unwrap();
    assert_eq!(f0.action, GateAction::EmitKeyframe);
    assert!(f0.anomalies.is_empty());

    // 24 ms later: view suddenly flashes blank.
    let f1 = gate.evaluate_rgba(&blank, 640, 360, 24).unwrap();
    assert_eq!(f1.action, GateAction::EmitAnomaly);
    assert_eq!(f1.reason, "cached_view_disappeared");
    assert!(f1.anomalies.iter().any(|a| matches!(
        a,
        VisualAnomaly::CachedViewDisappeared { blank_kind: BlankKind::Dark, elapsed_ms: 24, .. }
    )));

    // 64 ms later: content returns identical to frame 0; transient flash is still caught.
    let f2 = gate.evaluate_rgba(&content, 640, 360, 64).unwrap();
    assert_eq!(f2.action, GateAction::EmitAnomaly);
    assert_eq!(f2.reason, "transient_blank_flash");
    assert!(f2.anomalies.iter().any(|a| matches!(
        a,
        VisualAnomaly::TransientBlankFlash { blank_duration_ms: 40, prior_dhash_distance: 0 }
    )));
    assert_eq!(gate.stats().anomalies_detected, 2);
}

#[test]
fn ignored_region_suppresses_clock_ticker_while_real_changes_still_trigger() {
    let config = GateConfig {
        ignore_regions: vec![NormalizedRect::clamped(0.80, 0.0, 0.20, 0.15)],
        ..GateConfig::default()
    };
    let mut gate = KeyframeGate::new(config);
    let base = ui_frame(640, 360);
    gate.evaluate_rgba(&base, 640, 360, 0).unwrap();

    // Mutate only inside the ignored top-right clock region.
    let mut clock_tick = base.clone();
    paint_rect(&mut clock_tick, (640, 360), (530, 4, 100, 36), [255, 255, 255]);
    let tick_out = gate.evaluate_rgba(&clock_tick, 640, 360, 1000).unwrap();
    assert_eq!(tick_out.action, GateAction::SkipStatic);

    // Mutate outside the ignored region (left sidebar).
    let mut sidebar_change = clock_tick;
    paint_rect(&mut sidebar_change, (640, 360), (10, 100, 100, 80), [230, 240, 255]);
    let sidebar_out = gate.evaluate_rgba(&sidebar_change, 640, 360, 1016).unwrap();
    assert_eq!(sidebar_out.action, GateAction::EmitKeyframe);
}

#[test]
fn detects_frame_interval_stall() {
    let config = GateConfig { max_frame_interval_ms: Some(33), ..GateConfig::default() };
    let mut gate = KeyframeGate::new(config);
    let base = ui_frame(320, 180);

    gate.evaluate_rgba(&base, 320, 180, 0).unwrap();
    let ok = gate.evaluate_rgba(&base, 320, 180, 16).unwrap();
    assert_eq!(ok.action, GateAction::SkipStatic);

    let stalled = gate.evaluate_rgba(&base, 320, 180, 156).unwrap();
    assert_eq!(stalled.action, GateAction::EmitAnomaly);
    assert_eq!(stalled.reason, "frame_stall");
    assert!(
        stalled.anomalies.iter().any(|a| matches!(
            a,
            VisualAnomaly::FrameStall { interval_ms: 140, max_interval_ms: 33 }
        ))
    );
}

#[test]
fn resize_and_raw_frame_entry_point_work_cleanly() {
    let mut gate = KeyframeGate::new(GateConfig::default());
    let f1 = RawFrame {
        width: 320,
        height: 180,
        rgba: ui_frame(320, 180),
        scale: 2.0,
        origin: Point { x: 0.0, y: 0.0 },
    };
    let f2 = RawFrame {
        width: 480,
        height: 270,
        rgba: ui_frame(480, 270),
        scale: 2.0,
        origin: Point { x: 0.0, y: 0.0 },
    };

    assert_eq!(gate.evaluate_frame(&f1, 0).unwrap().action, GateAction::EmitKeyframe);
    let resized = gate.evaluate_frame(&f2, 16).unwrap();
    assert_eq!(resized.action, GateAction::EmitKeyframe);
    assert_eq!(resized.reason, "dimensions_changed");
}

#[test]
fn rejects_empty_and_truncated_buffers() {
    let mut gate = KeyframeGate::new(GateConfig::default());
    assert!(gate.evaluate_rgba(&[], 0, 100, 0).is_err());
    assert!(gate.evaluate_rgba(&[0; 12], 4, 4, 0).is_err());
}

#[test]
fn heartbeat_interval_forces_periodic_keyframe_when_configured() {
    let config = GateConfig { max_skip_interval_ms: Some(1000), ..GateConfig::default() };
    let mut gate = KeyframeGate::new(config);
    let base = ui_frame(320, 180);

    gate.evaluate_rgba(&base, 320, 180, 0).unwrap();
    assert_eq!(gate.evaluate_rgba(&base, 320, 180, 500).unwrap().action, GateAction::SkipStatic);
    let hb = gate.evaluate_rgba(&base, 320, 180, 1000).unwrap();
    assert_eq!(hb.action, GateAction::EmitKeyframe);
    assert_eq!(hb.reason, "heartbeat_interval");
}

#[test]
fn processes_1080p_frames_well_under_realtime_budget() {
    let mut gate = KeyframeGate::new(GateConfig::default());
    let base = ui_frame(1920, 1080);

    let start = Instant::now();
    for i in 0..30_u64 {
        let out = gate.evaluate_rgba(&base, 1920, 1080, i * 8).unwrap();
        if i == 0 {
            assert_eq!(out.action, GateAction::EmitKeyframe);
        } else {
            assert_eq!(out.action, GateAction::SkipStatic);
        }
    }
    let elapsed_ms = start.elapsed().as_secs_f64() * 1000.0;
    let per_frame_ms = elapsed_ms / 30.0;
    eprintln!("keyframe_gate 1080p bench: {per_frame_ms:.3} ms/frame over 30 frames");
    assert!(
        per_frame_ms < 50.0,
        "1080p keyframe gate took {per_frame_ms:.2} ms/frame (budget <50 ms)"
    );
}
