//! The displays of a classic desktop VM, listed and made by the helper classic cmux installs there
//! (`classic_display/cmux-display.py`, classic's own file, unchanged): it keeps the catalog of the VM's
//! displays and starts each one's desktop. Display N serves noVNC on port 6900 + N; display 1 is the
//! VM's own desktop. The helper also keeps one spare desktop warm for the next create; it is no
//! display until then, so only the helper's own list says what the VM has.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::{Value, json};

use super::Failure;

#[cfg(all(test, unix))]
mod tests;

const HELPER: &[u8] = include_bytes!("classic_display/cmux-display.py");
/// Asks the VM's helper for one thing, after installing and starting it when none answers.
const RUN: &str = include_str!("classic_display/run.sh");

/// The refusal code of a VM that cannot add a display.
pub(crate) const UNAVAILABLE: &str = "cloud.classic.display";

/// The most displays the helper keeps on one VM.
const MAX_DISPLAYS: u64 = 16;

/// The command that makes the display of press `request`: the helper answers a repeat of it with the
/// display the first one made.
pub(crate) fn create(request: &str) -> Result<String, Failure> {
    // Only a UUID's own characters reach the VM's shell.
    let request = uuid::Uuid::parse_str(request.trim())
        .map_err(|_| Failure::Transport("the call needs a request_id, a UUID".into()))?;
    Ok(run(&format!("create --request-id {}", request.hyphenated())))
}

/// The command that lists the VM's displays.
pub(crate) fn list() -> String {
    run("list")
}

fn run(action: &str) -> String {
    let body = RUN.replace("@SOURCE@", &BASE64.encode(HELPER)).replace("@ACTION@", action);
    // exec runs as the VM's work user; an older backend still runs it as root, and only root may `runuser`.
    format!(
        "as_work_user=; [ \"$(id -u)\" = 0 ] && as_work_user=\"runuser -u cmux --\"; \
         $as_work_user env HOME=/home/cmux USER=cmux /bin/bash -c '{body}'"
    )
}

/// `{created, displays}` of a create's answer, or the refusal of a VM whose image has no display helper.
pub(crate) fn made(answer: &Value) -> Result<Value, Failure> {
    let refused = || refused("This machine could not start another display.");
    let catalog = catalog(answer).ok_or_else(refused)?;
    let created = catalog.get("created").and_then(Value::as_str).and_then(number);
    let created = created.ok_or_else(refused)?;
    Ok(json!({ "created": created, "displays": numbers(&catalog) }))
}

/// `{displays}` of a list's answer, or the same refusal.
pub(crate) fn listed(answer: &Value) -> Result<Value, Failure> {
    let catalog = catalog(answer).ok_or_else(|| refused("This machine has no displays."))?;
    Ok(json!({ "displays": numbers(&catalog) }))
}

fn refused(message: &str) -> Failure {
    Failure::http(409, Some(UNAVAILABLE.into()), Some(message.into()))
}

/// The helper's catalog in an exec's answer; none when the command or the helper failed.
fn catalog(answer: &Value) -> Option<Value> {
    if answer.get("exitCode")?.as_i64()? != 0 {
        return None;
    }
    let catalog: Value = serde_json::from_str(answer.get("stdout")?.as_str()?.trim()).ok()?;
    catalog.get("error").is_none().then_some(catalog)
}

fn numbers(catalog: &Value) -> Vec<u64> {
    let displays = catalog.get("displays").and_then(Value::as_array).into_iter().flatten();
    displays.filter_map(|display| number(display.get("id")?.as_str()?)).collect()
}

/// N of `display:N`.
fn number(id: &str) -> Option<u64> {
    let number: u64 = id.strip_prefix("display:")?.parse().ok()?;
    (1..=MAX_DISPLAYS).contains(&number).then_some(number)
}
