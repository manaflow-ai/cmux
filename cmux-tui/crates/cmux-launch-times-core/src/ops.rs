//! The JSON ops of the C ABI (`cmux_launch_times_call`): one op name and
//! one request object in, one reply object out. A `launch` is
//! `{marks, started_at, version, build, commit?, prewarmed, prewarm_reason?,
//! workspaces?, binders}` ([`crate::Launch`]); `started_at` is seconds since 1970.
//!
//! - `constants` `{}` -> `{file_name, capacity, max_bytes, binder_count,
//!   front_mark, prior_chat_marks, phase_marks}`.
//! - `stages.table` `{}` -> `{stages: [{stage, marks}]}`, in launch order.
//! - `stages.spans` `{marks}` -> `{spans: {stage: ms}}`.
//! - `prior_chat.times` `{marks}` -> `{shown, live}`, or `{}` without every
//!   prior-chat mark.
//! - `record.make` `{launch}` -> `{record}`: the row (before the file's
//!   `first_launch_of_build` and `launch_kind`).
//! - `file.append` `{path, launch, rewriting_last?, capacity?}` -> `{line}`,
//!   or `{error}` when the file could not be written.
//! - `file.records` `{path}` -> `{records: [row]}`, oldest first.
//! - `file.lines` `{path}` -> `{lines: [string]}`, oldest first.

use crate::{
    BINDER_COUNT, CAPACITY, FILE_NAME, FRONT_MARK, Launch, MAX_BYTES, Marks, PHASE_MARKS,
    PRIOR_CHAT_MARKS, Record, STAGES, append, lines, prior_chat_times, records, stage_spans,
};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use std::path::PathBuf;

/// Why an op gave no reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpError {
    /// The op is not one of these.
    Unknown,
    /// The request is not the object the op takes.
    Invalid,
}

fn de<T: DeserializeOwned>(request: &Value) -> Result<T, OpError> {
    serde_json::from_value(request.clone()).map_err(|_| OpError::Invalid)
}

#[derive(Deserialize)]
struct WithMarks {
    #[serde(default)]
    marks: Marks,
}

#[derive(Deserialize)]
struct Make {
    launch: Launch,
}

#[derive(Deserialize)]
struct Append {
    path: PathBuf,
    launch: Launch,
    #[serde(default)]
    rewriting_last: bool,
    #[serde(default)]
    capacity: Option<usize>,
}

#[derive(Deserialize)]
struct File {
    path: PathBuf,
}

/// Runs one op.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "constants" => Ok(json!({
            "file_name": FILE_NAME,
            "capacity": CAPACITY,
            "max_bytes": MAX_BYTES,
            "binder_count": BINDER_COUNT,
            "front_mark": FRONT_MARK,
            "prior_chat_marks": PRIOR_CHAT_MARKS,
            "phase_marks": PHASE_MARKS,
        })),
        "stages.table" => {
            let stages: Vec<Value> = STAGES
                .iter()
                .map(|(stage, marks)| json!({"stage": stage, "marks": marks}))
                .collect();
            Ok(json!({ "stages": stages }))
        }
        "stages.spans" => {
            let r: WithMarks = de(request)?;
            Ok(json!({ "spans": stage_spans(&r.marks) }))
        }
        "prior_chat.times" => {
            let r: WithMarks = de(request)?;
            Ok(prior_chat_times(&r.marks)
                .map_or_else(|| json!({}), |(shown, live)| json!({"shown": shown, "live": live})))
        }
        "record.make" => {
            let r: Make = de(request)?;
            let record = serde_json::from_str::<Value>(&Record::from_launch(&r.launch).line())
                .map_err(|_| OpError::Invalid)?;
            Ok(json!({ "record": record }))
        }
        "file.append" => {
            let r: Append = de(request)?;
            let record = Record::from_launch(&r.launch);
            let capacity = r.capacity.unwrap_or(CAPACITY);
            Ok(match append(&r.path, record, r.rewriting_last, capacity) {
                Ok(line) => json!({ "line": line }),
                Err(error) => json!({ "error": error.to_string() }),
            })
        }
        "file.records" => {
            let r: File = de(request)?;
            Ok(json!({ "records": records(&r.path) }))
        }
        "file.lines" => {
            let r: File = de(request)?;
            Ok(json!({ "lines": lines(&r.path) }))
        }
        _ => Err(OpError::Unknown),
    }
}
