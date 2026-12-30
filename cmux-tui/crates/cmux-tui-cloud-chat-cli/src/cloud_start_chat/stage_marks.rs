//! The marks a finished start answers: `stages`, `stages_ms` and `link`.
//!
//! A machine's record is not a machine that runs, and a link that waits for it is not a slow link (Leo, 2026-12-01:
//! "the p95s are also partially on our side"). So a start reads two records it did not write itself: the connect
//! log its own dials appended to ([`link_split`]: how long they were held for the machine's daemon, how long they
//! spent linking) and, with `--timings` for a machine it made, the machine's own record of when the provider
//! reported it running.

use std::time::{SystemTime, UNIX_EPOCH};

use super::*;

/// What a run notes as it begins, to read those records against when it ends.
pub(super) struct Began {
    /// Where the connect log ended: this run's own dials come after ([`link_split::mark`]).
    dial_mark: Option<u64>,
    /// The wall clock, epoch ms: what a machine record's own times are read against.
    wall_ms: Option<u64>,
}

impl Began {
    /// Now. A test's run notes nothing: its clock and its machines are its own, and it reads no log of this host's.
    pub(super) fn now() -> Self {
        if cfg!(test) {
            return Self { dial_mark: None, wall_ms: None };
        }
        let wall = SystemTime::now().duration_since(UNIX_EPOCH).ok();
        Self {
            dial_mark: crate::host::link_split_mark(),
            wall_ms: wall.and_then(|since| u64::try_from(since.as_millis()).ok()),
        }
    }
}

/// Sets a done start's `stages` (the named marks, as cloud-journey.ts names them; `reply` once a turn's end was
/// read), `stages_ms` (the step trace) and `link` (its connect as its own dials split it).
pub(super) fn finish(
    timed: &mut Timed<'_>,
    request: &Request,
    answer: &mut Value,
    stages: Value,
    began: &Began,
) {
    let machine = at(answer, "machine_id").as_str().map(str::to_owned);
    let link = machine.as_deref().and_then(|id| crate::host::link_split_since(began.dial_mark, id));
    let mut marks = crate::host::start_stages_chat(
        &stages,
        &timed.marks,
        answer,
        link.as_ref().and_then(|(joined, _)| *joined),
    );
    let now = timed.now();
    if answer.get("turn").is_some() || answer.get("reply").is_some() {
        marks.mark("reply", now);
    }
    // Read after the run's end (`now`), so the read is in no stage and not in `total`.
    if request.timings
        && answer.get("new_machine") == Some(&json!(true))
        && let (Some(id), Some(began)) = (machine.as_deref(), began.wall_ms)
        && let Some(since) = running_since_ms(timed, id)
    {
        marks.set("running", crate::host::start_stages_running_at(since, began));
    }
    if let Some((_, link_json)) = link {
        answer.set("link", link_json);
    }
    answer.set("stages", marks.finish(now));
    answer.set("stages_ms", stages);
}

/// When the provider reported machine `id` running, epoch ms: its row's `running_since_ms` in the app's list. None
/// when the list has no such row or the row no such time (an app that does not send it, a machine not running).
fn running_since_ms(runner: &mut dyn Runner, id: &str) -> Option<u64> {
    let listed = step_result(&runner.cmux(&list_machines())).ok()?;
    running_since_of(&listed, id)
}

/// [`running_since_ms`] of one `cloud list-machines` answer.
pub(super) fn running_since_of(listed: &Value, id: &str) -> Option<u64> {
    listed
        .get("machines")?
        .as_array()?
        .iter()
        .find(|row| row.get("machine_id").and_then(Value::as_str) == Some(id))?
        .get("running_since_ms")?
        .as_u64()
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::running_since_of;

    /// The provider's time is the named machine's row's, and a row without one (not running yet, or an app that
    /// does not send it) has none: `running` is then left out, never guessed from `created`.
    #[test]
    fn the_provider_running_time_is_the_named_machines_rows() {
        let listed = json!({"machines": [
            {"machine_id": "vm_a", "status": "running", "running_since_ms": 1_790_000_097_700_u64},
            {"machine_id": "vm_b", "status": "provisioning"},
        ]});
        assert_eq!(running_since_of(&listed, "vm_a"), Some(1_790_000_097_700));
        assert_eq!(running_since_of(&listed, "vm_b"), None);
        assert_eq!(running_since_of(&listed, "vm_c"), None);
        assert_eq!(running_since_of(&json!({"loaded": false}), "vm_a"), None);
    }
}
