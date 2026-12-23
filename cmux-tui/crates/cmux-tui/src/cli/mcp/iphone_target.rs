//! Which phone an `ip_*` tool acts on. iPhone Use drives real iPhones connected to this Mac
//! (`dev:<udid>`) only, never a simulator: Computer Use (`cu_*`) drives simulators. So the
//! server, not the app's default, picks the phone: without `phone` the only connected iPhone,
//! never a booted simulator (2026-12-11: an agent asked to "use iPhone Use" drove a simulator),
//! and a simulator's id or name is refused in one sentence.

use serde_json::{Map, Value, json};

use super::iphone_screen::parsed;
use super::iphone_tools::{LIST_PHONES, STATUS, find};
use super::{Backend, Server, envelope, tool_error};

/// What a phone id names: `Some(true)` a real iPhone (`dev:`), `Some(false)` any other phone
/// (a simulator `sim:`, an emulator `avd:`, a VM `vm:`, an Android phone `adb:`); `None` for
/// text that is no id (a name).
fn is_iphone(text: &str) -> Option<bool> {
    let (kind, raw) = text.split_once(':')?;
    if raw.is_empty() || !matches!(kind, "dev" | "sim" | "adb" | "avd" | "vm") {
        return None;
    }
    Some(kind == "dev")
}

/// Whether a `phone list` row is a connected real iPhone: what `ip_list_phones` lists.
pub(super) fn connected_iphone(device: &Value) -> bool {
    device["id"].as_str().and_then(is_iphone) == Some(true) && device["ready"] != false
}

/// A refusal before anything ran.
fn refused(code: &str, message: String) -> Value {
    tool_error(envelope(
        json!({"code": code, "message": message, "retryable": false, "details": {}}),
        "not_run",
        None,
    ))
}

/// `id` names a phone that is no real iPhone.
fn not_an_iphone(id: &str) -> Value {
    if id.starts_with("adb:") {
        return refused("ip.not_iphone", format!("{id} is an Android phone, not an iPhone."));
    }
    refused(
        "ip.simulator",
        format!(
            "{id} is a simulator, not a real iPhone: drive simulators with Computer Use (cu_* tools)."
        ),
    )
}

impl<B: Backend> Server<B> {
    /// Every phone the app lists, simulators too.
    fn listed_phones(&self) -> Result<Vec<Value>, Value> {
        let Some(list) = find(LIST_PHONES) else { return Ok(Vec::new()) };
        let mut result = self.ip_run(list, Map::new())?;
        parsed(&mut result, "devices");
        Ok(result["devices"].as_array().cloned().unwrap_or_default())
    }

    /// The real iPhone a call acts on: the one `named` (an id or a name), else the only one
    /// connected (with several, the app's own default when it is one of them).
    pub(super) fn ip_target(&self, named: Option<&str>) -> Result<String, Value> {
        if let Some(text) = named {
            return match is_iphone(text) {
                Some(true) => Ok(text.to_owned()),
                Some(false) => Err(not_an_iphone(text)),
                // A name: the phone it names, checked the same way; an unknown name goes to the
                // app, which says so.
                None => {
                    let phones = self.listed_phones().unwrap_or_default();
                    let id = phones.iter().find_map(|phone| {
                        let name = phone["name"].as_str()?;
                        name.eq_ignore_ascii_case(text).then(|| phone["id"].as_str())?
                    });
                    match id {
                        Some(id) if is_iphone(id) != Some(true) => Err(not_an_iphone(id)),
                        Some(id) => Ok(id.to_owned()),
                        None => Ok(text.to_owned()),
                    }
                }
            };
        }
        let phones = self.listed_phones()?;
        let connected: Vec<&Value> = phones.iter().filter(|p| connected_iphone(p)).collect();
        let ids: Vec<&str> = connected.iter().filter_map(|p| p["id"].as_str()).collect();
        match ids.as_slice() {
            [] => Err(refused(
                "ip.no_iphone",
                "No iPhone is connected to this Mac; simulators are driven with Computer Use \
                 (cu_* tools)."
                    .into(),
            )),
            [only] => Ok((*only).to_owned()),
            several => {
                // The app's default (the phone it is recording) when it is one of them.
                let shown = find(STATUS)
                    .and_then(|status| self.ip_run(status, Map::new()).ok())
                    .and_then(|status| status["device"].as_str().map(str::to_owned));
                if let Some(shown) = shown.filter(|id| several.contains(&id.as_str())) {
                    return Ok(shown);
                }
                let names: Vec<String> = connected
                    .iter()
                    .map(|p| {
                        let name = p["name"].as_str().unwrap_or("iPhone");
                        format!("{name} ({})", p["id"].as_str().unwrap_or_default())
                    })
                    .collect();
                Err(refused(
                    "ip.which_iphone",
                    format!(
                        "Several iPhones are connected: {}. Pass one as phone.",
                        names.join(", ")
                    ),
                ))
            }
        }
    }
}
