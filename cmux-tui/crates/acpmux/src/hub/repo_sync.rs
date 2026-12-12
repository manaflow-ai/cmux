//! A Cloud seed must finish before the harness or its file-write tools run.
//!
//! One exception, for a harness start ([`wait_for_start`]): a Claude Code session runs every tool
//! through the `cmux-repo-sync` PreToolUse callback (`claude_stdio/hook_callback.rs`), and a
//! `codex app-server` acpmux starts in a filling checkout through a PreToolUse hook
//! (`codex_repo_gate.rs`), each of which waits for the whole checkout. Such a start may go ahead
//! once the seed says the head is in place (`Probe::HeadReady`), so its first prompt waits on the
//! root and instruction files only, never on the whole clone (cmuxterm-hq
//! goals/cloud-no-network-wait.md). A Codex that started without the hook (too old, or its own
//! command line names hooks) waits for the whole checkout before its first prompt
//! ([`start_waits_for_all`]). Every other harness, and every tool and write, still waits for the
//! whole checkout.
use super::*;

#[cfg(unix)]
pub(super) type Ready = cmux_git::sync_barrier::Ready;
#[cfg(not(unix))]
pub(super) type Ready = ();

/// How long a turn waits for the person's Mac to mount a projected folder again
/// ([`cmux_git::sync_barrier::ended_projection`]): its daemon ended before the Mac's whole listing
/// (a restart at the machine's resume), and the Mac's next dial mounts it whole, which marks it
/// ready. The first prompt after a resume races that dial.
#[cfg(unix)]
const PROJECTION_RECONNECT_WAIT: std::time::Duration = std::time::Duration::from_secs(120);

/// Only an active sync retries, for as long as it runs: its producer holds the marker's lock
/// while it lives, and a failed or dead one leaves the checkout incomplete. Failure,
/// cancellation and unreadable state refuse the operation; none turns a partial checkout into
/// ready. No deadline fails a wait while the seed is alive (the timer rule).
pub(super) async fn wait(
    session: &Session,
    path: std::path::PathBuf,
    cancelled: impl Fn() -> bool,
) -> Result<Ready, RpcError> {
    wait_until(session, path, false, cancelled)
        .await?
        .ok_or_else(|| RpcError::internal("a whole-checkout wait ended at the head"))
}

/// [`wait`] for a harness start. `head_ok`: the harness gates each of its tools on the whole
/// checkout itself, so the start goes ahead at the head (`None`: no lease, the seed runs on).
pub(super) async fn wait_for_start(
    session: &Session,
    path: std::path::PathBuf,
    head_ok: bool,
    cancelled: impl Fn() -> bool,
) -> Result<Option<Ready>, RpcError> {
    wait_until(session, path, head_ok, cancelled).await
}

/// Whether a harness started from `profile` may run every tool through the sync gate itself:
/// Claude Code over its stream registers the `cmux-repo-sync` PreToolUse callback for every tool
/// (matcher `*`, `claude_stdio::outbound::initialize_request`, on unix), and a local
/// `codex app-server` may start with the repository hook (`codex_repo_gate.rs`; whether it did
/// is known once it started, [`start_waits_for_all`]). Another harness may run a read or a
/// full-access tool that no permission request shows, so it waits for the whole checkout.
pub(super) fn gates_its_tools(profile: &crate::config::HarnessProfile) -> bool {
    let remote = profile.env.get(crate::agent::REMOTE_ENV_POLICY_KEY).is_some_and(|v| v == "1");
    cfg!(unix)
        && (profile.kind == crate::config::HarnessKind::ClaudeStdio
            || (!remote && crate::codex_app_server::is_profile_launch(&profile.argv)))
}

/// [`gates_its_tools`] for a running agent, from what it speaks and how it started rather than
/// the profile: a reload may change the profile's harness without replacing the agent. Only
/// Claude Code's translator registers the callback: the daemon's own for a direct child, or the
/// one in its `__agent-host` (the same `Translator`, `agent_host/host.rs`), which its host record
/// names. Only a Codex started with the hook runs it. A host that does not say (an older build)
/// waits.
///
/// Before, a hosted Claude counted as an agent that does not gate its tools: every Cloud start
/// (agents run under hosts) waited for the whole copy in its first `child_for` (`set_model`,
/// `set_mode` of `session/new`), though `ensure_child` had started it at the head.
pub(super) fn child_gates_its_tools(child: &crate::agent::ChildAgent) -> bool {
    cfg!(unix) && (child.runs_claude_translator() || child.codex_repo_gated)
}

