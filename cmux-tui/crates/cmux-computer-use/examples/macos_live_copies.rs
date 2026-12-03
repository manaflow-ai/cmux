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
//! it again at once. One JSON line per step (`paused_ms`: the read after the
//! pause; `warm_ms`: the read right after it), then one summary line. With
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

    fn p50(v: &mut [f64]) -> f64 {
        if v.is_empty() {
            return f64::NAN;
        }
        v.sort_by(f64::total_cmp);
        v[v.len() / 2]
    }

    pub fn main() {
        let args: Vec<String> = std::env::args().skip(1).collect();
        let [app, sessions, steps, think, rest @ ..] = args.as_slice() else {
            eprintln!("usage: macos_live_copies APP_ID SESSIONS STEPS THINK_MS [HOLD_S]");
            std::process::exit(2);
        };
        let sessions: usize = sessions.parse().expect("SESSIONS");
        let steps: usize = steps.parse().expect("STEPS");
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
        for t in threads {
            match t.join() {
                Ok(Some(r)) => {
                    launch.push(r.0);
                    paused.extend(r.1);
                    warm.extend(r.2);
                }
                _ => failed += 1,
            }
        }
        let stats = engine.app_copies().map(|c| c.stats()).unwrap_or_default();
        println!(
            "{}",
            json!({
                "summary": true,
                "sessions": sessions,
                "failed": failed,
                "launch_p50_ms": p50(&mut launch),
                "paused_step_p50_ms": p50(&mut paused.clone()),
                "warm_step_p50_ms": p50(&mut warm.clone()),
                "steps": paused.len(),
                "pauses": stats.pauses,
                "resumes": stats.resumes,
                "forced_resumes": stats.forced_resumes,
                "wall_s": started.elapsed().as_secs(),
            })
        );
        drop(engine);
        let _ = std::fs::remove_dir_all(&state);
    }

    type SessionResult = (f64, Vec<f64>, Vec<f64>);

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
            return None;
        }
        let pid = out.body["pid"].as_u64()?;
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
            if !a_err {
                paused.push(a);
            }
            if !b_err {
                warm.push(b);
            }
        }
        engine.idle(&ctx.session, false);
        std::thread::sleep(hold);
        engine.end_session(&ctx.session);
        Some((launch_ms, paused, warm))
    }
}
