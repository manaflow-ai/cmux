use std::path::Path;

use super::{CallError, Failed};

/// What acpmux's refusal of a bundle file a guarded move does not take says.
pub(super) const UNTAKEN_FILE: &str = "is not a file a guarded move takes";
const RULE_REFUSALS: [&str; 2] = ["transfer.harness:", "transfer.schema:"];

pub(super) fn target_failed(error: CallError, to: &Path) -> Failed {
    judged_by_age(Failed::call("target", &error).with_step("receive"), || {
        super::super::machine_gate::older(to)
    })
}

pub(super) fn judged_by_age(failed: Failed, older: impl FnOnce() -> bool) -> Failed {
    let ruled = RULE_REFUSALS.iter().any(|code| failed.error.contains(code));
    if failed.code == super::super::machine_gate::OUTDATED || !ruled || !older() {
        return failed;
    }
    let mut failed = Failed::new(
        super::super::machine_gate::OUTDATED,
        format!(
            "the machine runs an older cmux-tui that refused this chat ({}); update it",
            failed.error
        ),
    );
    failed.side = Some("target");
    failed
}