/// Whether a start that went ahead at the head (`head_ok`) by its Codex profile must still wait
/// for the whole checkout before its first prompt: the Codex it started has no repository hook
/// (older than `codex_repo_gate::MIN_VERSION`, its command line names hooks, a hosted agent).
/// A Claude Code start keeps its own rule (its hosted agent answers the callback itself).
pub(super) fn start_waits_for_all(
    head_ok: bool,
    profile: &crate::config::HarnessProfile,
    child: &crate::agent::ChildAgent,
) -> bool {
    head_ok
        && profile.kind != crate::config::HarnessKind::ClaudeStdio
        && !child_gates_its_tools(child)
}

async fn wait_until(
    session: &Session,
    path: std::path::PathBuf,
    head_ok: bool,
    cancelled: impl Fn() -> bool,
) -> Result<Option<Ready>, RpcError> {
    #[cfg(not(unix))]
    {
        let _ = (session, path, head_ok, cancelled);
        Ok(Some(()))
    }
    #[cfg(unix)]
    {
        use cmux_git::sync_barrier::{Probe, probe};
        let started = tokio::time::Instant::now();
        // When this wait first saw the folder as a projection whose daemon ended
        // ([`PROJECTION_RECONNECT_WAIT`] counts from then, not from the turn's start): a sync that
        // ran live for minutes and then ended still gives the Mac its whole window. A live sync
        // seen again clears it.
        let mut ended_since: Option<tokio::time::Instant> = None;
        loop {
            if cancelled() {
                return Err(super::turns::stopped_before_prompt());
            }
            let path = path.clone();
            let (state, projection) = tokio::task::spawn_blocking(move || {
                let state = probe(&path);
                let projection = matches!(state, Ok(Probe::Incomplete))
                    && cmux_git::sync_barrier::ended_projection(&path);
                (state, projection)
            })
            .await
            .map_err(|error| RpcError::internal(error.to_string()))?;
            let state = state
                .map_err(|error| refusal(format!("cannot read repository sync state: {error}")))?;
            if cancelled() {
                return Err(super::turns::stopped_before_prompt());
            }
            match state {
                Probe::Ready(ready) => {
                    let waited_ms = started.elapsed().as_millis();
                    if waited_ms >= 100 {
                        tracing::info!(session = %session.id, waited_ms, "repository sync completed before agent operation");
                    }
                    return Ok(Some(ready));
                }
                Probe::HeadReady if head_ok => {
                    let waited_ms = started.elapsed().as_millis();
                    tracing::info!(
                        session = %session.id,
                        waited_ms,
                        "repository head in place; the harness starts while the rest arrives"
                    );
                    return Ok(None);
                }
                // A folder of the person's Mac whose daemon ended before its whole listing: the
                // Mac mounts it again when it reconnects. Wait a while for that, never on an
                // empty or dead mount as if it were the folder.
                Probe::Incomplete if projection => {
                    let since = *ended_since.get_or_insert_with(|| {
                        tracing::info!(session = %session.id, "projected folder ended short of its whole listing; waiting for the Mac to mount it again");
                        tokio::time::Instant::now()
                    });
                    if since.elapsed() >= PROJECTION_RECONNECT_WAIT {
                        return Err(projection_away());
                    }
                }
                Probe::Incomplete => {
                    return Err(refusal(
                        "repository sync did not complete; retry syncing the repository",
                    ));
                }
                Probe::HeadReady | Probe::Syncing => ended_since = None,
            }
            // No timer remains after ready/cancel/failure. Unlike a blocking
            // flock, this wait cannot strand a worker after the turn is stopped.
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
    }
}

#[cfg(unix)]
fn refusal(message: impl Into<String>) -> RpcError {
    RpcError::new(-32000, message).with_data(json!({"reason": "repo_sync_incomplete"}))
}

/// A projected folder the Mac has not mounted again within [`PROJECTION_RECONNECT_WAIT`]: the
/// person cannot "retry syncing"; their Mac reconnects the folder by itself while cmux runs there.
#[cfg(unix)]
pub(super) fn projection_away() -> RpcError {
    RpcError::new(
        -32000,
        "this folder is read from the person's Mac, which has not connected it to this machine \
         since the machine resumed; it reconnects by itself while cmux is open on that Mac. \
         Send the message again once it does",
    )
    .with_data(json!({"reason": "projection_away"}))
}
