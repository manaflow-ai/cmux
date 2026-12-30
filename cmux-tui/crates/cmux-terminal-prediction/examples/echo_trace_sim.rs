//! Keystroke-to-paint latency on recorded echoes, per link profile.
//!
//! `cargo run --release -p cmux-terminal-prediction --example echo_trace_sim -- TRACE...`
//!
//! `latency_sim` echoes each key as its own byte, as a bare shell does. The
//! programs people type into answer otherwise: a line editor with a colored
//! prompt, or an agent's TUI that redraws its input box. A trace is what one
//! program wrote back for each typed key, recorded in a pty
//! (`capture_echo.py`): one line of hex for everything before the first key,
//! then one line per key, `KEYHEX ECHOHEX`.
//!
//! Each trace is replayed on the link profiles of `cmux-fault/link-profiles.json`
//! (good-wifi, lte, lossy-3): a key is sent after 80..160 ms, its echo comes
//! back one round trip later plus 0..=jitter each way, a lost leg arrives one
//! retransmit timeout later (max(200 ms, 2 x rtt)), never reordered. The phone
//! presents a frame every 16.7 ms. A key is painted one frame after the overlay
//! first draws it (the engine said to redraw and its newest speculative glyph
//! is that key), else one frame after its echo arrives.
//!
//! Reported per row: key-to-paint p50, p95, max and the keys over 100 ms,
//! the p95 of the keys the overlay drew before their echo (one whole frame
//! after the key, and at the next vsync after it, the screen's own cadence),
//! the share of keys predicted, visible withdrawals, the speculative glyphs
//! left once every echo is in (must be 0), and why the engine was not
//! predicting when a key was pressed (its `Status`).

use cmux_terminal_prediction::{
    PredictionConfiguration, Standing, Status, TerminalPredictionEngine,
};
use std::collections::BTreeMap;
use std::process::ExitCode;
use std::time::Duration;

const FRAME_US: u64 = 16_667;
const ROUNDS: u64 = 8;

struct Profile {
    name: &'static str,
    rtt_ms: u64,
    jitter_ms: u64,
    loss_per_mille: u64,
}

/// The rows of `cmux-tui/crates/cmux-fault/link-profiles.json` (version 1).
const PROFILES: [Profile; 3] = [
    Profile { name: "good-wifi@1", rtt_ms: 2, jitter_ms: 0, loss_per_mille: 0 },
    Profile { name: "lte@1", rtt_ms: 70, jitter_ms: 0, loss_per_mille: 5 },
    Profile { name: "lossy-3@1", rtt_ms: 70, jitter_ms: 300, loss_per_mille: 30 },
];

/// xorshift64*, so every run replays the same session.
struct Random(u64);

impl Random {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    fn range(&mut self, low: u64, high: u64) -> u64 {
        let span = high.saturating_sub(low).saturating_add(1).max(1);
        low.saturating_add(self.next().checked_rem(span).unwrap_or(0))
    }
}

struct Trace {
    name: String,
    preamble: Vec<u8>,
    keys: Vec<(Vec<u8>, Vec<u8>)>,
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(b.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

fn unhex(text: &str) -> Vec<u8> {
    let (pairs, _) = text.as_bytes().as_chunks::<2>();
    pairs.iter().filter_map(|&[hi, lo]| Some((hex_nibble(hi)? << 4) | hex_nibble(lo)?)).collect()
}

fn load(path: &str) -> Result<Trace, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    let mut lines = text.lines();
    let preamble = unhex(lines.next().unwrap_or_default().trim());
    let keys = lines
        .filter(|line| !line.trim().is_empty())
        .map(|line| {
            let mut parts = line.split_whitespace();
            (unhex(parts.next().unwrap_or_default()), unhex(parts.next().unwrap_or_default()))
        })
        .collect();
    let name = std::path::Path::new(path)
        .file_stem()
        .map_or_else(|| path.to_owned(), |s| s.to_string_lossy().into_owned());
    Ok(Trace { name, preamble, keys })
}

#[derive(Clone, Copy)]
enum Event {
    Key(usize),
    Echo(usize),
    Frame,
}

#[derive(Default)]
struct Row {
    paint_ms: Vec<f64>,
    /// Key-to-paint of the keys the overlay drew.
    predicted_ms: Vec<f64>,
    /// The same keys painted at the next vsync after the overlay drew them,
    /// instead of one whole frame later.
    predicted_vsync_ms: Vec<f64>,
    predicted: usize,
    withdrawals: usize,
    left_over: usize,
    status: BTreeMap<&'static str, usize>,
}

fn status_name(status: Status) -> &'static str {
    match status {
        Status::Disabled => "disabled",
        Status::LocalSurface => "local",
        Status::Listening => "listening",
        Status::LinkIsFastEnough => "fast-link",
        Status::AlternateScreen => "alt-screen",
        Status::Suspended => "suspended",
        Status::Predicting => "predicting",
    }
}

