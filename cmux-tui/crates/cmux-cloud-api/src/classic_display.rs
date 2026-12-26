//! Another display on a classic desktop VM, made by the helper classic cmux installs there
//! (`classic_display/cmux-display.py`, classic's own file, unchanged): it keeps the catalog of the VM's
//! displays and starts each one's desktop. Display N serves noVNC on port 6900 + N; display 1 is the
//! VM's own desktop.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::{Value, json};

use super::Failure;

const HELPER: &[u8] = include_bytes!("classic_display/cmux-display.py");
/// Installs the helper when it is missing or older, starts its service, and asks for one display.
const CREATE: &str = include_str!("classic_display/create.sh");

/// The refusal code of a VM that cannot add a display.
pub(crate) const UNAVAILABLE: &str = "cloud.classic.display";

/// The most displays the helper keeps on one VM.
const MAX_DISPLAYS: u64 = 16;

/// The command that makes the display of press `request`: the helper answers a repeat of it with the
/// display the first one made.
pub(crate) fn command(request: &str) -> Result<String, Failure> {
    // Only a UUID's own characters reach the VM's shell.
    let request = uuid::Uuid::parse_str(request.trim())
        .map_err(|_| Failure::Transport("the call needs a request_id, a UUID".into()))?;
    let body = CREATE
        .replace("@SOURCE@", &BASE64.encode(HELPER))
        .replace("@REQUEST@", &request.hyphenated().to_string());
    // exec runs as the VM's work user; an older backend still runs it as root, and only root may `runuser`.
    Ok(format!(
        "as_work_user=; [ \"$(id -u)\" = 0 ] && as_work_user=\"runuser -u cmux --\"; \
         $as_work_user env HOME=/home/cmux USER=cmux /bin/bash -c '{body}'"
    ))
}

/// `{created, displays}` of an exec's answer, or the refusal of a VM whose image has no display helper.
pub(crate) fn made(answer: &Value) -> Result<Value, Failure> {
    let refused = || {
        Failure::http(
            409,
            Some(UNAVAILABLE.into()),
            Some("This machine could not start another display.".into()),
        )
    };
    let stdout = answer.get("stdout").and_then(Value::as_str).unwrap_or_default();
    let catalog: Value = serde_json::from_str(stdout.trim()).map_err(|_| refused())?;
    let number = |id: &str| {
        let number: u64 = id.strip_prefix("display:")?.parse().ok()?;
        (1..=MAX_DISPLAYS).contains(&number).then_some(number)
    };
    let created = catalog.get("created").and_then(Value::as_str).and_then(number);
    let (Some(0), None, Some(created)) =
        (answer.get("exitCode").and_then(Value::as_i64), catalog.get("error"), created)
    else {
        return Err(refused());
    };
    let displays: Vec<u64> = catalog
        .get("displays")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|display| number(display.get("id")?.as_str()?))
        .collect();
    Ok(json!({ "created": created, "displays": displays }))
}
