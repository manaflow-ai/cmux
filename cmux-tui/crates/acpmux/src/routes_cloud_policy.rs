//! Cloud consent policy persistence for saved route files (`routes.rs`).

use super::{
    CLOUD_POLICY_PREFIX, LOCAL_KEY_NOTES_PREFIX, LOCAL_KEY_PLACEHOLDER, RouteError, RouteFile,
    RouteKind,
};

pub(super) fn keeps_instance_in_notes(kind: RouteKind) -> bool {
    matches!(kind, RouteKind::DirectApiKey | RouteKind::ClaudeToken | RouteKind::ChatgptPlan)
}

pub(super) fn local_key_reference(file: &RouteFile) -> Option<&str> {
    if file.kind == RouteKind::DirectApiKey
        && file.cloud_enabled == Some(false)
        && file.provider() != "openrouter"
    {
        return file.secret.as_deref().filter(|reference| *reference != LOCAL_KEY_PLACEHOLDER);
    }
    None
}

// Older writers preserve notes when they rewrite a route's name or enabled state.
pub(super) fn credential_notes(file: &RouteFile, instance: &str) -> Result<String, RouteError> {
    let notes = file.notes.as_deref().unwrap_or("");
    if file.kind != RouteKind::DirectApiKey {
        if file.cloud_enabled == Some(false) {
            let body = format!("{CLOUD_POLICY_PREFIX}false\n{notes}");
            return Ok(crate::agent_credentials::with_stored_instance(&body, instance));
        }
        return Ok(crate::agent_credentials::with_stored_instance(notes, instance));
    }
    let enabled = match file.cloud_enabled {
        Some(true) => "true",
        Some(false) => "false",
        None => "default",
    };
    let mut text = format!("{CLOUD_POLICY_PREFIX}{enabled} {}\n", file.provider());
    if let Some(reference) = local_key_reference(file) {
        let encoded = serde_json::to_string(reference)
            .map_err(|_| RouteError::Failed("could not write local key reference".into()))?;
        text.push_str(LOCAL_KEY_NOTES_PREFIX);
        text.push_str(&encoded);
        text.push('\n');
    }
    text.push_str(notes);
    Ok(crate::agent_credentials::with_stored_instance(&text, instance))
}

pub(super) fn parse_subscription_notes(file: &mut RouteFile) {
    if matches!(file.kind, RouteKind::ClaudeToken | RouteKind::ChatgptPlan)
        && let Some(notes) = &file.notes
        && let Some(instance) = crate::agent_credentials::stored_instance(notes)
        && let Some((_, mut notes)) = notes.split_once('\n')
    {
        file.credential_instance = Some(instance);
        if let Some(rest) =
            notes.strip_prefix(CLOUD_POLICY_PREFIX).and_then(|s| s.strip_prefix("false\n"))
        {
            file.cloud_enabled = Some(false);
            notes = rest;
        }
        file.notes = (!notes.is_empty()).then(|| notes.to_owned());
    }
}

pub(super) fn prepend_header_policy(file: &RouteFile, text: String) -> String {
    if file.cloud_enabled == Some(false) {
        format!("{CLOUD_POLICY_PREFIX}false\n{text}")
    } else {
        text
    }
}
