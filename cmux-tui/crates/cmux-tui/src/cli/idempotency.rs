//! A global `--idempotency-key`: checked, then moved onto the one daemon mutation a command
//! sends (moved out of `cli.rs`, unchanged, to keep that file under its line budget).

use super::{CommandPlan, UsageError};

pub(super) fn idempotency_key(value: &str) -> Result<String, UsageError> {
    cmux_tui_core::resource::validate_idempotency_key(value)
        .map_err(|error| UsageError::new(error.message))?;
    Ok(value.to_owned())
}

/// Moves a global `--idempotency-key` onto the one daemon mutation the
/// command sends. Anything else has no key to reuse.
pub(super) fn apply_idempotency_key(
    plan: &mut CommandPlan,
    key: Option<&str>,
) -> Result<(), UsageError> {
    let Some(key) = key else { return Ok(()) };
    match plan {
        CommandPlan::Protocol(request)
            if request.operation.class() == cmux_tui_core::resource::OperationClass::Mutation =>
        {
            request.idempotency_key = Some(key.to_owned());
            Ok(())
        }
        CommandPlan::AgentMessage(message) => {
            message.idempotency_key = Some(key.to_owned());
            Ok(())
        }
        _ => Err(UsageError::new("--idempotency-key is accepted only for mutations")),
    }
}
