//! Perceptual keyframe-delta and visual-anomaly gate for continuous-video GUI
//! streams.
//!
//! Exact byte digests ([`crate::frame::process`]) catch bit-identical frames,
//! but live 60-120 Hz video streams carry codec quantization noise, subpixel
//! antialiasing jitter, and single-tile animations (blinking carets, status
//! clocks). Sending every non-identical frame to a vision model wastes tokens
//! on static screens while still missing sub-second regressions such as a
//! cached view flashing blank before settling.
//!
//! [`KeyframeGate`] operates purely on integer/floating-point pixel math in
//! microseconds per frame with zero external dependencies:
//!
//! 1. Downsamples RGBA8 frames into a compact luma tile grid (`cols x rows`)
//!    with per-tile mean, per-tile variance, global luma statistics, and a
//!    64-bit horizontal-gradient dHash.
//! 2. Compares each incoming frame against the last emitted keyframe using
//!    block-wise SAD, block-wise luminance-contrast SSIM, dHash Hamming
//!    distance, and optional ignored dynamic ROIs (clocks, carets).
//! 3. Detects deterministic visual anomalies even when the settled screen
//!    recovers: flat/blank frames, a contentful view suddenly disappearing to
//!    blank, transient blank flashes within a short window, and frame-interval
//!    stalls.
//! 4. Returns [`GateAction::SkipStatic`] on unchanged/noisy frames so
//!    downstream OCR and vision models consume zero tokens, or
//!    [`GateAction::EmitKeyframe`] / [`GateAction::EmitAnomaly`] with the
//!    tight [`NormalizedRect`] bounding box of changed tiles.

use serde::{Deserialize, Serialize};

use crate::desktop::{RawFrame, Rect};

const SSIM_C1: f32 = 6.5025; // (0.01 * 255)^2
const SSIM_C2: f32 = 58.5225; // (0.03 * 255)^2
const SAMPLES_PER_TILE_AXIS: usize = 8;

/// Normalized `[0.0, 1.0]` rectangle in frame space (origin top-left).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct NormalizedRect {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

impl NormalizedRect {
    /// Creates a normalized rectangle clamped into `[0.0, 1.0]`.
    pub fn clamped(x: f32, y: f32, width: f32, height: f32) -> Self {
        let x0 = x.clamp(0.0, 1.0);
        let y0 = y.clamp(0.0, 1.0);
        let x1 = (x + width.max(0.0)).clamp(x0, 1.0);
        let y1 = (y + height.max(0.0)).clamp(y0, 1.0);
        Self { x: x0, y: y0, width: x1 - x0, height: y1 - y0 }
    }

    /// True when the two rectangles overlap with non-zero area.
    pub fn intersects(&self, other: &Self) -> bool {
        let ax1 = self.x + self.width;
        let ay1 = self.y + self.height;
        let bx1 = other.x + other.width;
        let by1 = other.y + other.height;
        self.x < bx1 && ax1 > other.x && self.y < by1 && ay1 > other.y
    }

    /// Converts this normalized rectangle to pixel coordinates for a `width x height` frame.
    pub fn to_pixel_rect(&self, width: u32, height: u32) -> Rect {
        Rect {
            x: f64::from(self.x) * f64::from(width),
            y: f64::from(self.y) * f64::from(height),
            width: f64::from(self.width) * f64::from(width),
            height: f64::from(self.height) * f64::from(height),
        }
    }
}

/// Configuration for [`KeyframeGate`].
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct GateConfig {
    /// Horizontal tile count for block-wise luma comparison.
    pub grid_cols: usize,
    /// Vertical tile count for block-wise luma comparison.
    pub grid_rows: usize,
    /// Per-tile mean luma absolute difference (0..=255) needed to mark a tile changed.
    pub tile_sad_threshold: f32,
    /// Minimum number of changed non-ignored tiles required before emitting a keyframe.
    pub min_changed_tiles: usize,
    /// Global mean absolute luma difference (0..=255) above which a keyframe is emitted.
    pub mean_sad_threshold: f32,
    /// Block-wise structural similarity floor `[0.0, 1.0]`; values below emit a keyframe.
    pub ssim_threshold: f32,
    /// 64-bit dHash Hamming distance at or above which a keyframe is emitted.
    pub dhash_hamming_threshold: u32,
    /// Maximum global luma standard deviation for a frame to be considered flat/blank.
    pub blank_luma_stddev_max: f32,
    /// Maximum global mean luma for a flat frame to classify as [`BlankKind::Dark`].
    pub blank_dark_mean_max: f32,
    /// Minimum global mean luma for a flat frame to classify as [`BlankKind::Light`].
    pub blank_light_mean_min: f32,
    /// Minimum global luma standard deviation for a frame to count as contentful.
    pub content_stddev_min: f32,
    /// Window (ms) in which a contentful -> blank -> contentful sequence is flagged as a
    /// transient blank flash, or a contentful -> blank collapse is flagged as a disappearance.
    pub flash_window_ms: u64,
    /// Optional upper bound on inter-frame interval (ms) before emitting [`VisualAnomaly::FrameStall`].
    pub max_frame_interval_ms: Option<u64>,
    /// Optional heartbeat interval (ms) to force a periodic keyframe even when static.
    pub max_skip_interval_ms: Option<u64>,
    /// Normalized regions excluded from delta gating (e.g. a system clock or blinking caret).
    pub ignore_regions: Vec<NormalizedRect>,
}

