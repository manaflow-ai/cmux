//! When a chat ends, and what its agents left running then (part of `hub/turns/close.rs`).

use super::*;

/// Whether closing `session` for `why` ends the chat. This is the one place that says so.
///
/// A chat ends when a person or a program closes it, or deletes it (closed at once; the delete's
/// grace keeps only its history). It does not end when
/// - it moves to another machine: it goes on there, and what it runs here stays;
/// - an import replaces this copy with another of the same chat, on this machine;
/// - its agent goes and it stays open: idle, a changed profile or login, a failover, an agent that
///   died, a daemon that stops or updates, a link that is lost and made again. None of these is a
///   close, and neither is an archive: the chat is only put away.
#[cfg_attr(not(unix), allow(dead_code))]
pub(in crate::hub::turns) fn ends_chat(session: &Session, why: &CloseWhy) -> bool {
    !session.replaced.load(Ordering::SeqCst) && why.outcome.as_deref() != Some(MOVED)
}

/// The outcome of a close that moved the chat (`hub/transfer_out.rs`, `moved_close_why`).
#[cfg_attr(not(unix), allow(dead_code))]
const MOVED: &str = "moved";

/// Ends what the agents of the chat `session_id` put in the background, on a daemon that runs its
/// agents without a host: a program whose parent exited (a shell's `server &`) is no longer found
/// under its agent, and runs on while the chat is open. Each carries the chat's mark
/// (`AGENT_MARK`), also one that an earlier agent of the chat started; no other chat's program and
/// no background task of the daemon's does. Only this user's, and each only as the process it was
/// when found. What serves more than the chat is left alone (`cmux_process::serves_more`). An agent
/// host ends its own agent's programs (`agent_host/host/orphan.rs`).
#[cfg(unix)]
pub(super) async fn end_left_running(session_id: &str) {
    let mark = session_id.to_owned();
    match tokio::task::spawn_blocking(move || end_marked_now(&mark)).await {
        Ok(Ok(left)) if left.is_empty() => {}
        Ok(Ok(pids)) => {
            tracing::warn!(session = %session_id, ?pids, "programs the chat's agents left in the background did not end");
        }
        Ok(Err(e)) => {
            tracing::warn!(session = %session_id, "the chat's background programs may still run: {e}");
        }
        Err(e) => {
            tracing::warn!(session = %session_id, "the chat's background programs may still run: {e}");
        }
    }
}

/// [`end_left_running`]'s work: the pids of those that did not go.
#[cfg(unix)]
fn end_marked_now(mark: &str) -> anyhow::Result<Vec<u32>> {
    use crate::agent_host::tree;
    let list = || {
        tree::marked_of_this_user(crate::starter_session_marks::AGENT_MARK, mark)
            .map(the_chats_own)
            .ok_or_else(|| anyhow::anyhow!("the process list could not be read"))
    };
    let left = end_listed(std::time::Duration::from_secs(1), list, tree::kill_still_running)?;
    Ok(left.iter().map(|p| p.pid).collect())
}

/// `found` without what serves more than the chat, and without what no longer says what it is.
#[cfg(unix)]
fn the_chats_own(
    mut found: Vec<crate::agent_host::tree::Started>,
) -> Vec<crate::agent_host::tree::Started> {
    use cmux_process::serves_more::{Process, held};
    let mut listed = Vec::new();
    found.retain(|p| match crate::agent_host::tree::argv(p.pid) {
        Some(argv) => {
            listed.push(Process { pid: p.pid, parent: p.ppid(), argv, names: Vec::new() });
            true
        }
        None => false,
    });
    let held = held(&listed, &std::collections::BTreeSet::new(), &[]);
    found.retain(|p| !held.contains(&p.pid));
    found
}

