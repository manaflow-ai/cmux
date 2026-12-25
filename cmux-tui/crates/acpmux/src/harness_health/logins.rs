//! The login command of each harness family acpmux knows (moved from `mod.rs`), and the cmux
//! connection that signs in GitHub Copilot (OpenCode) and OpenRouter.

use super::{Auth, Subject};

/// Login commands for the harnesses acpmux finds on PATH, which carry no
/// profile (`config/discover.rs`). A profile's `auth.login` comes first.
pub(crate) fn builtin_login(family: &str) -> Option<&'static str> {
    Some(match family {
        "codex" => "codex login",
        "claude" => "claude auth login",
        "gemini" => "gemini",
        "copilot" | "github-copilot-cli" => "copilot login",
        // Muse's CLI owns its sign-in; the ACP adapter starts that CLI.
        "muse" | "muse-code" => "muse login",
        // Prime Agent names no login command: its own app's /login signs in.
        "prime" => "prime-agent",
        "opencode" => "opencode auth login",
        "opencode-v2" => "opencode2 auth login",
        // The two OpenCode harnesses with one provider each (`config/discover.rs`), as the picker's
        // own table runs them (`localAccountSignIn.ts`): Copilot's device sign-in in OpenCode, and
        // OpenRouter's key, which its launch needs as a cmux connection (`agent/command.rs`).
        "github-copilot" => "opencode auth login --provider github-copilot",
        "openrouter" => "cmux openrouter login",
        "grok" => "grok login --device-auth",
        "pi" => "pi-acp --terminal-login",
        // Cursor's CLI prints one cursor.com sign-in link (`agent_login`'s Cursor).
        "cursor" => "cursor-agent login",
        "antigravity" => "agy acp --login",
        // The bundled CLI's own sign-in: a clean Mac has no `unii` (first-run finding 2).
        "unii" => crate::uniichat_endpoint::LOGIN,
        // Starts Ollama when needed, then runs its own `ollama signin`.
        "ollama" => crate::ollama::LOGIN,
        "hermes" => "hermes model",
        "openclaw" => "openclaw onboard",
        "deepseek" => "dsh web --port 0",
        "kiro" => "kiro-cli login",
        // oh-my-pi's terminal counterpart of `/login` (can1357/oh-my-pi
        // `docs/cli-reference.md`, `commands/login.ts`).
        "omp" => "omp login",
        _ => return None,
    })
}

/// The families that run on a cmux connection saved in Models when one serves them
/// (`route_switch.rs`, `probe_early_options.rs`): that connection is their sign-in.
pub(crate) fn served_by_connection(family: &str) -> bool {
    matches!(family, "github-copilot" | "openrouter")
}

/// `builtin_auth` for those: signed in by the connection the health check found for them.
pub(super) fn connection_auth(s: &Subject) -> Option<(Auth, Option<String>)> {
    let id = s.connection.as_deref().filter(|_| served_by_connection(&s.family))?;
    Some((Auth::SignedIn, Some(format!("the cmux connection `{id}` serves it"))))
}