impl Default for GateConfig {
    fn default() -> Self {
        Self {
            grid_cols: 32,
            grid_rows: 18,
            tile_sad_threshold: 6.0,
            min_changed_tiles: 2,
            mean_sad_threshold: 2.0,
            ssim_threshold: 0.985,
            dhash_hamming_threshold: 4,
            blank_luma_stddev_max: 3.5,
            blank_dark_mean_max: 12.0,
            blank_light_mean_min: 243.0,
            content_stddev_min: 12.0,
            flash_window_ms: 500,
            max_frame_interval_ms: None,
            max_skip_interval_ms: None,
            ignore_regions: Vec::new(),
        }
    }
}

/// Classification of a flat/unrendered frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BlankKind {
    Dark,
    Light,
    Solid,
}

/// Deterministic visual anomalies detected directly from pixel math and frame cadence.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum VisualAnomaly {
    /// Current frame has near-zero visual variance (solid black, white, or single flat color).
    BlankFrame { blank_kind: BlankKind, global_mean: f32, global_stddev: f32 },
    /// A previously contentful frame suddenly collapsed to a blank/flat frame.
    CachedViewDisappeared { prior_content_stddev: f32, elapsed_ms: u64, blank_kind: BlankKind },
    /// Content collapsed to blank and then reappeared within the flash window.
    TransientBlankFlash { blank_duration_ms: u64, prior_dhash_distance: u32 },
    /// Timestamp gap between consecutive frames exceeded `max_frame_interval_ms`.
    FrameStall { interval_ms: u64, max_interval_ms: u64 },
}

/// Compact perceptual signature of one frame.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct LumaSignature {
    pub width: u32,
    pub height: u32,
    pub cols: usize,
    pub rows: usize,
    pub tile_mean: Vec<f32>,
    pub tile_var: Vec<f32>,
    pub global_mean: f32,
    pub global_stddev: f32,
    pub dhash: u64,
}

