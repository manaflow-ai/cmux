//! Workflow runner bridge (stubbed after acpmux workflow journal removal).

use super::*;

const ACTIVITY_METHOD: &str = "_acpmux/workflow_activity";

/// Installed only around one host-generated call.
pub(super) struct Internal {
    params: Value,
    wait: bool,
}

pub(super) fn internal_call(backend: &impl Backend, operation: Internal) -> Value {
    match backend.acpmux(
        ACTIVITY_METHOD,
        operation.params,
        if operation.wait { Duration::from_secs(24 * 3600) } else { Duration::from_secs(60) },
        None,
        !operation.wait,
    ) {
        Ok(value) => json!({"isError":false,"content":[],"structuredContent":value}),
        Err(error) => failure_result(error),
    }
}

pub(super) fn run(_global: GlobalArgs, _run_id: String, _generation: u64) -> i32 {
    eprintln!("cmux workflow: workflow runner is not available in this build");
    1
}
