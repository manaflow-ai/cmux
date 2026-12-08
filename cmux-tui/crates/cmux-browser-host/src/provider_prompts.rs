//! Every question a browser tab of the app asks (`BrowserPrompt`: opening
//! another app, a permission, a sign-in, "Leave site?", a saved password, an
//! email's code, a macOS grant) reaches the agents as the one dialog they
//! already know: `dialog.opened`, listed by `page.dialog()`, answered by
//! `dialog.accept()` / `dialog.dismiss()` (`dialog.respond`). The app reports
//! each one of a tab an agent drives (`prompt.opened` / `prompt.closed`, with
//! the prompt's fields) and answers it on `prompt.respond`; this module is the
//! rule in between: what the agent is told, and what each answer does.
//!
//! Before (2026-12-04, Lawrence: "this dialog type needs to be sent to the
//! agent too"), only alert, confirm and prompt of a WebKit tab reached an
//! agent; every other prompt waited on the person's screen while the agent
//! that caused it could neither see nor answer it.
//!
//! Policy (an agent never makes a lasting choice for the person): an accept
//! is "this time" (Open, Allow this time), never "always for the site"; a
//! dismiss leaves every site setting as it was. A prompt that needs the
//! person (a password, a camera, microphone, screen or location, an email's
//! code, a macOS setting) can only be dismissed by an agent: its accept is
//! refused with the way out (hand the tab back, so the person sees it).

use crate::protocol::{DriverError, ErrorCode};
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};

/// The `dialogId` prefix of an app prompt (other dialog ids are the
/// engines' own: CDP's, the WebKit driver's).
pub const DIALOG_PREFIX: &str = "prompt:";

/// What the agent is told of one prompt: `dialog.opened`'s fields besides
/// the tab and the id. None for a payload without a kind.
pub fn describe(prompt: &Value, origin: &str) -> Option<Map<String, Value>> {
    let text = |key: &str| prompt.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    let site = if origin.is_empty() { "The page".to_owned() } else { origin.to_owned() };
    let kind = prompt.get("kind")?.as_str()?;
    let mut default_value = String::new();
    let (kind_name, message, accept, dismiss, blocking): (&str, String, Option<&str>, &str, bool) =
        match kind {
            "alert" => ("alert", text("message"), Some("OK"), "OK", true),
            "confirm" => ("confirm", text("message"), Some("OK"), "Cancel", true),
            "textInput" => {
                default_value = text("defaultText");
                ("prompt", text("message"), Some("OK with the text"), "Cancel", true)
            }
            "beforeUnload" => {
                let reload = prompt.get("isReload").and_then(Value::as_bool) == Some(true);
                // retry-prompt-ok: the browser's own "Leave site?" question, told to the agent, not a retry
                let (what, leave) =
                    if reload { ("Reload site?", "Reload") } else { ("Leave site?", "Leave") };
                (
                    "beforeunload",
                    format!("{what} Changes you made may not be saved."),
                    Some(leave),
                    "Cancel (the page stays)",
                    true,
                )
            }
            "openExternalApp" => {
                let app = text("app");
                let app = if app.is_empty() { "another app".to_owned() } else { app };
                (
                    "externalApp",
                    format!("{site} wants to open {app} ({}: link)", text("scheme")),
                    Some("Open, this time only"),
                    "Cancel",
                    false,
                )
            }
            "noAppForScheme" => (
                "noAppForScheme",
                format!("No app on this Mac opens {}: links", text("scheme")),
                Some("OK"),
                "OK",
                false,
            ),
            "permission" => {
                let permission = text("permission");
                let (what, person) = permission_words(&permission);
                (
                    "permission",
                    format!("{site} wants to {what}"),
                    (!person).then_some("Allow this time"),
                    "Cancel (the site setting stays)",
                    false,
                )
            }
            "credentials" => {
                let host = text("host");
                let realm = text("realm");
                let realm =
                    if realm.is_empty() { String::new() } else { format!(" (\"{realm}\")") };
                (
                    "credentials",
                    format!("{host} asks for a user name and password{realm}"),
                    None,
                    "Cancel",
                    false,
                )
            }
            "savePassword" => {
                let update = prompt.get("update").and_then(Value::as_bool) == Some(true);
                let what = if update { "Update the saved password" } else { "Save the password" };
                ("savePassword", format!("{what} for {site}?"), None, "Not Now", false)
            }
            "verificationOffer" => (
                "verification",
                format!("cmux can fill the verification code {site} emailed"),
                None,
                "Not Now",
                false,
            ),
            "systemCaptureOff" => (
                "systemCapture",
                format!("macOS keeps the {} off for cmux", capture_words(&text("capture"))),
                None,
                "Not Now",
                false,
            ),
            "screenShareSources" => (
                "screenShare",
                format!("{site} wants to share a screen or window"),
                None,
                "Don't Allow",
                false,
            ),
            "helperCaptureOff" => (
                "helperCapture",
                format!("{} may not record the screen yet", text("helper")),
                None,
                "Not Now",
                false,
            ),
            "helperLocationOff" => (
                "helperLocation",
                format!("{} cannot read this Mac's location", text("helper")),
                None,
                "Not Now",
                false,
            ),
            // A kind this host does not know yet (a newer app): the agent is
            // still told, and may only dismiss it, so the app never holds a
            // prompt nobody can see.
            _ => (
                "unknown",
                format!("{site} asks a question this cmux cannot describe yet"),
                None,
                "Cancel",
                false,
            ),
        };
    let mut fields = Map::new();
    fields.insert("type".into(), json!(kind_name));
    fields.insert("message".into(), json!(message));
    fields.insert("defaultValue".into(), json!(default_value));
    fields.insert("origin".into(), json!(origin));
    // A JavaScript dialog stops the page's script; any other prompt leaves
    // the page running, so the agent's calls go on while it waits.
    fields.insert("blocking".into(), json!(blocking));
    fields.insert("needsPerson".into(), json!(accept.is_none()));
    fields.insert("accept".into(), accept.map_or(Value::Null, |a| json!(a)));
    fields.insert("dismiss".into(), json!(dismiss));
    if kind == "permission" {
        fields.insert("permission".into(), json!(text("permission")));
    }
    Some(fields)
}

