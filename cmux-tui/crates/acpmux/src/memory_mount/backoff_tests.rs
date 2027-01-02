use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::Router;
use axum::http::StatusCode;
use axum::routing::get;

use super::*;
use crate::memory_mount::client::Client;
use crate::memory_mount::engine::{Engine, Report};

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
fn identical_failures_warn_once_then_debug_and_recover() {
    let mut state = FailureState::default();
    let err_a = anyhow::anyhow!("memory tree: error sending request");
    let err_b = anyhow::anyhow!("memory tree: HTTP 503");

    let info_log = capture("info", || {
        assert_eq!(state.on_err(Scope::Team, &err_a), Duration::from_secs(1));
        assert_eq!(state.on_err(Scope::Team, &err_a), Duration::from_secs(2));
        assert_eq!(state.on_err(Scope::Team, &err_a), Duration::from_secs(4));
        assert_eq!(state.on_err(Scope::Team, &err_b), Duration::from_secs(8));
        state.on_ok(Scope::Team, &Report::default());
    });
    let warns: Vec<&str> = info_log.lines().filter(|l| l.contains("WARN")).collect();
    assert_eq!(
        warns.len(),
        2,
        "expected one WARN per distinct error:
{info_log}"
    );
    assert!(warns[0].contains("error sending request"), "{info_log}");
    assert!(warns[1].contains("HTTP 503"), "{info_log}");
    assert!(
        info_log.lines().any(|l| l.contains("INFO") && l.contains("recovered")),
        "expected recovery INFO log:
{info_log}"
    );
}

#[test]
fn backoff_caps_at_max_and_not_deployed_waits_ten_minutes() {
    let mut state = FailureState::default();
    let err = anyhow::anyhow!("offline");
    let mut last = Duration::ZERO;
    for _ in 0..16 {
        last = state.on_err(Scope::Private, &err);
    }
    assert_eq!(last, MAX_BACKOFF);

    let nd = anyhow::Error::new(NotDeployed);
    assert_eq!(state.on_err(Scope::Private, &nd), NOT_DEPLOYED_BACKOFF);
}

#[tokio::test]
async fn local_file_edits_during_backoff_do_not_bypass_retry_wait() {
    let hits = Arc::new(AtomicUsize::new(0));
    let hits_route = hits.clone();
    let app = Router::new().route(
        "/v1/memory/{scope}/tree",
        get(move || {
            let hits = hits_route.clone();
            async move {
                hits.fetch_add(1, Ordering::SeqCst);
                StatusCode::SERVICE_UNAVAILABLE
            }
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });

    let tmp = tempfile::tempdir().unwrap();
    let client = Client::new(format!("http://{addr}"), "tok".to_owned()).unwrap();
    let engine = Engine::new(client, Scope::Team, tmp.path(), "test-host".to_owned()).unwrap();
    let dir = crate::memory_mount::scope_dir(tmp.path(), Scope::Team);
    let shutdown = Arc::new(tokio::sync::Notify::new());
    let shutdown_task = shutdown.clone();
    let runner = tokio::spawn(async move {
        engine.run(&shutdown_task).await;
    });

    // Wait for the initial failing pass (enters 1s backoff), then write files rapidly within 600ms.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while hits.load(Ordering::SeqCst) == 0 && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(hits.load(Ordering::SeqCst), 1);

    for i in 0..4 {
        std::fs::write(dir.join(format!("note-{i}.md")), format!("edit {i}")).unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    // Still inside the initial 1s backoff (elapsed ~400ms since first failure): must not have
    // bypassed the backoff to hammer the unreachable store on every 300ms local edit burst.
    tokio::time::sleep(Duration::from_millis(150)).await;
    let during_backoff = hits.load(Ordering::SeqCst);
    assert_eq!(
        during_backoff, 1,
        "local edits must not break out of failure backoff early (hits={during_backoff})"
    );

    shutdown.notify_waiters();
    let _ = tokio::time::timeout(Duration::from_secs(2), runner).await;
    server.abort();
}
