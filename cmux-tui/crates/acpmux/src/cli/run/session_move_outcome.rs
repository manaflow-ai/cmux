//! State accumulated by one move and recorded in its receipt.
use super::*;

pub(super) struct Outcome {
    pub(super) session: String,
    pub(super) name: String,
    pub(super) host: Option<String>,
    pub(super) cwd: Option<String>,
    pub(super) moved: bool,
    /// The chat's id on the target, once moved.
    pub(super) there: Option<String>,
    /// The key this machine uses to list the moved chat on its target.
    pub(super) arrival_key: Option<String>,
    /// Once moved: whether this machine listed the chat reachable on the target when the move
    /// ended (`await_arrival`); a send to it then goes through at once.
    pub(super) reachable: Option<bool>,
    /// With `resume_there`: whether a held queue ran there, or why it did not (the chat moved).
    pub(super) resumed: Result<bool, String>,
    /// With `--carry-changes`: what was carried (`Carry::record`).
    pub(super) carried: Option<Value>,
    pub(super) receipt: Option<Value>,
    pub(super) data_bytes: Option<(u64, u64)>,
    pub(super) data_paths: Vec<String>,
    pub(super) readback: Option<Value>,
    pub(super) source_retained: bool,
    pub(super) error: Option<String>,
    pub(super) error_code: Option<&'static str>,
    pub(super) preflight: preflight::Preflight,
    /// What the move interrupts, as the chat's daemon answered (`session_move_interrupts.rs`);
    /// None from a daemon older than the question.
    pub(super) interrupts: Option<Value>,
    /// The recorded env names a start on the target would lack (`target_ask`, RFD 0181 B7).
    pub(super) env_lacking: Vec<String>,
    /// Where the move spent its time (`session_move_stages.rs`).
    pub(super) stages: stages::Stages,
}

impl Outcome {
    /// The chat `key` before any step ran: not moved, no error yet.
    pub(super) fn new(key: &str) -> Self {
        Outcome {
            session: key.to_owned(),
            name: key.to_owned(),
            host: None,
            cwd: None,
            moved: false,
            there: None,
            arrival_key: None,
            reachable: None,
            resumed: Ok(false),
            carried: None,
            receipt: None,
            data_bytes: None,
            data_paths: Vec::new(),
            readback: None,
            source_retained: true,
            error: None,
            error_code: None,
            preflight: preflight::Preflight::default(),
            interrupts: None,
            env_lacking: Vec::new(),
            stages: stages::Stages::default(),
        }
    }
}
