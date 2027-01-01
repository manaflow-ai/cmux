//! Vault pull worker log deduplication: standing outcomes (`not_granted`, `off`, unchanged `ok`)
//! log once at `info` on transition (with next-step guidance for `not_granted`) and stay at
//! `debug` while unchanged.

use std::sync::{Arc, Mutex};

#[derive(Clone, Default)]
struct LogLines(Arc<Mutex<Vec<u8>>>);

impl std::io::Write for LogLines {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

fn capture(filter: &str, f: impl FnOnce()) -> String {
    let lines = LogLines::default();
    let writer = lines.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new(filter))
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .with_writer(move || writer.clone())
        .finish();
    tracing::subscriber::with_default(subscriber, f);
    String::from_utf8_lossy(&lines.0.lock().unwrap()).into_owned()
}

#[test]
fn not_granted_logs_once_at_info_with_guidance_then_debug_while_unchanged() {
    let mut said = None;
    let info_log = capture("info", || {
        super::log_pull_ok("not_granted", false, &mut said);
        super::log_pull_ok("not_granted", false, &mut said);
        super::log_pull_ok("busy", false, &mut said);
        super::log_pull_ok("not_granted", false, &mut said);
    });
    assert_eq!(said.as_deref(), Some("vault.not_granted"));
    let info_lines: Vec<&str> = info_log.lines().collect();
    assert_eq!(info_lines.len(), 1, "expected a single INFO line:\n{info_log}");
    assert!(info_lines[0].contains("INFO") && info_lines[0].contains("not_granted"), "{info_log}");
    assert!(info_lines[0].contains("grant"), "expected next-step guidance:\n{info_log}");

    let debug_log = capture("debug", || {
        super::log_pull_ok("not_granted", false, &mut said);
    });
    assert!(debug_log.contains("DEBUG") && debug_log.contains("not_granted"), "{debug_log}");
}

#[test]
fn steady_off_and_unchanged_ok_log_on_transition_or_change_only() {
    let mut said = None;
    let info_log = capture("info", || {
        super::log_pull_ok("off", false, &mut said);
        super::log_pull_ok("off", false, &mut said);
        super::log_pull_ok("ok", false, &mut said);
        super::log_pull_ok("ok", false, &mut said);
        super::log_pull_ok("ok", true, &mut said);
        super::log_pull_ok("ok", false, &mut said);
    });
    let lines: Vec<&str> = info_log.lines().collect();
    assert_eq!(lines.len(), 3, "expected off, initial ok, and changed ok only:\n{info_log}");
    assert!(lines[0].contains(r#"result="off""#), "{info_log}");
    assert!(lines[1].contains(r#"result="ok""#), "{info_log}");
    assert!(lines[2].contains(r#"result="ok""#), "{info_log}");
}

#[test]
fn transient_failure_or_unjoin_resets_not_granted_streak() {
    let mut said = None;
    let info_log = capture("info", || {
        super::log_pull_ok("not_granted", false, &mut said);
        super::log_pull_failure("vault.unavailable", 1, &mut said);
        assert_eq!(said, None);
        super::log_pull_ok("not_granted", false, &mut said);
        super::log_pull_ok("not_joined", false, &mut said);
        assert_eq!(said, None);
        super::log_pull_ok("not_granted", false, &mut said);
    });
    let not_granted_infos =
        info_log.lines().filter(|l| l.contains("INFO") && l.contains("not_granted")).count();
    assert_eq!(not_granted_infos, 3, "expected INFO after each reset:\n{info_log}");
}