fn us(time: u64) -> Duration {
    Duration::from_micros(time)
}

fn speculative(engine: &TerminalPredictionEngine) -> usize {
    engine.glyphs().iter().filter(|g| g.standing == Standing::Speculative).count()
}

fn replay(trace: &Trace, profile: &Profile, full_screen: bool, seed: u64, row: &mut Row) {
    let mut random = Random(seed | 1);
    let count = trace.keys.len();
    let mut typed_at = Vec::with_capacity(count);
    let mut echo_at = Vec::with_capacity(count);
    let mut clock: u64 = 2_000_000;
    let mut last_echo = 0u64;
    let retransmit = profile.rtt_ms.saturating_mul(2_000).max(200_000);
    for _ in 0..count {
        clock = clock.saturating_add(random.range(80_000, 160_000));
        let mut trip = profile.rtt_ms.saturating_mul(1_000);
        for _leg in 0..2 {
            if profile.jitter_ms > 0 {
                let jitter = random.range(0, profile.jitter_ms.saturating_mul(1_000)) >> 1;
                trip = trip.saturating_add(jitter);
            }
            while random.next().checked_rem(1000).unwrap_or(0) < profile.loss_per_mille {
                trip = trip.saturating_add(retransmit);
            }
        }
        let arrival = clock.saturating_add(trip).max(last_echo.saturating_add(1));
        last_echo = arrival;
        typed_at.push(clock);
        echo_at.push(arrival);
    }
    let mut events: Vec<(u64, u8, Event)> = Vec::new();
    for (key, (&t_in, &t_echo)) in typed_at.iter().zip(&echo_at).enumerate() {
        events.push((t_in, 1, Event::Key(key)));
        events.push((t_echo, 0, Event::Echo(key)));
    }
    let end = last_echo.saturating_add(2_000_000);
    let mut frame = 1_000_000u64.saturating_add(FRAME_US);
    while frame < end {
        events.push((frame, 2, Event::Frame));
        frame = frame.saturating_add(FRAME_US);
    }
    events.sort_by_key(|&(time, order, _)| (time, order));

    let configuration = PredictionConfiguration {
        predict_in_full_screen_apps: full_screen,
        ..PredictionConfiguration::default()
    };
    let mut engine = TerminalPredictionEngine::new(configuration, true, true);
    engine.observed_output(&trace.preamble, us(1_000_000));
    engine.presented_frame(us(1_000_000));
    let mut shown_at: Vec<Option<u64>> = vec![None; count];
    let debug = std::env::var_os("ECHO_SIM_DEBUG").is_some();
    let mut log: Vec<String> = Vec::new();
    for &(time, _, event) in &events {
        let before = speculative(&engine);
        let mut confirmed = 0usize;
        match event {
            Event::Key(key) => {
                let status = engine.status(us(time));
                if debug && key > 2 && status != Status::Predicting {
                    eprintln!(
                        "{} key {key} at {:.0} ms: {}; glyphs {:?}; last {:?}",
                        profile.name,
                        time as f64 / 1000.0,
                        status_name(status),
                        engine.glyphs(),
                        log.iter().rev().take(4).collect::<Vec<_>>()
                    );
                }
                log.push(format!("key {key} {:.0}", time as f64 / 1000.0));
                let entry = row.status.entry(status_name(status)).or_default();
                *entry = entry.saturating_add(1);
                if let Some((bytes, _)) = trace.keys.get(key)
                    && engine.sent(bytes, us(time))
                {
                    let newest = engine.glyphs().last().copied();
                    if newest.is_some_and(|g| {
                        g.standing == Standing::Speculative
                            && bytes.len() == 1
                            && bytes.first() == Some(&g.character)
                    }) && let Some(slot) = shown_at.get_mut(key)
                    {
                        *slot = Some(time);
                    }
                }
            }
            Event::Echo(key) => {
                if let Some((_, echo_bytes)) = trace.keys.get(key) {
                    log.push(format!(
                        "echo {key} {:.0} {:?}",
                        time as f64 / 1000.0,
                        String::from_utf8_lossy(echo_bytes)
                    ));
                    engine.observed_output(echo_bytes, us(time));
                    let after = speculative(&engine);
                    confirmed = before.saturating_sub(after).min(1);
                }
            }
            Event::Frame => {
                engine.presented_frame(us(time));
            }
        }
        if speculative(&engine).saturating_add(confirmed) < before {
            row.withdrawals = row.withdrawals.saturating_add(1);
        }
    }
    engine.tick(us(end));
    row.left_over = row.left_over.saturating_add(speculative(&engine));
    let frame_ms = FRAME_US as f64 / 1000.0;
    // A program that coalesces keys (an agent TUI's render throttle) paints a
    // key with the next echo that carries anything.
    let mut painted_by = echo_at.clone();
    for key in (0..count).rev() {
        if trace.keys.get(key).is_some_and(|(_, e)| e.is_empty())
            && let Some(&next_t) = painted_by.get(key.saturating_add(1))
            && let Some(slot) = painted_by.get_mut(key)
        {
            *slot = next_t;
        }
    }
    for ((&t_typed, &t_painted), &shown_opt) in typed_at.iter().zip(&painted_by).zip(&shown_at) {
        let painted = shown_opt.map_or(t_painted, |shown| shown.min(t_painted));
        let ms = painted.saturating_sub(t_typed) as f64 / 1000.0 + frame_ms;
        row.paint_ms.push(ms);
        if let Some(shown) = shown_opt.filter(|&shown| shown <= t_painted) {
            row.predicted_ms.push(ms);
            let vsync = 1_000_000u64.saturating_add(
                shown.saturating_sub(1_000_000).div_ceil(FRAME_US).saturating_mul(FRAME_US),
            );
            row.predicted_vsync_ms.push(vsync.saturating_sub(t_typed) as f64 / 1000.0);
        }
        row.predicted = row.predicted.saturating_add(usize::from(shown_opt.is_some()));
    }
}

