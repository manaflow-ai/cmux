//! Drives `launch_app` with `own_copy` on this Mac's real desktop, for live
//! verification of agents' own app copies and their pause between steps:
//!
//! ```text
//! cargo run -p cmux-computer-use --example macos_live_copies -- APP_ID SESSIONS STEPS THINK_MS [HOLD_S]
//! ```
//!
//! Each of SESSIONS agent sessions (threads, as the worker runs them) gets
//! its own copy of APP_ID, waits for its window, then STEPS times: does
//! nothing for THINK_MS (its copy pauses after the grace), reads its
//! window's accessibility tree (the call resumes the copy first) and reads
//! it again at once. One JSON line per step (`paused_ms`: read after the
//! think interval, which may be shorter than the pause grace; `warm_ms`: the
//! read right after it), then one summary line. A run with failed or missing
//! steps exits unsuccessfully after cleanup; timing summaries use paired successes. With
//! HOLD_S the copies stay (paused) that long before the sessions end, so
//! their footprint can be read from outside. Every copy is quit and removed
//! at the end.

#[cfg(target_os = "macos")]
fn main() {
    live::main();
}

#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("macos_live_copies runs on macOS only");
}

#[cfg(target_os = "macos")]
mod live {
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use cmux_computer_use::engine::{CallContext, Engine, EngineParts};
    use cmux_computer_use::platform::macos::MacDesktop;
    use cmux_computer_use::policy::OriginKind;
    use serde_json::json;

    fn ms(d: Duration) -> f64 {
        (d.as_secs_f64() * 1000.0 * 10.0).round() / 10.0
    }

    // Nearest-rank percentile. An empty sample is JSON null, not a latency.
    fn percentile(sorted: &[f64], percent: usize) -> Option<f64> {
        if sorted.is_empty() {
            return None;
        }
        let rank = (sorted.len() as f64 * percent as f64 / 100.0).ceil() as usize;
        Some(sorted[rank.clamp(1, sorted.len()) - 1])
    }

    fn coverage(
        expected: usize,
        completed: usize,
        failed_steps: usize,
        failed_sessions: usize,
    ) -> (usize, usize, bool) {
        let observed = completed.saturating_add(failed_steps);
        let missing = expected.saturating_sub(observed);
        let passed = expected > 0
            && completed == expected
            && failed_steps == 0
            && failed_sessions == 0;
        (observed, missing, passed)
    }

    #[cfg(test)]
    mod tests {
        use super::{coverage, percentile};

        #[test]
        fn a_success_requires_every_requested_pair_and_session() {
            assert_eq!(coverage(8, 8, 0, 0), (8, 0, true));
            assert_eq!(coverage(8, 7, 1, 1), (8, 0, false));
            assert_eq!(coverage(8, 4, 0, 1), (4, 4, false));
            assert_eq!(coverage(8, 8, 0, 1), (8, 0, false));
            assert_eq!(coverage(8, 7, 0, 0), (7, 1, false));
            assert_eq!(coverage(8, 8, 1, 0), (9, 0, false));
            assert_eq!(coverage(0, 0, 0, 0), (0, 0, false));
        }

        #[test]
        fn nearest_rank_includes_tail_and_handles_empty_samples() {
            let samples = (1..=100).map(f64::from).collect::<Vec<_>>();
            assert_eq!(percentile(&samples, 50), Some(50.0));
            assert_eq!(percentile(&samples, 95), Some(95.0));
            assert_eq!(percentile(&samples, 99), Some(99.0));
            assert_eq!(percentile(&[7.0], 99), Some(7.0));
            assert_eq!(percentile(&[], 50), None);
        }
    }