/// What a permission asks for, and whether only the person may grant it
/// (what reaches the person's camera, microphone, screen or location).
fn permission_words(permission: &str) -> (&'static str, bool) {
    match permission {
        "camera" => ("use your camera", true),
        "microphone" => ("use your microphone", true),
        "cameraAndMicrophone" => ("use your camera and microphone", true),
        "screenShare" => ("share your screen", true),
        "location" => ("know your location", true),
        "automaticDownloads" => ("download multiple files", false),
        // The clipboard can hold a password the person just copied.
        "clipboard" => ("see text and images copied to the clipboard", true),
        "notifications" => ("show notifications", false),
        // A permission this host does not know yet: the person decides.
        _ => ("use a permission", true),
    }
}

fn capture_words(capture: &str) -> &'static str {
    match capture {
        "camera" => "camera",
        "microphone" => "microphone",
        "screenRecording" => "Screen & System Audio Recording",
        _ => "capture",
    }
}

/// The app's answer (`prompt.respond`'s `response`, a `BrowserPromptResponse`)
/// to an agent's `dialog.respond {accept, promptText?}` on `prompt`, or the
/// refusal of an accept only the person may give.
pub fn answer(prompt: &Value, params: &Value) -> Result<Value, DriverError> {
    let accept = match params.get("accept") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(accept)) => *accept,
        Some(other) => {
            return Err(DriverError::invalid(format!(
                "dialog.respond: accept: expected a boolean, got {other}"
            )));
        }
    };
    let kind = prompt.get("kind").and_then(Value::as_str).unwrap_or("");
    let answer = |name: &str| Ok(json!({"kind": name}));
    if !accept {
        return match kind {
            // Its only button.
            "noAppForScheme" => answer("accept"),
            "screenShareSources" => answer("deny"),
            _ => answer("cancel"),
        };
    }
    match kind {
        "alert" | "confirm" | "beforeUnload" | "noAppForScheme" => answer("accept"),
        "textInput" => {
            let typed = match params.get("promptText") {
                None | Some(Value::Null) => None,
                Some(Value::String(text)) => Some(text.clone()),
                Some(other) => {
                    return Err(DriverError::invalid(format!(
                        "dialog.respond: promptText: expected a string, got {other}"
                    )));
                }
            };
            let text = typed
                .or_else(|| prompt.get("defaultText").and_then(Value::as_str).map(str::to_owned))
                .unwrap_or_default();
            Ok(json!({"kind": "text", "text": text}))
        }
        "openExternalApp" => answer("allowOnce"),
        "permission"
            if !permission_words(
                prompt.get("permission").and_then(Value::as_str).unwrap_or(""),
            )
            .1 =>
        {
            answer("allowOnce")
        }
        _ => Err(DriverError::new(
            ErrorCode::Forbidden,
            "dialog.respond: only the person can accept this prompt (a password, a camera, \
             microphone, screen or location, an email's code, or a macOS setting). Dismiss it, \
             or hand the tab back so the person sees it; never switch the person's window to \
             answer it.",
        )),
    }
}