fn percentile_index(len: usize, p_scaled: usize) -> usize {
    if len == 0 {
        return 0;
    }
    let rank = len.saturating_mul(p_scaled).div_ceil(100);
    rank.clamp(1, len).saturating_sub(1)
}

fn percentile(sorted: &[f64], p_scaled: usize) -> f64 {
    sorted.get(percentile_index(sorted.len(), p_scaled)).copied().unwrap_or(0.0)
}

fn main() -> ExitCode {
    let mut traces = Vec::new();
    for path in std::env::args().skip(1) {
        match load(&path) {
            Ok(trace) => traces.push(trace),
            Err(err) => {
                eprintln!("{err}");
                return ExitCode::FAILURE;
            }
        }
    }
    if traces.is_empty() {
        eprintln!("usage: echo_trace_sim TRACE...");
        return ExitCode::from(2);
    }
    println!(
        "| program | link | full-screen apps | keys | paint p50 ms | p95 | max | keys >100 ms | predicted p95 | at next vsync | predicted | withdrawals | wrong left | status at key press |"
    );
    println!("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|");
    for trace in &traces {
        for full_screen in [false, true] {
            for profile in &PROFILES {
                let mut row = Row::default();
                for round in 0..ROUNDS {
                    replay(
                        trace,
                        profile,
                        full_screen,
                        0x5EED ^ (round << 8) ^ profile.rtt_ms,
                        &mut row,
                    );
                }
                let p95 = |values: &[f64]| {
                    let mut sorted = values.to_vec();
                    sorted.sort_by(f64::total_cmp);
                    if sorted.is_empty() {
                        "-".to_owned()
                    } else {
                        format!("{:.1}", percentile(&sorted, 95))
                    }
                };
                let predicted_p95 = p95(&row.predicted_ms);
                let vsync_p95 = p95(&row.predicted_vsync_ms);
                let mut sorted = row.paint_ms.clone();
                sorted.sort_by(f64::total_cmp);
                let over = sorted.iter().filter(|&&ms| ms > 100.0).count();
                let status = row
                    .status
                    .iter()
                    .map(|(name, n)| format!("{name} {n}"))
                    .collect::<Vec<_>>()
                    .join(", ");
                let max_val = sorted.last().copied().unwrap_or(0.0);
                println!(
                    "| {} | {} | {} | {} | {:.1} | {:.1} | {:.1} | {} | {} | {} | {:.0}% | {} | {} | {} |",
                    trace.name,
                    profile.name,
                    if full_screen { "on" } else { "off" },
                    sorted.len(),
                    percentile(&sorted, 50),
                    percentile(&sorted, 95),
                    max_val,
                    over,
                    predicted_p95,
                    vsync_p95,
                    row.predicted as f64 * 100.0 / sorted.len().max(1) as f64,
                    row.withdrawals,
                    row.left_over,
                    status
                );
            }
        }
    }
    ExitCode::SUCCESS
}
