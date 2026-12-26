//! Particle inference turned off by an administrator (`DisabledFeatures` naming
//! `particleInference`), on top of its release gate.
//!
//! The app reads the policy and pushes `particleInference: false` with each
//! `_acpmux/chat_settings`. acpmux refuses what would run Particle's inference: an agent start
//! (`Hub::spawn_profile_read`, which every launch and the session pool go through), a model switch
//! (`Hub::set_model`) and a prompt of a chat that already runs on it (`Hub::run_prompt`). Kept in
//! memory and in `start-mode.json` (`hub/start_mode_state.rs`), so it holds across a daemon restart
//! before the app pushes again. A turn already running ends by itself.

use std::sync::atomic::{AtomicBool, Ordering};

use serde_json::Value;

use crate::byo_endpoint::{is_particle_model, runs_particle};
use crate::config::HarnessProfile;
use crate::rpc::RpcError;

static OFF: AtomicBool = AtomicBool::new(false);

/// Records what the app pushed.
pub(crate) fn set(off: bool) {
    OFF.store(off, Ordering::Release);
}

/// Whether the policy turns Particle inference off now.
pub(crate) fn off() -> bool {
    OFF.load(Ordering::Acquire)
}

/// The `particleInference` of a `_acpmux/chat_settings` push, as "off". No key (an older app),
/// `null` or `true` leaves it on. Anything else is an error: an unreadable value never reads as on.
pub(crate) fn from_params(params: &Value) -> Result<bool, String> {
    match params.get("particleInference") {
        None | Some(Value::Null) => Ok(false),
        Some(Value::Bool(allowed)) => Ok(!allowed),
        Some(_) => Err("particleInference must be true or false".into()),
    }
}

/// The refusal of `harness` running `model` (`None`: its default) while the policy is on.
pub(crate) fn check(
    harness: &str,
    profile: &HarnessProfile,
    model: Option<&str>,
) -> Result<(), RpcError> {
    refuse(off() && runs_particle(harness, profile, model))
}

/// The refusal of a switch to `model` while the policy is on.
pub(crate) fn check_model(model: &str) -> Result<(), RpcError> {
    refuse(off() && is_particle_model(model))
}

fn refuse(refused: bool) -> Result<(), RpcError> {
    if !refused {
        return Ok(());
    }
    Err(RpcError::invalid_params("Particle models are turned off by your organization")
        .with_data(serde_json::json!({"reason": "policy.particleInference"})))
}