/// The open prompts the app reported: `dialogId` -> (tab, the prompt's fields).
#[derive(Default)]
pub struct ProviderPrompts {
    open: Mutex<HashMap<String, (String, Value)>>,
}

impl ProviderPrompts {
    /// The app's `prompt.opened` / `prompt.closed` as the agents' event:
    /// `dialog.opened` / `dialog.closed` (None for a malformed or unknown
    /// one). Other events pass through.
    pub fn translate(&self, name: &str, payload: &Value) -> Option<(String, Value)> {
        let target = payload.get("targetId").and_then(Value::as_str)?;
        let id = payload.get("promptId").and_then(Value::as_str)?;
        let dialog_id = format!("{DIALOG_PREFIX}{id}");
        let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
        match name {
            "prompt.opened" => {
                let prompt = payload.get("prompt")?;
                let origin = payload.get("origin").and_then(Value::as_str).unwrap_or("");
                let mut fields = describe(prompt, origin)?;
                // A popup window's prompt goes to the agent that drives its
                // opener (the popup is no tab it drives): said so, and never
                // blocking, as the opener's script is not stopped.
                if payload.get("popup").and_then(Value::as_bool) == Some(true) {
                    let message = fields.get("message").and_then(Value::as_str).unwrap_or("");
                    let message = format!("In a popup window: {message}");
                    fields.insert("message".into(), json!(message));
                    fields.insert("blocking".into(), json!(false));
                    fields.insert("popup".into(), json!(true));
                }
                fields.insert("targetId".into(), json!(target));
                fields.insert("dialogId".into(), json!(dialog_id));
                open.insert(dialog_id, (target.to_owned(), prompt.clone()));
                Some(("dialog.opened".to_owned(), Value::Object(fields)))
            }
            "prompt.closed" => {
                open.remove(&dialog_id)?;
                Some((
                    "dialog.closed".to_owned(),
                    json!({"targetId": target, "dialogId": dialog_id}),
                ))
            }
            _ => None,
        }
    }

    /// The app took the answer to `dialog_id`: it is gone.
    pub fn answered(&self, dialog_id: &str) {
        self.open.lock().unwrap_or_else(PoisonError::into_inner).remove(dialog_id);
    }

    /// The tab's prompts end with it (or with the app's link).
    pub fn forget_tab(&self, target: &str) {
        self.open.lock().unwrap_or_else(PoisonError::into_inner).retain(|_, (t, _)| t != target);
    }

    /// `dialog.respond` on an app prompt: the `prompt.respond` call's
    /// params for the app, or the refusal. A gone prompt is `not_found`.
    /// The prompt stays known until the app took the answer (`answered`), so
    /// a failed call can be tried again.
    pub fn respond(&self, params: &Value) -> Result<Value, DriverError> {
        let dialog_id = params.get("dialogId").and_then(Value::as_str).unwrap_or("");
        let target = params.get("targetId").and_then(Value::as_str).unwrap_or("");
        let open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
        let Some((tab, prompt)) = open.get(dialog_id).filter(|(tab, _)| tab == target).cloned()
        else {
            return Err(DriverError::new(
                ErrorCode::NotFound,
                format!("Dialog {dialog_id} is gone"),
            ));
        };
        let response = answer(&prompt, params)?;
        Ok(json!({
            "targetId": tab,
            "promptId": dialog_id.strip_prefix(DIALOG_PREFIX).unwrap_or(dialog_id),
            "response": response,
        }))
    }
}

#[cfg(test)]
#[path = "provider_prompts_tests.rs"]
mod tests;
