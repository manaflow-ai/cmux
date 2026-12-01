//! Pi (`pi-acp`, which runs `pi --mode rpc`). Its sign-in is `/login` in its own TUI, which writes
//! `<PI_CODING_AGENT_DIR or ~/.pi/agent>/auth.json` (`core/auth-storage.ts`); it has no terminal
//! login command, so cmux never runs one. cmux reads that file (signed in, a re-login since a
//! failed turn) and removes it on sign-out (`machine_sign_out.rs`).

use serde_json::Value;

/// The file under the store that holds every provider's sign-in.
pub(super) const CREDENTIAL: &str = "auth.json";

/// Pi's `auth.json` holds one object per provider (`{"type": "api_key" | "oauth", ...}`), as
/// `harness_health::agent_files` counts them; an empty object is signed out.
pub(super) fn signed_in(auth: &Value) -> bool {
    auth.as_object().is_some_and(|o| o.values().any(Value::is_object))
}
