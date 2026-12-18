//! The agent, model, folder and mode the person's app picked last for a new chat
//! (`_acpmux/new_chat_picks_set`, memory only), which a phone's New Agent Chat opens on
//! (`_acpmux/harnesses` `lastPicks`).

use super::*;
use cmux_json::JsonSet as _;

/// At most this many folders in the new-chat picks (the app keeps 50).
pub const MAX_PICK_FOLDERS: usize = 64;
/// At most this many per-harness picks in the new-chat picks (the app keeps 50).
pub const MAX_PICK_HARNESSES: usize = 64;

impl PersonGate {
    /// `_acpmux/new_chat_picks_set {lastAgent?, global?: {harness, model},
    /// folders?: [{folder, harness, model}], harnesses?: [{harness, model}],
    /// startedFolder?, modes?: [{harness, mode}]}`
    /// (the person only; `harnesses`: the model last picked on each harness,
    /// oldest first, so a phone's chat on a harness starts on it, cmux#74125;
    /// `startedFolder`: the folder of the chat the app last started; `modes`: the
    /// permission mode the app's next new chat on each harness starts in): replaces the
    /// app's last picks. Short identifiers and absolute folders only; a
    /// malformed entry refuses the whole set.
    pub fn set_new_chat_picks(&self, params: &Value) -> Result<Value, RpcError> {
        let bad = |what: &str| RpcError::invalid_params(format!("new chat picks: {what}"));
        let ident = |v: Option<&Value>, max: usize| {
            v.and_then(Value::as_str)
                .filter(|s| !s.is_empty() && s.len() <= max && !s.chars().any(char::is_control))
                .map(str::to_owned)
        };
        let pick = |v: &Value| -> Option<Value> {
            Some(serde_json::json!({
                "harness": ident(v.get("harness"), 128)?,
                "model": ident(v.get("model"), 256)?,
            }))
        };
        let mut out = serde_json::Map::new();
        if let Some(agent) = params.get("lastAgent").filter(|v| !v.is_null()) {
            out.insert(
                "lastAgent".into(),
                ident(Some(agent), 128).ok_or_else(|| bad("lastAgent"))?.into(),
            );
        }
        if let Some(global) = params.get("global").filter(|v| !v.is_null()) {
            out.insert("global".into(), pick(global).ok_or_else(|| bad("global"))?);
        }
        let folders = params.get("folders").and_then(Value::as_array).cloned().unwrap_or_default();
        if folders.len() > MAX_PICK_FOLDERS {
            return Err(bad(&format!("at most {MAX_PICK_FOLDERS} folders")));
        }
        let mut kept = Vec::with_capacity(folders.len());
        for f in &folders {
            let folder = ident(f.get("folder"), 4096)
                .filter(|p| p.starts_with('/'))
                .ok_or_else(|| bad("each folder is absolute"))?;
            let mut row =
                pick(f).ok_or_else(|| bad("each folder pick names a harness and a model"))?;
            row.set("folder", folder.into());
            kept.push(row);
        }
        out.insert("folders".into(), Value::Array(kept));
        let harnesses =
            params.get("harnesses").and_then(Value::as_array).cloned().unwrap_or_default();
        if harnesses.len() > MAX_PICK_HARNESSES {
            return Err(bad(&format!("at most {MAX_PICK_HARNESSES} harnesses")));
        }
        let harnesses = harnesses
            .iter()
            .map(|h| pick(h).ok_or_else(|| bad("each harness pick names a harness and a model")))
            .collect::<Result<Vec<_>, _>>()?;
        if !harnesses.is_empty() {
            out.insert("harnesses".into(), Value::Array(harnesses));
        }
        if let Some(started) = params.get("startedFolder").filter(|v| !v.is_null()) {
            let folder = ident(Some(started), 4096)
                .filter(|p| p.starts_with('/'))
                .ok_or_else(|| bad("startedFolder is absolute"))?;
            out.insert("startedFolder".into(), folder.into());
        }
        let modes = params.get("modes").and_then(Value::as_array).cloned().unwrap_or_default();
        if modes.len() > MAX_PICK_HARNESSES {
            return Err(bad(&format!("at most {MAX_PICK_HARNESSES} modes")));
        }
        let modes = modes
            .iter()
            .map(|m| {
                Some(serde_json::json!({
                    "harness": ident(m.get("harness"), 128)?,
                    "mode": ident(m.get("mode"), 128)?,
                }))
            })
            .collect::<Option<Vec<_>>>()
            .ok_or_else(|| bad("each mode names a harness and a mode"))?;
        if !modes.is_empty() {
            out.insert("modes".into(), Value::Array(modes));
        }
        let count = out.get("folders").and_then(Value::as_array).map_or(0, Vec::len);
        *self.new_chat_picks.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
            Some(Value::Object(out));
        Ok(serde_json::json!({"count": count}))
    }

    /// The new-chat picks the person's app last set.
    pub fn new_chat_picks(&self) -> Option<Value> {
        self.new_chat_picks.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }
}