    pub fn main() {
        let args: Vec<String> = std::env::args().skip(1).collect();
        let [app, sessions, steps, think, rest @ ..] = args.as_slice() else {
            eprintln!("usage: macos_live_copies APP_ID SESSIONS STEPS THINK_MS [HOLD_S]");
            std::process::exit(2);
        };
        let sessions: usize = sessions.parse().expect("SESSIONS");
        let steps: usize = steps.parse().expect("STEPS");
        let Some(expected_steps) = sessions.checked_mul(steps) else {
            eprintln!("SESSIONS * STEPS overflows");
            std::process::exit(2);
        };
        if expected_steps == 0 || rest.len() > 1 {
            eprintln!("SESSIONS and STEPS must be positive; at most one HOLD_S is accepted");
            std::process::exit(2);
        }
        let think = Duration::from_millis(think.parse().expect("THINK_MS"));
        let hold = Duration::from_secs(rest.first().map_or(0, |h| h.parse().expect("HOLD_S")));
        let state =
            std::env::temp_dir().join(format!("cmux-cu-live-copies-{}", std::process::id()));
        let mut parts = EngineParts::new(Arc::new(MacDesktop::new(None)));
        parts.state_dir = Some(state.clone());
        let engine = Arc::new(Engine::new(parts));
        let started = Instant::now();
        let threads: Vec<_> = (0..sessions)
            .map(|i| {
                let engine = Arc::clone(&engine);
                let app = app.clone();
                std::thread::spawn(move || run_session(&engine, i, &app, steps, think, hold))
            })
            .collect();
        let mut paused = Vec::new();
        let mut warm = Vec::new();
        let mut launch = Vec::new();
        let mut failed = 0;
        let mut failed_steps = 0;
        for t in threads {
            match t.join() {
                Ok(Some(r)) => {
                    launch.push(r.0);
                    paused.extend(r.1);
                    warm.extend(r.2);
                    failed_steps += r.3;
                    if r.3 > 0 {
                        failed += 1;
                    }
                }
                _ => failed += 1,
            }
        }
        let stats = engine.app_copies().map(|c| c.stats()).unwrap_or_default();
        launch.sort_by(f64::total_cmp);
        paused.sort_by(f64::total_cmp);
        warm.sort_by(f64::total_cmp);
        let completed_steps = paused.len();
        let (observed_steps, missing_steps, passed) =
            coverage(expected_steps, completed_steps, failed_steps, failed);
        println!(
            "{}",
            json!({
                "summary": true,
                "sessions": sessions,
                "failed": failed,
                "launch_p50_ms": percentile(&launch, 50),
                "launch_p95_ms": percentile(&launch, 95),
                "launch_p99_ms": percentile(&launch, 99),
                "paused_step_p50_ms": percentile(&paused, 50),
                "paused_step_p95_ms": percentile(&paused, 95),
                "paused_step_p99_ms": percentile(&paused, 99),
                "warm_step_p50_ms": percentile(&warm, 50),
                "warm_step_p95_ms": percentile(&warm, 95),
                "warm_step_p99_ms": percentile(&warm, 99),
                "steps": completed_steps,
                "expected_steps": expected_steps,
                "observed_steps": observed_steps,
                "failed_steps": failed_steps,
                "missing_steps": missing_steps,
                "think_ms": think.as_millis(),
                "hold_s": hold.as_secs(),
                "passed": passed,
                "pauses": stats.pauses,
                "resumes": stats.resumes,
                "forced_resumes": stats.forced_resumes,
                "wall_s": started.elapsed().as_secs(),
            })
        );
        drop(engine);
        let _ = std::fs::remove_dir_all(&state);
        if !passed {
            std::process::exit(1);
        }
    }

    type SessionResult = (f64, Vec<f64>, Vec<f64>, usize);

    fn run_session(
        engine: &Engine,
        i: usize,
        app: &str,
        steps: usize,
        think: Duration,
        hold: Duration,
    ) -> Option<SessionResult> {
        let ctx = CallContext {
            session: format!("live-copy-{i}"),
            label: "live check".into(),
            call_id: None,
            origin: OriginKind::Local,
            tag: None,
        };
        let t = Instant::now();
        let out = engine.call(&ctx, "launch_app", &json!({"app_id": app, "own_copy": true}));
        if out.is_error {
            eprintln!("session {i}: launch_app: {}", out.to_json());
            engine.end_session(&ctx.session);
            return None;
        }
        let Some(pid) = out.body["pid"].as_u64() else {
            eprintln!("session {i}: launch_app returned no pid");
            engine.end_session(&ctx.session);
            return None;
        };
        let mut window = String::new();
        let end = Instant::now() + Duration::from_secs(60);
        while window.is_empty() && Instant::now() < end {
            let list = engine.call(&ctx, "list_windows", &json!({}));
            window = list.body["windows"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|w| w["pid"].as_u64() == Some(pid))
                .and_then(|w| w["window_id"].as_str())
                .unwrap_or_default()
                .to_string();
            if window.is_empty() {
                std::thread::sleep(Duration::from_millis(250));
            }
        }
        let launch_ms = ms(t.elapsed());
        if window.is_empty() {
            eprintln!("session {i}: its copy showed no window");
            engine.end_session(&ctx.session);
            return None;
        }
        let (mut paused, mut warm) = (Vec::new(), Vec::new());
        let mut failed_steps = 0;
        for step in 0..steps {
            std::thread::sleep(think);
            let read = |engine: &Engine| {
                let t = Instant::now();
                let out = engine.call(&ctx, "get_ui_tree", &json!({"window_id": window}));
                (ms(t.elapsed()), out.is_error)
            };
            let (a, a_err) = read(engine);
            let (b, b_err) = read(engine);
            println!(
                "{}",
                json!({"session": i, "step": step, "paused_ms": a, "warm_ms": b, "error": a_err || b_err})
            );
            // Keep samples paired so failures cannot bias one distribution independently.
            if a_err || b_err {
                failed_steps += 1;
            } else {
                paused.push(a);
                warm.push(b);
            }
        }
        engine.idle(&ctx.session, false);
        std::thread::sleep(hold);
        engine.end_session(&ctx.session);
        Some((launch_ms, paused, warm, failed_steps))
    }
}
