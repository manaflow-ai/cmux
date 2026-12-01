//! The hidden runner of a daemon-owned workflow (`cmux workflow` runs). The daemon that owned
//! workflow runs, their journal and the runner's launch proof was the retired agent daemon; its
//! replacement does not carry workflow runs yet, so the runner says so and exits.

use super::GlobalArgs;

/// What a workflow call answers while no daemon owns workflow runs.
pub(super) const UNAVAILABLE: &str = "workflow runs are unavailable in this build";

/// Called only by the hidden daemon launch command.
pub(super) fn run(_global: GlobalArgs, _run_id: String, _generation: u64) -> i32 {
    eprintln!("cmux workflow: {UNAVAILABLE}");
    1
}
