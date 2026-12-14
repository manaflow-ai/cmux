//! A task's wire view (`bg_view`), split from `bg_tasks.rs`.

use super::*;

/// A task as the wire carries it: `state` is `running`, `exited`, `stopped`, `killed` (a signal
/// nobody here sent) or `lost` (its runner died without a word), with its last `tail` bytes.
pub(in crate::hub) fn bg_view(dir: &std::path::Path, r: &Record, tail: u64) -> Value {
    bg_view_at(dir, r, tail, None)
}

/// [`bg_view`], given the task's segment starts a listing of the folder found (`bg_folder.rs`),
/// so the view lists the folder no more.
pub(in crate::hub) fn bg_view_at(
    dir: &std::path::Path,
    r: &Record,
    tail: u64,
    segments: Option<&[u64]>,
) -> Value {
    bg_view_with(dir, r, tail, segments, || bg_gone(dir, &r.id))
}

/// [`bg_view_at`], with `gone` saying whether the task's runner is surely gone.
pub(in crate::hub) fn bg_view_with(
    dir: &std::path::Path,
    r: &Record,
    tail: u64,
    segments: Option<&[u64]>,
    gone: impl FnOnce() -> bool,
) -> Value {
    // An exit the runner wrote is final; without one, only a free lock says the runner is gone.
    let gone = r.ended_at.is_none() && gone();
    // `r` was read before the lock was looked at, and a runner writes its exit before its lock
    // frees: one that ended in between is read again, so it reads as ended, not lost.
    let fresh = gone.then(|| bg_run::read_record(dir, &r.id)).flatten();
    let r = fresh.as_ref().unwrap_or(r);
    let running = r.ended_at.is_none() && !gone;
    let state = match (running, r.ended_at, r.stopped, r.signal) {
        (true, ..) => "running",
        (_, None, ..) => "lost",
        (_, _, true, _) => "stopped",
        (_, _, _, Some(_)) => "killed",
        _ => "exited",
    };
    let read = bg_run::read_output_at(dir, &r.id, None, tail, segments).unwrap_or_default();
    let mut view = json!({
        "id": r.id, "sessionId": r.session_id, "command": r.command, "cwd": r.cwd,
        "description": r.description, "notify": r.notify, "resultLine": r.result_line,
        "state": state, "pid": r.pid, "startedAt": r.started_at, "endedAt": r.ended_at,
        "exitCode": r.exit_code, "signal": r.signal, "totalBytes": read.total,
        "keptFromByte": read.kept_from, "tail": String::from_utf8_lossy(&read.data),
        // Set when the spool failed (a full disk): output after it is gone, so it is incomplete.
        "outputError": r.output_error,
        // The Claude Code subagent that started it (`{id, type}`); null: the lead agent.
        "startedBy": r.subagent,
        // The harness tool call that started it (the Bash call acpmux's hook rewrote); null: none.
        "toolCallId": r.tool_call_id,
    });
    if r.result_line {
        let end = bg_run::read_output_at(dir, &r.id, None, LIST_TAIL, segments).unwrap_or_default();
        let text = String::from_utf8_lossy(&end.data);
        let last = text.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or_default();
        view.set("lastLine", json!(last));
    }
    if let Some(why) = bg_run::exit_warning(&view) {
        view.set("exitWarning", json!(why));
    }
    let (summary, status) = bg_run::outcome(&view);
    view.set("summary", json!(summary));
    view.set("status", json!(status));
    view
}

#[cfg(all(test, acpmux_tests_hub, unix))]
mod tests {
    use super::*;

    /// A view reads the task's record, then its lock. A runner that writes its exit and frees
    /// its lock between the two has ended, not been lost: the view reads the exit it wrote (a
    /// quick command's start answer said "lost" with its output complete, 2026-12-13).
    #[test]
    fn a_task_that_ends_between_its_record_and_its_lock_is_ended_not_lost() {
        let dir = tempfile::tempdir().unwrap();
        let read =
            Record { id: "bg-quick".to_owned(), command: "true".to_owned(), ..Record::default() };
        let ended = Record { ended_at: Some(2), exit_code: Some(0), ..read.clone() };
        let path = dir.path().join("bg-quick.json");
        let view = bg_view_with(dir.path(), &read, 0, None, || {
            std::fs::write(&path, serde_json::to_vec(&ended).unwrap()).unwrap();
            true
        });
        assert_eq!(view["state"], "exited", "{view}");
        assert_eq!(view["exitCode"], 0, "{view}");
        // One that left no exit at all is lost.
        let gone = tempfile::tempdir().unwrap();
        assert_eq!(bg_view_with(gone.path(), &read, 0, None, || true)["state"], "lost");
    }
}
