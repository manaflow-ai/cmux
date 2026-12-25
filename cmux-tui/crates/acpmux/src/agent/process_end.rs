//! How an agent's processes end, and the error of one that did not start (the agent itself
//! is in the parent module).

use super::*;
#[cfg(unix)]
use cmux_process::chat_scope;

/// SIGKILL to an agent's process group once dropped: at the end of `ChildAgent::terminate`'s
/// grace, or earlier when its caller drops the terminate future after the SIGTERM went out.
#[cfg(unix)]
pub(super) struct KillGroupOnDrop(pub(super) Option<i32>);

#[cfg(unix)]
impl Drop for KillGroupOnDrop {
    fn drop(&mut self) {
        if let Some(pg) = self.0 {
            unsafe {
                libc::killpg(pg, libc::SIGKILL);
            }
        }
    }
}

/// The processes under a direct agent, by pid and start time, taken before
/// its group is signalled: a helper the harness moved out of its group
/// (setsid, Node's `detached: true`) is out of reach of the group signal
/// and runs on with parent pid 1 once the harness is gone (cx-n3uid). The
/// pid is read only while the agent is not reaped (`Child::id` is Some), so
/// it cannot name a reused pid. Not reached, as in `terminate_unadoptable`:
/// a helper that already has ppid 1 (a double fork) or starts after this.
#[cfg(unix)]
pub(super) async fn under_unreaped(child: Option<&Child>) -> Vec<crate::agent_host::tree::Started> {
    let Some(pid) = child.and_then(Child::id) else { return Vec::new() };
    tokio::task::spawn_blocking(move || crate::agent_host::tree::descendants(&[pid]))
        .await
        .unwrap_or_default()
}

#[cfg(unix)]
impl ChildAgent {
    /// Ends what a direct agent that ended left running: its scope where it had one, then what
    /// carries its mark.
    pub(super) async fn end_left(&self) {
        let scope = self.scope.get().cloned().flatten();
        end_left_by(&self.name, scope, self.mark.as_deref(), chat_scope::end).await;
    }
}

/// `chat_scope::end`, or a test's stand-in for one that keeps the scope.
#[cfg(unix)]
type EndScope = fn(&str, &[&str]) -> std::io::Result<chat_scope::Ended>;

/// [`ChildAgent::end_left`]: a scope that was kept leaves the search by mark to do.
#[cfg(unix)]
async fn end_left_by(agent: &str, scope: Option<String>, mark: Option<&str>, end: EndScope) {
    if let Some(why) = end_scope_by(scope, end).await {
        tracing::warn!(agent, "{why}");
    }
    end_marked(agent, mark).await;
}

/// Ends the scope an agent that ended ran in (`cmux_process::chat_scope`; Linux), with all that is
/// left in it but cmux's own long-lived processes; what to log when that did not work. The caller
/// then ends what carries the agent's mark, in the scope or not.
#[cfg(unix)]
pub(crate) async fn end_scope(scope: Option<String>) -> Option<String> {
    end_scope_by(scope, chat_scope::end).await
}

#[cfg(unix)]
async fn end_scope_by(scope: Option<String>, end: EndScope) -> Option<String> {
    let scope = scope?;
    let marks = &crate::starter_session_marks::STARTER_SESSION_MARKS;
    let error = match tokio::task::spawn_blocking(move || end(&scope, marks)).await {
        Ok(Ok(chat_scope::Ended::All)) => return None,
        Ok(Ok(chat_scope::Ended::Kept(why))) => {
            return Some(format!(
                "chat_scope_kept: it holds a process that serves more than this chat: {why}"
            ));
        }
        Ok(Err(e)) => e.to_string(),
        Err(e) => e.to_string(),
    };
    Some(format!("chat_scope_not_ended: programs in it may still run: {error}"))
}

/// Ends what a direct agent put in the background and [`under_unreaped`] no longer finds under it:
/// a program whose parent exited (a shell's `server &`). Each still carries the random mark its
/// agent started with (`AGENT_MARK`), so no other agent's program and no background task of the
/// daemon's is taken; only this user's, and each only as the process it was when found. Only for
/// an agent that ended, as an agent host does it (`agent_host/host/orphan.rs`, `end_marked`).
#[cfg(unix)]
async fn end_marked(agent: &str, mark: Option<&str>) {
    let Some(mark) = mark.map(str::to_owned) else { return };
    match tokio::task::spawn_blocking(move || end_marked_now(&mark)).await {
        Ok(Ok(left)) if left.is_empty() => {}
        Ok(Ok(pids)) => {
            tracing::warn!(agent, ?pids, "programs the agent left in the background did not end");
        }
        Ok(Err(e)) => tracing::warn!(agent, "the agent's background programs may still run: {e}"),
        Err(e) => tracing::warn!(agent, "the agent's background programs may still run: {e}"),
    }
}

