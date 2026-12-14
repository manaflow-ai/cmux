//! Recovery receipts for mutations whose result has not been confirmed.

use serde_json::{Value, json};

use crate::cli::OutputMode;

/// Reports a mutation's idempotency key once when the command fails after
/// its request was sent, so `--idempotency-key` can retry it safely
/// (plans/cmux-next/state-ownership.md, section 4).
pub(in crate::cli) struct KeyReport {
    key: Option<String>,
    done: std::cell::Cell<bool>,
}

impl KeyReport {
    pub(in crate::cli) fn new(key: Option<&str>) -> Self {
        Self { key: key.map(str::to_owned), done: std::cell::Cell::new(false) }
    }

    /// Nothing to retry: the mutation succeeded, or the app never ran it.
    pub(in crate::cli) fn succeeded(&self) {
        self.done.set(true);
    }

    /// Adds `details.idempotency_key` to an error the command prints in a
    /// JSON mode. Human modes print the note after the message instead.
    pub(in crate::cli) fn annotate(&self, error: &mut Value, output: OutputMode) {
        let Some(key) = self.key.as_deref() else { return };
        if !matches!(output, OutputMode::Json | OutputMode::JsonLines) || !error.is_object() {
            return;
        }
        let details = &mut error["details"];
        if !details.is_object() {
            *details = json!({});
        }
        details
            .as_object_mut()
            .expect("details is an object")
            .entry("idempotency_key")
            .or_insert(Value::String(key.to_owned()));
        self.done.set(true);
    }

    /// Print the primary failure and retain it in the existing recovery receipt.
    /// Keep the two-record contract: consumers already read the final receipt.
    pub(in crate::cli) fn report_failure(&self, output: OutputMode, error: &Value) -> i32 {
        let code = super::print_local_error(error, output, 3);
        self.finish_with_cause(output, Some(error));
        code
    }

    /// Prints the key unless an annotated error or a success already did.
    pub(in crate::cli) fn finish(&self, output: OutputMode) {
        self.finish_with_cause(output, None);
    }

    fn finish_with_cause(&self, output: OutputMode, cause: Option<&Value>) {
        let Some(key) = self.key.as_deref() else { return };
        if self.done.replace(true) {
            return;
        }
        let note =
            crate::localization::catalog().local_server.mutation_key_note.replace("{key}", key);
        match output {
            OutputMode::Json | OutputMode::JsonLines => {
                let details = match cause {
                    Some(cause) => {
                        let cause = if crate::cli::vm_words::active() {
                            crate::cli::vm_words::respell_value(cause)
                        } else {
                            cause.clone()
                        };
                        json!({"idempotency_key": key, "cause": super::json_error_envelope(&cause)})
                    }
                    None => json!({"idempotency_key": key}),
                };
                let error = json!({
                    "code": "mutation.outcome_unknown",
                    "message": note,
                    "details": details,
                    "retryable": true,
                });
                super::write_stderr_json_line(&error);
            }
            OutputMode::Quiet | OutputMode::Human => eprintln!("{note}"),
        }
    }
}
