//! A known loopback model endpoint can be checked without waking its harness.

use std::io::ErrorKind;
use std::net::SocketAddr;
use std::sync::atomic::Ordering;
use std::time::Duration;

use tokio::net::TcpStream;
use tokio::sync::Notify;

use super::{CutTurn, Hub, Mark, Session};
use crate::protocol::session::RetryReason;

const RECHECK_MS: u64 = 15_000;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(1);

/// Only hold for an explicit, unambiguous socket on this host. Any other route
/// keeps the ordinary continuation attempts.
fn loopback_endpoint(session: &Session) -> Option<SocketAddr> {
    let env = session.launch_env.lock().unwrap_or_else(|e| e.into_inner());
    let env = env.as_ref()?;
    let routes = ["ANTHROPIC_BASE_URL", "OPENAI_BASE_URL"];
    let mut urls = routes.iter().filter_map(|key| env.get(*key)).filter(|url| !url.is_empty());
    let url = urls.next()?;
    let addr: SocketAddr = super::super::turn_retry::url_host(url)?.parse().ok()?;
    (urls.all(|other| other == url) && addr.ip().is_loopback() && addr.port() != 0).then_some(addr)
}

impl Hub {
    pub(super) async fn wait_refused_endpoint(
        &self,
        session: &Session,
        cut: &CutTurn<'_>,
        attempt: usize,
        reason: RetryReason,
        wake: &Notify,
    ) {
        // Attempt 2 already gives a stale harness a chance to restart with a fresh route.
        if attempt <= 2
            || reason != RetryReason::Transport
            || !crate::turn_errors::is_refused_connection(cut.error)
        {
            return;
        }
        let Some(addr) = loopback_endpoint(session) else { return };
        let mut held = false;
        while !self.shutting_down()
            && !session.respawn_when_quiet.load(Ordering::SeqCst)
            && matches!(
                session.auto_resume.lock().as_ref(),
                Some(Mark::Waiting { turn, retry: Some(retry), .. })
                    if turn == cut.turn_id && retry.attempt == attempt as u64
            )
        {
            let result = tokio::select! {
                result = tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect(addr)) => result,
                () = wake.notified() => return,
            };
            // Other errors, including a probe timeout, leave recovery to the harness.
            if !matches!(result, Ok(Err(e)) if e.kind() == ErrorKind::ConnectionRefused) {
                return;
            }
            if !held {
                self.append_retry(
                    session,
                    "auto_resume_endpoint_refused",
                    serde_json::json!({
                        "turnId": cut.turn_id, "attempt": attempt
                    }),
                );
                held = true;
            }
            let ms = self
                .config
                .read()
                .await
                .auto_resume_delays_ms
                .as_deref()
                .and_then(|delays| delays.first().copied())
                .unwrap_or(RECHECK_MS)
                .clamp(1, RECHECK_MS);
            tokio::select! {
                () = tokio::time::sleep(Duration::from_millis(ms)) => {}
                () = wake.notified() => return,
            }
        }
    }
}