impl LumaSignature {
    /// Extracts a compact luma tile signature and 64-bit dHash from tightly packed RGBA8 pixels.
    pub fn from_rgba(
        rgba: &[u8],
        width: u32,
        height: u32,
        cols: usize,
        rows: usize,
    ) -> Result<Self, String> {
        if width == 0 || height == 0 {
            return Err("keyframe_gate: empty frame dimensions".into());
        }
        let cols = cols.max(1);
        let rows = rows.max(1);
        let expected = (width as usize)
            .checked_mul(height as usize)
            .and_then(|n| n.checked_mul(4))
            .ok_or_else(|| "keyframe_gate: frame dimensions overflow".to_string())?;
        if rgba.len() < expected {
            return Err(format!(
                "keyframe_gate: expected at least {expected} RGBA bytes for {width}x{height}, got {}",
                rgba.len()
            ));
        }

        let w = width as usize;
        let h = height as usize;
        let stride_x = (w / (cols * SAMPLES_PER_TILE_AXIS)).max(1);
        let stride_y = (h / (rows * SAMPLES_PER_TILE_AXIS)).max(1);

        let tile_count = cols * rows;
        let mut sum = vec![0.0_f64; tile_count];
        let mut sum_sq = vec![0.0_f64; tile_count];
        let mut counts = vec![0_u32; tile_count];

        let mut dhash_sum = [0.0_f64; 9 * 8];
        let mut dhash_cnt = [0_u32; 9 * 8];

        let mut x_tile = Vec::with_capacity(w.div_ceil(stride_x));
        let mut x_dhash = Vec::with_capacity(w.div_ceil(stride_x));
        let mut x_offsets = Vec::with_capacity(w.div_ceil(stride_x));
        let mut x = 0;
        while x < w {
            x_offsets.push(x * 4);
            x_tile.push((x * cols) / w);
            x_dhash.push((x * 9) / w);
            x += stride_x;
        }

        let mut global_sum = 0.0_f64;
        let mut global_sum_sq = 0.0_f64;
        let mut global_count = 0_u64;

        let mut y = 0;
        while y < h {
            let row_base = y * w * 4;
            let ty = (y * rows) / h;
            let ty_base = ty * cols;
            let dy_base = ((y * 8) / h) * 9;

            for i in 0..x_offsets.len() {
                let off = row_base + x_offsets[i];
                let r = u32::from(rgba[off]);
                let g = u32::from(rgba[off + 1]);
                let b = u32::from(rgba[off + 2]);
                // Integer Rec.601 luma in 0..=255.
                let luma = ((77 * r + 150 * g + 29 * b) >> 8) as f64;
                let luma_sq = luma * luma;

                let tidx = ty_base + x_tile[i];
                sum[tidx] += luma;
                sum_sq[tidx] += luma_sq;
                counts[tidx] += 1;

                let didx = dy_base + x_dhash[i];
                dhash_sum[didx] += luma;
                dhash_cnt[didx] += 1;

                global_sum += luma;
                global_sum_sq += luma_sq;
                global_count += 1;
            }
            y += stride_y;
        }

        let mut tile_mean = Vec::with_capacity(tile_count);
        let mut tile_var = Vec::with_capacity(tile_count);
        for i in 0..tile_count {
            if counts[i] == 0 {
                tile_mean.push(0.0);
                tile_var.push(0.0);
            } else {
                let n = f64::from(counts[i]);
                let mean = sum[i] / n;
                let var = (sum_sq[i] / n - mean * mean).max(0.0);
                tile_mean.push(mean as f32);
                tile_var.push(var as f32);
            }
        }

        let (global_mean, global_stddev) = if global_count == 0 {
            (0.0, 0.0)
        } else {
            let n = global_count as f64;
            let mean = global_sum / n;
            let var = (global_sum_sq / n - mean * mean).max(0.0);
            (mean as f32, var.sqrt() as f32)
        };

        let mut dhash_cells = [0.0_f64; 9 * 8];
        for i in 0..(9 * 8) {
            if dhash_cnt[i] > 0 {
                dhash_cells[i] = dhash_sum[i] / f64::from(dhash_cnt[i]);
            }
        }
        let mut dhash = 0_u64;
        let mut bit = 0_u32;
        for row in 0..8 {
            let base = row * 9;
            for col in 0..8 {
                if dhash_cells[base + col] > dhash_cells[base + col + 1] {
                    dhash |= 1_u64 << bit;
                }
                bit += 1;
            }
        }

        Ok(Self {
            width,
            height,
            cols,
            rows,
            tile_mean,
            tile_var,
            global_mean,
            global_stddev,
            dhash,
        })
    }

    /// Classifies this frame as blank/flat according to `config`, or `None` if it has structure.
    pub fn blank_kind(&self, config: &GateConfig) -> Option<BlankKind> {
        if self.global_stddev > config.blank_luma_stddev_max {
            return None;
        }
        if self.global_mean <= config.blank_dark_mean_max {
            Some(BlankKind::Dark)
        } else if self.global_mean >= config.blank_light_mean_min {
            Some(BlankKind::Light)
        } else {
            Some(BlankKind::Solid)
        }
    }

    /// Hamming distance between two 64-bit dHash values (`0..=64`).
    pub fn dhash_distance(&self, other: &Self) -> u32 {
        (self.dhash ^ other.dhash).count_ones()
    }
}

/// Quantitative comparison between two [`LumaSignature`]s.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct FrameDelta {
    pub mean_sad: f32,
    pub max_tile_sad: f32,
    pub changed_tiles: usize,
    pub total_tiles: usize,
    pub changed_tile_ratio: f32,
    pub mean_ssim: f32,
    pub dhash_distance: u32,
    pub changed_roi: Option<NormalizedRect>,
}

