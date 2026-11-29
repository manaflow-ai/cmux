//! Subscription logins sign in on the Cloud machine, never through the Mac (cmuxterm-hq
//! `docs/findings/2026-11-29-autocloud-subscription-login-terms.md`, kosher checklist row 3).
//!
//! Leo, 2026-11-29: "what are we doing to make this completely kosher? i think we had a design of
//! like: user signs in their stuff to one little vm or something to authenticate".
//!
//! Anthropic's Claude Code terms: developers may not collect, store or intermediate Claude.ai
//! credentials or session tokens, and sign-in must complete through Anthropic's own flow. A Claude
//! setup token (`sk-ant-oat...`, `CLAUDE_CODE_OAUTH_TOKEN`), a ChatGPT plan access token
//! (`CMUX_CHATGPT_ACCESS_TOKEN`) and any other `*-plan` login are such subscription credentials.
//! With [`ENV`] on, this Mac's acpmux does not hand one to a Cloud start or move
//! (`_acpmux/connections/credential` refuses with [`REASON`]) and `link agent move --login-stdin`
//! refuses to carry one ([`crate::moves::login::Refusal::SignInOnMachine`]): the chat starts on
//! the machine's own route and its sign-in card runs the agent's own login there
//! (acpmux `agent_login.rs`). API keys (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, an
//! `ANTHROPIC_AUTH_TOKEN` endpoint key) go as before.
//!
//! Off by default (new defaults stay flagged until tested on a real Cloud machine). AutoCloud on
//! (`cloud.autoCloud`, itself default off) turns the rule on with it ([`decide`]; hq first-run
//! cases G1): an explicit off in [`ENV`] still keeps the Mac keychain path, the person's own opt-in.

/// The flag: `1`, `true`, `on` or `yes` turns the rule on. Read by the Mac's acpmux and by
/// `cmux link agent move`.
pub const ENV: &str = "CMUX_CLOUD_SIGN_IN_ON_VM";

/// The refusal reason `_acpmux/connections/credential` answers for a subscription connection
/// under the flag. The app reads it as "start on the machine's own sign-in", not as a failure.
pub const REASON: &str = "connections.sign_in_on_machine";

/// The env names that carry a subscription login.
pub const SUBSCRIPTION_ENV: &[&str] = &["CLAUDE_CODE_OAUTH_TOKEN", "CMUX_CHATGPT_ACCESS_TOKEN"];

/// The prefix of a Claude subscription token (`claude setup-token`, Claude's own OAuth).
pub const CLAUDE_SUBSCRIPTION_PREFIX: &str = "sk-ant-oat";

/// Whether the flag is on in this process's environment.
pub fn enabled() -> bool {
    parse(std::env::var(ENV).ok().as_deref())
}

/// Whether the rule is on for an [`ENV`] value and AutoCloud: an explicit on or off in [`ENV`]
/// wins; unset (or a word that is neither), AutoCloud on turns it on. Leo, 2026-11-29: "then you
/// have your claude or chatgpt or gemini go on there. and then new chats the user starts would use
/// that existing login and simply spin up another one."
pub fn decide(env: Option<&str>, auto_cloud: bool) -> bool {
    parse(env) || (!explicit_off(env) && auto_cloud)
}

/// [`decide`] with this process's [`ENV`].
pub fn enabled_with_auto_cloud(auto_cloud: bool) -> bool {
    decide(std::env::var(ENV).ok().as_deref(), auto_cloud)
}

/// Whether `value` turns the rule off by name: `0`, `false`, `off` or `no`.
fn explicit_off(value: Option<&str>) -> bool {
    value.is_some_and(|v| {
        matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "off" | "no")
    })
}

/// [`enabled`] for a given value (tests, and callers that read the env themselves).
pub fn parse(value: Option<&str>) -> bool {
    value.is_some_and(|v| {
        matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "on" | "yes")
    })
}

/// Whether a connection of `kind` is a subscription login: a Claude setup token
/// (`claude-token`), a ChatGPT plan, or any other `*-plan`.
pub fn is_subscription_kind(kind: &str) -> bool {
    kind == "claude-token" || kind.ends_with("-plan")
}

/// Whether one env variable carries a subscription login: a subscription name, or a value that is
/// a Claude subscription token whatever its name (a setup token pasted as `ANTHROPIC_AUTH_TOKEN`).
pub fn is_subscription_env(name: &str, value: &str) -> bool {
    SUBSCRIPTION_ENV.contains(&name) || value.trim_start().starts_with(CLAUDE_SUBSCRIPTION_PREFIX)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_flag_is_off_unless_set_on() {
        assert!(!parse(None));
        for off in ["", "0", "off", "false", "no", "maybe"] {
            assert!(!parse(Some(off)), "{off}");
        }
        for on in ["1", "true", "ON", " yes "] {
            assert!(parse(Some(on)), "{on}");
        }
    }

    /// AutoCloud on turns the rule on unless the env says off by name; the env on wins either way.
    #[test]
    fn autocloud_turns_the_rule_on_unless_the_env_says_off() {
        assert!(!decide(None, false));
        assert!(decide(None, true));
        assert!(decide(Some(""), true));
        assert!(decide(Some("maybe"), true));
        assert!(!decide(Some("maybe"), false));
        for off in ["0", "off", "false", " NO "] {
            assert!(!decide(Some(off), true), "{off}");
            assert!(!decide(Some(off), false), "{off}");
        }
        for on in ["1", "true", "on", "yes"] {
            assert!(decide(Some(on), false), "{on}");
            assert!(decide(Some(on), true), "{on}");
        }
    }

    #[test]
    fn subscription_kinds_and_env_are_the_plan_logins_not_api_keys() {
        for kind in ["claude-token", "chatgpt-plan", "grok-plan", "copilot-plan"] {
            assert!(is_subscription_kind(kind), "{kind}");
        }
        for kind in ["api-key", "endpoint", "claude-login", ""] {
            assert!(!is_subscription_kind(kind), "{kind}");
        }
        assert!(is_subscription_env("CLAUDE_CODE_OAUTH_TOKEN", "x"));
        assert!(is_subscription_env("CMUX_CHATGPT_ACCESS_TOKEN", "x"));
        assert!(is_subscription_env("ANTHROPIC_AUTH_TOKEN", "sk-ant-oat01-abc"));
        assert!(!is_subscription_env("ANTHROPIC_API_KEY", "sk-ant-api03-abc"));
        assert!(!is_subscription_env("OPENAI_API_KEY", "sk-proj-abc"));
        assert!(!is_subscription_env("ANTHROPIC_AUTH_TOKEN", "an-endpoint-key"));
    }
}