/// Kills what `list` finds and looks again until it finds none, since one can start another while
/// it is ended; what is still there `gone_within` after the first kill. Counted from there: a
/// busy machine can take longer than that to list its processes once, and none is given up unkilled.
#[cfg(unix)]
fn end_listed<P>(
    gone_within: std::time::Duration,
    mut list: impl FnMut() -> anyhow::Result<Vec<P>>,
    mut kill: impl FnMut(&[P]),
) -> anyhow::Result<Vec<P>> {
    let mut first_kill: Option<std::time::Instant> = None;
    loop {
        let found = list()?;
        if found.is_empty() || first_kill.is_some_and(|at| at.elapsed() >= gone_within) {
            return Ok(found);
        }
        kill(&found);
        first_kill.get_or_insert_with(std::time::Instant::now);
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// The scope the running agent `child` is in, read before it ends. None for one that no longer
/// runs: its pid may be another program's by now.
#[cfg(target_os = "linux")]
pub(super) async fn scope_of(child: &ChildAgent) -> Option<String> {
    static SAID: std::sync::Once = std::sync::Once::new();
    if !child.is_alive().await {
        return None;
    }
    let pid = child.host_record().and_then(|r| r.harness_pid).or(child.pid)?;
    let scope = cmux_process::chat_scope::of(pid);
    if scope.is_none() {
        SAID.call_once(|| {
            tracing::warn!("chat_scope_none: an agent runs in no scope of its own; a program it started without the chat's mark runs on after the chat");
        });
    }
    scope
}

#[cfg(not(target_os = "linux"))]
pub(super) async fn scope_of(_child: &ChildAgent) -> Option<String> {
    None
}

/// Ends what the agents of the chat `session_id` left running on Linux: the scopes in the chat's
/// own slice, those of agents that slept long ago included, and `scope`, the last agent's, where
/// chats share one slice (`session_total::agent_scopes`). A
/// program stays in its agent's scope whatever its parent or environment. Background tasks have
/// scopes of their own and are not ended here. What serves more than the chat moves out first, or
/// the scope is kept (`cmux_process::chat_scope`).
#[cfg(target_os = "linux")]
pub(super) async fn end_agent_scopes(session_id: &str, scope: Option<String>) {
    use cmux_process::chat_scope::{self, Ended};
    let marks = &crate::starter_session_marks::STARTER_SESSION_MARKS;
    let ends =
        crate::session_total::agent_scopes(session_id, scope).into_iter().map(|scope| async move {
            let why = match tokio::task::spawn_blocking(move || chat_scope::end(&scope, marks))
                .await
            {
                Ok(Ok(Ended::All)) => return,
                Ok(Ok(Ended::Kept(why))) => {
                    format!(
                        "chat_scope_kept: it holds a process that serves more than this chat: {why}"
                    )
                }
                Ok(Err(e)) => format!("chat_scope_not_ended: programs in it may still run: {e}"),
                Err(e) => format!("chat_scope_not_ended: programs in it may still run: {e}"),
            };
            tracing::warn!(session = %session_id, "{why}");
        });
    futures::future::join_all(ends).await;
}

#[cfg(not(target_os = "linux"))]
pub(super) async fn end_agent_scopes(_session_id: &str, _scope: Option<String>) {}

#[cfg(all(test, acpmux_tests_hub, unix))]
mod tests {
    use super::*;

    /// However long the list took, what it found is killed once and looked for again.
    #[test]
    fn what_a_slow_list_finds_is_still_killed() {
        let running = std::cell::RefCell::new(vec![7]);
        let list = || Ok(running.borrow().clone());
        let kill = |found: &[i32]| running.borrow_mut().retain(|pid| !found.contains(pid));
        assert!(end_listed(std::time::Duration::ZERO, list, kill).unwrap().is_empty());
        assert!(running.borrow().is_empty());
        // One that does not go is named, not counted as ended.
        let left = end_listed(std::time::Duration::ZERO, || Ok(vec![8]), |_| {}).unwrap();
        assert_eq!(left, [8]);
    }
}
