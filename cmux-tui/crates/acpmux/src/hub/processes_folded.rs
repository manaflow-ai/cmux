//! Part of `processes.rs`: the records `Hub::read_processes` folds, cut to what its fold reads.

use super::*;

/// Whether a record of `dir` and `kind` is one `Hub::read_processes` folds: each kind is in
/// `INDEXED_KINDS`, so the read takes the log's copies where they are good.
pub(super) fn folds_process(dir: &[u8], kind: &[u8]) -> bool {
    matches!(
        (dir, kind),
        (b"in", b"background_task_update")
            | (b"mux", b"process_update" | b"stopped" | b"exited" | b"host_started")
    )
}

/// A record `Hub::read_processes` folds, cut to what its fold reads.
pub(super) enum Folded {
    /// A `background_task_update`: the params `ProcessTable::fold` reads, no more.
    Task { at: u64, params: Value },
    /// A `process_update`'s process: `None` when it reads as none, whose seq still counts.
    Update(Option<Box<Process>>),
    /// A harness that stopped or exited, or a new one.
    Harness { at: u64 },
}

impl Folded {
    /// The record's seq and what is folded of it; `None` for a record nothing folds.
    pub(super) fn of(mut e: EventRecord) -> Option<(u64, Self)> {
        let f = match (e.dir.as_str(), e.kind.as_str()) {
            ("in", "background_task_update") => {
                Self::Task { at: e.at, params: task_params(e.msg.get_mut("params")) }
            }
            ("mux", "process_update") => {
                let process = e.msg.get_mut("process").map_or(Value::Null, Value::take);
                Self::Update(serde_json::from_value(process).ok().map(Box::new))
            }
            ("mux", "stopped" | "exited" | "host_started") => Self::Harness { at: e.at },
            _ => return None,
        };
        Some((e.seq, f))
    }
}

/// The fields of a `background_task_update`'s params `ProcessTable::fold` reads.
fn task_params(params: Option<&mut Value>) -> Value {
    const UPDATE: [&str; 12] = [
        "toolCallId",
        "state",
        "taskId",
        "command",
        "description",
        "workflowAgentId",
        "origin",
        "reason",
        "summary",
        "exitCode",
        "startedAt",
        "stoppable",
    ];
    let Some(params) = params else { return Value::Null };
    let mut out = serde_json::Map::new();
    if let Some(update) = params.get_mut("update").and_then(Value::as_object_mut) {
        let kept: serde_json::Map<String, Value> =
            UPDATE.iter().filter_map(|&k| Some((k.to_owned(), update.remove(k)?))).collect();
        out.insert("update".into(), Value::Object(kept));
    }
    if let Some(acpmux) = params.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        let kept: serde_json::Map<String, Value> = ["endedBy", "subagent"]
            .iter()
            .filter_map(|&k| Some((k.to_owned(), acpmux.remove(k)?)))
            .collect();
        out.insert("_meta".into(), json!({ "acpmux": kept }));
    }
    Value::Object(out)
}
