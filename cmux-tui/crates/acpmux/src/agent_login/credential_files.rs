//! Which files a harness's sign-in writes, so a newer one than a failed turn reads as a
//! sign-in since that turn (`hub/session_auth.rs`).

use super::Agent;

/// The files under `store` a sign-in of `agent` writes (its own login or a key), as
/// [`super::signed_in_at`] reads them: a newer one than a failed turn is a sign-in since that
/// turn (`hub/session_auth.rs`), whether cmux or the harness's own login in a terminal wrote it.
pub fn credential_files(agent: Agent) -> &'static [&'static str] {
    match agent {
        Agent::Claude => &[".credentials.json"],
        Agent::Codex => &["auth.json"],
        // An Antigravity chat signs in as the `gemini` family (one `.gemini` folder): `agy`'s
        // own login writes its token files there.
        Agent::Gemini => &[
            "oauth_creds.json",
            ".env",
            "antigravity-acp/acp_token.json",
            "antigravity-cli/antigravity-oauth-token",
        ],
        Agent::Antigravity => {
            &["antigravity-acp/acp_token.json", "antigravity-cli/antigravity-oauth-token", ".env"]
        }
        Agent::Grok | Agent::Cursor | Agent::OpenCode => &["auth.json"],
        Agent::Github => &["hosts.yml"],
    }
}