/// [`end_marked`]'s work: the pids of those that did not go.
#[cfg(unix)]
fn end_marked_now(mark: &str) -> Result<Vec<u32>> {
    use crate::agent_host::tree;
    let list = || {
        tree::marked_of_this_user(crate::starter_session_marks::AGENT_MARK, mark)
            .context("the process list could not be read")
    };
    let left = end_listed(std::time::Duration::from_secs(1), list, tree::kill_still_running)?;
    Ok(left.iter().map(|p| p.pid).collect())
}

/// Kills what `list` finds and looks again until it finds none, since one can start another while
/// it is ended; what is still there `gone_within` after the first kill. Counted from there: a
/// busy machine can take longer than that to list its processes once, and none is given up unkilled.
#[cfg(unix)]
fn end_listed<P>(
    gone_within: std::time::Duration,
    mut list: impl FnMut() -> Result<Vec<P>>,
    mut kill: impl FnMut(&[P]),
) -> Result<Vec<P>> {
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

/// SIGKILL each of `procs` that still runs as the same process: what the
/// group signal of a direct agent did not reach.
#[cfg(unix)]
pub(super) async fn end_still_running(procs: Vec<crate::agent_host::tree::Started>) {
    if procs.is_empty() {
        return;
    }
    let _ =
        tokio::task::spawn_blocking(move || crate::agent_host::tree::kill_still_running(&procs))
            .await;
}

/// Debug builds only: `ACPMUX_TEST_READER_STOP_HOLD_MS` holds a host link's reader once it stopped,
/// before it marks the link stopped, as a busy runtime does, so the daemon's integration tests
/// can reattach the link meanwhile. Bounded; release builds have no seam.
#[cfg(debug_assertions)]
pub(super) async fn reader_stop_hold() {
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_READER_STOP_HOLD_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        tokio::time::sleep(std::time::Duration::from_millis(ms.min(10_000))).await;
    }
}

/// Debug builds only: `ACPMUX_TEST_ACK_FAILS_ONCE=TEXT` fails the acknowledgement of the first
/// host entry whose text holds TEXT, once per process, as a link whose writer stopped first does:
/// the reader stops while the socket still looks open. Release builds have no seam.
#[cfg(debug_assertions)]
pub(super) fn ack_fails_once(entry: &crate::agent_host::Entry) -> bool {
    use crate::agent_host::Entry;
    static FIRED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    let Ok(text) = std::env::var("ACPMUX_TEST_ACK_FAILS_ONCE") else { return false };
    let msg = match entry {
        Entry::Tap { msg, .. } | Entry::In { msg } => msg.to_string(),
        _ => return false,
    };
    msg.contains(&text) && !FIRED.swap(true, Ordering::SeqCst)
}

/// The error of an agent (or its agent host) that did not start; `what` says which, e.g.
/// "spawn agent claude". Out of descriptors, the bare "Too many open files (os error 24)"
/// read like the agent's fault (cmux16, 2026-10-22): say it is the daemon's, with its limit
/// and what to do.
pub(crate) fn spawn_error(what: &str, e: std::io::Error) -> anyhow::Error {
    #[cfg(unix)]
    if matches!(e.raw_os_error(), Some(libc::EMFILE | libc::ENFILE)) {
        let mut lim = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
        let limit = if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut lim) } == 0 {
            format!(" (its limit is {})", lim.rlim_cur)
        } else {
            String::new()
        };
        return anyhow!(
            "{what}: the acpmux daemon is out of open files{limit}; \
             `acpmux daemon shutdown` stops it and the next acpmux command starts it again: {e}"
        );
    }
    anyhow::Error::new(e).context(what.to_owned())
}

#[cfg(all(test, unix))]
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

    /// A scope that keeps an owner whose move failed: the owner runs on, and what the agent left
    /// behind still ends by its mark.
    #[tokio::test]
    async fn a_kept_scope_still_ends_what_carries_the_mark() {
        let sleeper = |mark: Option<&str>| {
            let mut cmd = std::process::Command::new("sleep");
            cmd.arg("60").envs(mark.map(|m| (crate::starter_session_marks::AGENT_MARK, m)));
            cmd.spawn().unwrap()
        };
        let mark = uuid::Uuid::new_v4().simple().to_string();
        let (mut program, mut owner) = (sleeper(Some(&mark)), sleeper(None));
        let scope = Some("/a-scope".to_owned());
        let kept: EndScope = |_, _| Ok(chat_scope::Ended::Kept("no answer".to_owned()));
        end_left_by("test", scope, Some(&mark), kept).await;
        let (ended, runs) = (program.try_wait().unwrap(), owner.try_wait().unwrap().is_none());
        let _ = (program.kill(), program.wait(), owner.kill(), owner.wait());
        assert!(ended.is_some(), "the agent's program ran on");
        assert!(runs, "the owner ended with the chat");
    }
}
