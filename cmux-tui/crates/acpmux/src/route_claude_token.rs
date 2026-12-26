//! Validation and replacement guards for `RouteKind::ClaudeToken` routes.

use super::{RouteError, RouteFile, RouteKind};

pub(super) const NOTES: &str =
    "claude setup-token: serves Claude chats on this Mac and Cloud machines' Claude agents";

pub(super) fn validate(file: &RouteFile) -> Result<(), RouteError> {
    if file.kind != RouteKind::ClaudeToken {
        return Ok(());
    }
    if file.secret.is_none() || file.families.as_slice() != ["claude"] {
        return Err(RouteError::BadParams(
            "a claude-token route serves claude and needs secret (keychain:ITEM)".into(),
        ));
    }
    if file.health_url.is_some()
        || file.anthropic_base_url.is_some()
        || file.openai_base_url.is_some()
        || !file.headers.is_empty()
        || file.auth.is_some()
    {
        return Err(RouteError::BadParams(
            "a claude-token route does not accept custom URLs, headers or auth".into(),
        ));
    }
    Ok(())
}

pub(super) fn allow_replace(previous: &RouteFile, next: &RouteFile) -> Result<(), RouteError> {
    if previous.kind == RouteKind::ClaudeToken && next.kind != RouteKind::ClaudeToken {
        return Err(RouteError::BadParams("sign in with Claude Code on this machine".into()));
    }
    Ok(())
}