/// Computes block-wise SAD, luminance-contrast SSIM, dHash distance, and changed-tile ROI.
pub fn compare_signatures(
    reference: &LumaSignature,
    current: &LumaSignature,
    config: &GateConfig,
) -> FrameDelta {
    let cols = current.cols;
    let rows = current.rows;
    let dhash_distance = reference.dhash_distance(current);

    if reference.cols != cols || reference.rows != rows {
        return FrameDelta {
            mean_sad: 255.0,
            max_tile_sad: 255.0,
            changed_tiles: cols * rows,
            total_tiles: cols * rows,
            changed_tile_ratio: 1.0,
            mean_ssim: 0.0,
            dhash_distance,
            changed_roi: Some(NormalizedRect { x: 0.0, y: 0.0, width: 1.0, height: 1.0 }),
        };
    }

    let mut total_tiles = 0_usize;
    let mut changed_tiles = 0_usize;
    let mut sad_sum = 0.0_f64;
    let mut max_tile_sad = 0.0_f32;
    let mut ssim_sum = 0.0_f64;

    let mut min_col = cols;
    let mut max_col = 0_usize;
    let mut min_row = rows;
    let mut max_row = 0_usize;

    let inv_cols = 1.0 / cols as f32;
    let inv_rows = 1.0 / rows as f32;

    for row in 0..rows {
        let ry = row as f32 * inv_rows;
        for col in 0..cols {
            let rx = col as f32 * inv_cols;
            if !config.ignore_regions.is_empty() {
                let tile_rect = NormalizedRect { x: rx, y: ry, width: inv_cols, height: inv_rows };
                if config.ignore_regions.iter().any(|ignored| ignored.intersects(&tile_rect)) {
                    continue;
                }
            }

            let idx = row * cols + col;
            let mu_a = reference.tile_mean[idx];
            let mu_b = current.tile_mean[idx];
            let var_a = reference.tile_var[idx];
            let var_b = current.tile_var[idx];

            let sad = (mu_a - mu_b).abs();
            sad_sum += f64::from(sad);
            if sad > max_tile_sad {
                max_tile_sad = sad;
            }

            let lum = (2.0 * mu_a * mu_b + SSIM_C1) / (mu_a * mu_a + mu_b * mu_b + SSIM_C1);
            let sd_a = var_a.sqrt();
            let sd_b = var_b.sqrt();
            let sd_delta = (sd_a - sd_b).abs();
            // Sub-2.5 luma stddev shifts on flat UI regions are codec quantization noise.
            let contrast = if sd_delta <= 2.5 {
                1.0
            } else {
                (2.0 * sd_a * sd_b + SSIM_C2) / (var_a + var_b + SSIM_C2)
            };
            let tile_ssim = (lum * contrast).clamp(0.0, 1.0);
            ssim_sum += f64::from(tile_ssim);

            total_tiles += 1;
            if sad >= config.tile_sad_threshold || sd_delta >= config.tile_sad_threshold {
                changed_tiles += 1;
                min_col = min_col.min(col);
                max_col = max_col.max(col);
                min_row = min_row.min(row);
                max_row = max_row.max(row);
            }
        }
    }

    if total_tiles == 0 {
        return FrameDelta {
            mean_sad: 0.0,
            max_tile_sad: 0.0,
            changed_tiles: 0,
            total_tiles: 0,
            changed_tile_ratio: 0.0,
            mean_ssim: 1.0,
            dhash_distance: 0,
            changed_roi: None,
        };
    }

    let changed_roi = if changed_tiles > 0 {
        let x0 = min_col as f32 / cols as f32;
        let y0 = min_row as f32 / rows as f32;
        let x1 = (max_col + 1) as f32 / cols as f32;
        let y1 = (max_row + 1) as f32 / rows as f32;
        Some(NormalizedRect::clamped(x0, y0, x1 - x0, y1 - y0))
    } else {
        None
    };

    FrameDelta {
        mean_sad: (sad_sum / total_tiles as f64) as f32,
        max_tile_sad,
        changed_tiles,
        total_tiles,
        changed_tile_ratio: changed_tiles as f32 / total_tiles as f32,
        mean_ssim: (ssim_sum / total_tiles as f64) as f32,
        dhash_distance,
        changed_roi,
    }
}

/// Gate decision for an incoming video frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GateAction {
    /// Perceptually unchanged frame: downstream OCR/vision should consume zero tokens.
    SkipStatic,
    /// Meaningful visual change: emit frame (and optional changed ROI) downstream.
    EmitKeyframe,
    /// Deterministic visual or cadence anomaly detected: emit immediately for triage.
    EmitAnomaly,
}

