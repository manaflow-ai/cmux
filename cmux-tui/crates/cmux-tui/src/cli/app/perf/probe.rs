//! `cmux app perf doctor --probe [--probe-samples N]`: drives the interactive elements over the
//! doctor's window and times each round trip: tab and workspace switch (there and back), the
//! sidebar (hide and show), the command palette (open and close) and typing into a terminal
//! `cmux app perf sim` made (it types into no terminal of the person's).
//!
//! It takes `--probe-samples` (default 30) timed samples per action, spread over the window,
//! after one warmup round (two samples per action) it drops; when the rounds need longer than
//! the window, the window runs on until they are done and the report says so. Each action
//! reports p50 and p95; a p95 from fewer than 20 samples is marked low-n and judged by no
//! budget. The doctor's own frames, stalls and layout counters cover the same window, so they
//! show what the driving cost.

use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use serde_json::{Map, Value, json};

use super::super::GlobalArgs;
use super::stats;

/// Input to the next frame at 60 Hz: the most an interaction may take and still feel instant.
pub(in crate::cli::app) const RESPONSE_BUDGET_MS: f64 = 1000.0 / 60.0;
/// How often the window loop looks at the clock between rounds.
// timeout: sampling tick between probe rounds; this is an intentional 50 ms cadence.
const TICK: Duration = Duration::from_millis(50);
/// The pause after each action so the app draws it before the next.
const SETTLE: Duration = Duration::from_millis(150);

/// One timed interaction.
#[derive(Debug, Clone, PartialEq)]
pub(in crate::cli::app) struct Interaction {
    pub element: &'static str,
    pub ms: f64,
    pub ok: bool,
    /// The first round's: timed, counted apart, left out of the percentiles.
    pub warmup: bool,
}

/// The rounds for `samples` timed samples per action: one warmup round, then two samples per
/// action a round (there and back; two terminals typed into).
pub(in crate::cli::app) fn probe_rounds(samples: usize) -> usize {
    1 + samples.div_ceil(2)
}

/// When round `index` of `rounds` is due: spread evenly from the window's start.
pub(in crate::cli::app) fn round_due(index: usize, rounds: usize, window: Duration) -> Duration {
    if rounds == 0 { Duration::ZERO } else { window.mul_f64(index as f64 / rounds as f64) }
}

/// The elements, in report order.
pub(in crate::cli::app) const ELEMENTS: [&str; 5] =
    ["tab", "workspace", "sidebar", "palette", "terminal"];

/// The interactions driven, there and back so the app ends as it started.
const ROUNDS: &[(&str, &str, &str)] = &[
    ("tab", "nextSurface", "prevSurface"),
    ("workspace", "nextSidebarTab", "prevSidebarTab"),
    ("sidebar", "toggleSidebar", "toggleSidebar"),
    ("palette", "commandPalette", "commandPalette"),
];

fn timed(stream: &mut UnixStream, params: Value) -> (f64, bool) {
    let start = Instant::now();
    let ok = super::call(stream, "action.run", params).is_some();
    (start.elapsed().as_secs_f64() * 1000.0, ok)
}

fn drive(stream: &mut UnixStream, terminals: &[String], warmup: bool, out: &mut Vec<Interaction>) {
    for (element, there, back) in ROUNDS {
        for action in [there, back] {
            let (ms, ok) = timed(stream, json!({ "action": action, "origin": "script" }));
            out.push(Interaction { element, ms, ok, warmup });
            std::thread::sleep(SETTLE);
        }
    }
    for tab in terminals.iter().take(2) {
        let (ms, ok) = timed(
            stream,
            json!({ "action": "terminal.sendText", "args": { "text": " " }, "target": format!("tab:{tab}"), "focus": false, "origin": "script" }),
        );
        out.push(Interaction { element: "terminal", ms, ok, warmup });
    }
}

/// Drives the rounds over `window` on a connection of its own; the report's `interactions`.
pub(in crate::cli::app) fn run_window(
    global: &GlobalArgs,
    window: Duration,
    samples: usize,
) -> Value {
    let mut stream = match super::super::connect_command(global) {
        Ok(stream) => stream,
        Err(error) => {
            std::thread::sleep(window);
            return json!({ "unavailable": true, "error": error });
        }
    };
    let terminals = super::sim::state_terminal_tabs(global);
    let rounds = probe_rounds(samples);
    let mut done = 0;
    let mut interactions = Vec::new();
    let start = Instant::now();
    while start.elapsed() < window || done < rounds {
        if crate::shutdown_requested() {
            break;
        }
        if done < rounds && start.elapsed() >= round_due(done, rounds, window) {
            drive(&mut stream, &terminals, done == 0, &mut interactions);
            done += 1;
        } else {
            std::thread::sleep(TICK);
        }
    }
    summary(&interactions, samples, done, start.elapsed(), window, terminals.len())
}

/// The `interactions` section: per element its count, failures and p50/p95 against
/// [`RESPONSE_BUDGET_MS`]; pure arithmetic over what [`run_window`] timed.
pub(in crate::cli::app) fn summary(
    interactions: &[Interaction],
    samples: usize,
    rounds: usize,
    elapsed: Duration,
    window: Duration,
    terminals: usize,
) -> Value {
    let mut elements = Map::new();
    for element in ELEMENTS {
        let of = || interactions.iter().filter(|i| i.element == element);
        let timed: Vec<f64> = of().filter(|i| i.ok && !i.warmup).map(|i| i.ms).collect();
        let failed = of().filter(|i| !i.ok).count();
        if of().next().is_none() {
            continue;
        }
        let mut row = json!({ "count": timed.len(), "failed": failed });
        if let (Some(fields), Some(s)) =
            (row.as_object_mut(), stats::summarize(&timed, RESPONSE_BUDGET_MS))
        {
            fields.insert("p50_ms".into(), json!(stats::round(s.p50, 2)));
            fields.insert("p95_ms".into(), json!(stats::round(s.p95, 2)));
            fields.insert("max_ms".into(), json!(stats::round(s.max, 2)));
            fields.insert("low_n".into(), json!(stats::low_n(s.count)));
        }
        elements.insert(element.into(), row);
    }
    json!({
        "samples_per_action": samples,
        "rounds": rounds,
        "elapsed_s": stats::round(elapsed.as_secs_f64(), 1),
        "window_s": window.as_secs(),
        "extended": elapsed > window + Duration::from_secs(1),
        "sim_terminals": terminals,
        "budget_ms": stats::round(RESPONSE_BUDGET_MS, 2),
        "elements": elements,
    })
}
