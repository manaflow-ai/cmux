//! Refusal of messages that arrive while a daemon handoff is reserved but
//! not yet acknowledged (moved out of server.rs, behavior unchanged).

use serde_json::json;

use super::responses::{send_bad_request, send_response};
use super::{
    DAEMON_SHUTDOWN_PENDING_CODE, MessageWriter, Request, ResourceError, ResourceOperation,
    Response, ResponseErrorDelivery, send_resource_response,
};

const PENDING_HANDOFF_ERROR: &str = "daemon shutdown is in progress; request was not executed";

/// The refusal of a resource request that the daemon did not run because its
/// shutdown or a handoff began: a line read after that, and a git request
/// that still waited for its place (server/git_lane.rs).
pub(super) fn not_executed(operation: ResourceOperation) -> ResourceError {
    ResourceError::new(
        "operation.failed",
        PENDING_HANDOFF_ERROR,
        json!({
            "operation": operation.wire_name(),
            "reason": "daemon_handoff_pending",
        }),
        false,
    )
}

/// Refuses one message received while a daemon handoff is reserved but not
/// yet acknowledged. Nothing is parsed into a command or dispatched.
pub(super) fn reject_message_during_pending_handoff(message: &str, writer: &MessageWriter) -> bool {
    if let Some(envelope) = cmux_tui_core::resource_router::parse_resource_line(message) {
        return match envelope.and_then(|envelope| {
            // Refused below, never dispatched: the actor is not recorded.
            cmux_tui_core::resource_router::validate_resource_envelope(envelope, cmux_tui_core::Actor::local_user())
        }) {
            Ok(request) => {
                let operation = request.envelope.operation;
                send_resource_response(
                    writer,
                    request.envelope.id,
                    operation,
                    Err(not_executed(operation)),
                )
            }
            Err(error) => {
                let response = cmux_tui_core::resource_router::malformed_resource_response(message, error);
                writer.send_control(&response).is_ok()
            }
        };
    }
    match serde_json::from_str::<Request>(message) {
        Ok(request) => {
            let is_clear_history = request.cmd.is_clear_history();
            // The stable code lets a client wait for the shutdown notice
            // that follows instead of treating the refusal as a failure.
            send_response(
                writer,
                Response {
                    id: request.id,
                    ok: false,
                    data: None,
                    error: Some(PENDING_HANDOFF_ERROR.to_string()),
                    error_code: Some(DAEMON_SHUTDOWN_PENDING_CODE.to_string()),
                    error_delivery: is_clear_history
                        .then_some(ResponseErrorDelivery::KnownNotDelivered),
                },
            )
        }
        Err(error) => send_bad_request(writer, message, &error),
    }
}