/// Detailed result of evaluating one frame through [`KeyframeGate`].
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct GateOutcome {
    pub frame_index: u64,
    pub timestamp_ms: u64,
    pub action: GateAction,
    pub reason: String,
    pub delta: Option<FrameDelta>,
    pub anomalies: Vec<VisualAnomaly>,
    pub signature: LumaSignature,
}

/// Cumulative counters for a [`KeyframeGate`] session.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct GateStats {
    pub frames_evaluated: u64,
    pub frames_skipped: u64,
    pub keyframes_emitted: u64,
    pub anomalies_detected: u64,
}

impl GateStats {
    /// Fraction of evaluated frames skipped at zero downstream token cost (`0.0..=1.0`).
    pub fn skip_ratio(&self) -> f64 {
        if self.frames_evaluated == 0 {
            0.0
        } else {
            self.frames_skipped as f64 / self.frames_evaluated as f64
        }
    }
}

/// Stateful perceptual keyframe-delta and visual-anomaly gate.
#[derive(Clone, Debug)]
pub struct KeyframeGate {
    config: GateConfig,
    last_emitted: Option<LumaSignature>,
    last_timestamp_ms: Option<u64>,
    last_emitted_timestamp_ms: Option<u64>,
    last_contentful: Option<(LumaSignature, u64)>,
    active_blank_since_ms: Option<u64>,
    stats: GateStats,
}

impl KeyframeGate {
    pub fn new(config: GateConfig) -> Self {
        Self {
            config,
            last_emitted: None,
            last_timestamp_ms: None,
            last_emitted_timestamp_ms: None,
            last_contentful: None,
            active_blank_since_ms: None,
            stats: GateStats::default(),
        }
    }

    pub fn config(&self) -> &GateConfig {
        &self.config
    }

    pub fn stats(&self) -> GateStats {
        self.stats
    }

    pub fn reset(&mut self) {
        self.last_emitted = None;
        self.last_timestamp_ms = None;
        self.last_emitted_timestamp_ms = None;
        self.last_contentful = None;
        self.active_blank_since_ms = None;
        self.stats = GateStats::default();
    }

    /// Evaluates a [`RawFrame`] at monotonic timestamp `timestamp_ms`.
    pub fn evaluate_frame(
        &mut self,
        frame: &RawFrame,
        timestamp_ms: u64,
    ) -> Result<GateOutcome, String> {
        self.evaluate_rgba(&frame.rgba, frame.width, frame.height, timestamp_ms)
    }

    /// Evaluates tightly packed RGBA8 pixels at monotonic timestamp `timestamp_ms`.
    pub fn evaluate_rgba(
        &mut self,
        rgba: &[u8],
        width: u32,
        height: u32,
        timestamp_ms: u64,
    ) -> Result<GateOutcome, String> {
        let sig = LumaSignature::from_rgba(
            rgba,
            width,
            height,
            self.config.grid_cols,
            self.config.grid_rows,
        )?;
        Ok(self.evaluate_signature(sig, timestamp_ms))
    }

