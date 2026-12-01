//! The `chief_engine` area: the decisions around the Chief's engine, its turn controls and its move that
//! the Swift engine files used to hold. Each op is stateless; the sockets, the daemon calls, the tasks and
//! the AppKit views stay in Swift.
//!
//! - [`registry`]: the Chief registry actions' id and value checks (`HomeChiefRegistryActions.swift`), the
//!   owner's process environment (`ChiefConversationOwner.swift`) and the brain's answer to an
//!   `engine set computer` line (`HomeChiefEngineSource.swift`).
//! - [`turn`]: the transcript's stop and continue state (`HomeChiefTurnActions.swift`) and the answers of
//!   Start now and Restart (`HomeChiefTurnControl.swift`).
//! - [`teleport`]: a move's step decisions and a command's text (`ChiefTeleportRunner.swift`), and what a
//!   read of the home's marker changes (`ChiefTeleportModel.swift`).

pub mod registry;
pub mod teleport;
pub mod turn;

use crate::ops::OpError;
use serde_json::Value;

/// This area's op names (without the `chief_engine.` prefix).
pub const OPS: &[&str] = &[
    "registryId",
    "registryModel",
    "registryEffort",
    "ownerEnvironment",
    "computerRoute",
    "computerReply",
    "turnUpdate",
    "turnStopOutcome",
    "turnContinueOutcome",
    "turnStartNow",
    "turnRestart",
    "teleportOutputText",
    "teleportDryRun",
    "teleportSummary",
    "teleportRefresh",
];

pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    let request =
        if request.is_null() { Value::Object(Default::default()) } else { request.clone() };
    match name {
        "registryId" | "registryModel" | "registryEffort" | "ownerEnvironment"
        | "computerRoute" | "computerReply" => registry::call(name, &request),
        "turnUpdate"
        | "turnStopOutcome"
        | "turnContinueOutcome"
        | "turnStartNow"
        | "turnRestart" => turn::call(name, &request),
        "teleportOutputText" | "teleportDryRun" | "teleportSummary" | "teleportRefresh" => {
            teleport::call(name, &request)
        }
        _ => Err(OpError::Unknown),
    }
}