    /// Evaluates a precomputed [`LumaSignature`] at monotonic timestamp `timestamp_ms`.
    pub fn evaluate_signature(&mut self, sig: LumaSignature, timestamp_ms: u64) -> GateOutcome {
        let frame_index = self.stats.frames_evaluated;
        self.stats.frames_evaluated += 1;

        let mut anomalies = Vec::new();

        if let (Some(max_interval), Some(prev_ts)) =
            (self.config.max_frame_interval_ms, self.last_timestamp_ms)
        {
            let interval_ms = timestamp_ms.saturating_sub(prev_ts);
            if interval_ms > max_interval {
                anomalies
                    .push(VisualAnomaly::FrameStall { interval_ms, max_interval_ms: max_interval });
            }
        }
        self.last_timestamp_ms = Some(timestamp_ms);

        let blank = sig.blank_kind(&self.config);
        let is_contentful = blank.is_none() && sig.global_stddev >= self.config.content_stddev_min;

        if let Some(blank_kind) = blank {
            anomalies.push(VisualAnomaly::BlankFrame {
                blank_kind,
                global_mean: sig.global_mean,
                global_stddev: sig.global_stddev,
            });
            if self.active_blank_since_ms.is_none() {
                if let Some((ref prior, prior_ts)) = self.last_contentful {
                    let elapsed_ms = timestamp_ms.saturating_sub(prior_ts);
                    if elapsed_ms <= self.config.flash_window_ms {
                        anomalies.push(VisualAnomaly::CachedViewDisappeared {
                            prior_content_stddev: prior.global_stddev,
                            elapsed_ms,
                            blank_kind,
                        });
                    }
                }
                self.active_blank_since_ms = Some(timestamp_ms);
            }
        } else if is_contentful {
            if let Some(blank_since) = self.active_blank_since_ms.take() {
                let blank_duration_ms = timestamp_ms.saturating_sub(blank_since);
                if blank_duration_ms <= self.config.flash_window_ms
                    && let Some((ref prior, _)) = self.last_contentful
                {
                    anomalies.push(VisualAnomaly::TransientBlankFlash {
                        blank_duration_ms,
                        prior_dhash_distance: prior.dhash_distance(&sig),
                    });
                }
            }
            self.last_contentful = Some((sig.clone(), timestamp_ms));
        }

        let delta = self
            .last_emitted
            .as_ref()
            .map(|reference| compare_signatures(reference, &sig, &self.config));

        if !anomalies.is_empty() {
            self.stats.anomalies_detected += 1;
            self.last_emitted = Some(sig.clone());
            self.last_emitted_timestamp_ms = Some(timestamp_ms);
            return GateOutcome {
                frame_index,
                timestamp_ms,
                action: GateAction::EmitAnomaly,
                reason: anomaly_reason(&anomalies).to_string(),
                delta,
                anomalies,
                signature: sig,
            };
        }

        let (Some(reference), Some(d)) = (self.last_emitted.as_ref(), delta.as_ref()) else {
            self.stats.keyframes_emitted += 1;
            self.last_emitted = Some(sig.clone());
            self.last_emitted_timestamp_ms = Some(timestamp_ms);
            return GateOutcome {
                frame_index,
                timestamp_ms,
                action: GateAction::EmitKeyframe,
                reason: "initial_frame".into(),
                delta: None,
                anomalies,
                signature: sig,
            };
        };

        if reference.width != sig.width || reference.height != sig.height {
            self.stats.keyframes_emitted += 1;
            self.last_emitted = Some(sig.clone());
            self.last_emitted_timestamp_ms = Some(timestamp_ms);
            return GateOutcome {
                frame_index,
                timestamp_ms,
                action: GateAction::EmitKeyframe,
                reason: "dimensions_changed".into(),
                delta,
                anomalies,
                signature: sig,
            };
        }

        let changed_reason = if d.changed_tiles >= self.config.min_changed_tiles {
            Some("tile_delta")
        } else if d.mean_sad >= self.config.mean_sad_threshold {
            Some("mean_sad")
        } else if d.mean_ssim < self.config.ssim_threshold {
            Some("ssim_drop")
        } else if self.config.ignore_regions.is_empty()
            && d.dhash_distance >= self.config.dhash_hamming_threshold
            && d.mean_sad >= 1.0
        {
            Some("dhash_delta")
        } else if let (Some(max_skip), Some(last_emit_ts)) =
            (self.config.max_skip_interval_ms, self.last_emitted_timestamp_ms)
        {
            if timestamp_ms.saturating_sub(last_emit_ts) >= max_skip {
                Some("heartbeat_interval")
            } else {
                None
            }
        } else {
            None
        };

        if let Some(reason) = changed_reason {
            self.stats.keyframes_emitted += 1;
            self.last_emitted = Some(sig.clone());
            self.last_emitted_timestamp_ms = Some(timestamp_ms);
            GateOutcome {
                frame_index,
                timestamp_ms,
                action: GateAction::EmitKeyframe,
                reason: reason.into(),
                delta,
                anomalies,
                signature: sig,
            }
        } else {
            self.stats.frames_skipped += 1;
            GateOutcome {
                frame_index,
                timestamp_ms,
                action: GateAction::SkipStatic,
                reason: "static_below_threshold".into(),
                delta,
                anomalies,
                signature: sig,
            }
        }
    }
}

fn anomaly_reason(anomalies: &[VisualAnomaly]) -> &'static str {
    for anomaly in anomalies {
        if matches!(anomaly, VisualAnomaly::TransientBlankFlash { .. }) {
            return "transient_blank_flash";
        }
    }
    for anomaly in anomalies {
        if matches!(anomaly, VisualAnomaly::CachedViewDisappeared { .. }) {
            return "cached_view_disappeared";
        }
    }
    for anomaly in anomalies {
        if matches!(anomaly, VisualAnomaly::BlankFrame { .. }) {
            return "blank_frame";
        }
    }
    "frame_stall"
}

#[cfg(test)]
#[path = "keyframe_gate_tests.rs"]
mod tests;
