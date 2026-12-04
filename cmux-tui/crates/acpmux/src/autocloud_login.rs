//! With AutoCloud on, a subscription login (a Claude plan, a ChatGPT plan) is made on the
//! person's own agent VM by the provider's own sign-in, run there by the unmodified CLI
//! ([`crate::agent_login`]: `claude auth login --claudeai`, `codex login --device-auth`). The Mac
//! never sends its own copy of that login to a Cloud machine: a Cloud start or a move to a new
//! own machine asks for the VM sign-in instead (cmuxterm-hq
//! docs/findings/2026-11-29-autocloud-subscription-login-terms.md: the login lives only on the
//! person's agent VM; we never store or intermediate it).
//!
//! Two halves:
//! - [`Policy::keeps_from_cloud`]: a subscription connection stops serving Cloud
//!   (`server/connections.rs`), so the Mac's start and move pick no Mac-held login and the VM
//!   shows its sign-in card.
//! - [`Policy::refuses_variable`]: a move's `--login-stdin` that carries a subscription login is
//!   refused (`cmux agent move`), the same rule for a caller that skips the listing.
//!
//! The Mac-held login stays as the person's own opt-in: `"cloud": {"autoCloudMacLogin": true}`.
//! Both keys are hidden and off unless set to literal `true`; with AutoCloud off nothing changes.

use serde_json::Value;

/// The opt-in that keeps sending the Mac-held subscription login to Cloud machines.
pub const MAC_LOGIN_KEY: &str = "cloud.autoCloudMacLogin";

/// The connection kinds that hold a subscription login.
pub const SUBSCRIPTION_KINDS: &[&str] = &["claude-token", "chatgpt-plan"];

/// The variables a subscription login reaches a harness through.
pub const SUBSCRIPTION_VARIABLES: &[&str] =
    &[crate::agent_credentials::CLAUDE_OAUTH, "CMUX_CHATGPT_ACCESS_TOKEN"];

/// Where a subscription login comes from, read once from the settings.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Policy {
    pub auto_cloud: bool,
    pub mac_login: bool,
}

impl Policy {
    /// The policy the person's settings file says now (a missing or unreadable file: off).
    pub fn now() -> Self {
        use crate::user_settings::{self, Settings};
        match user_settings::read() {
            Settings::Parsed(doc) => Self::in_doc(&doc),
            _ => Self::default(),
        }
    }

    /// The policy a parsed settings document says (`true` only, never a truthy string).
    pub fn in_doc(doc: &Value) -> Self {
        let on = |key| crate::user_settings::value(doc, key) == Some(Value::Bool(true));
        Self { auto_cloud: on(crate::placement::AUTO_CLOUD_KEY), mac_login: on(MAC_LOGIN_KEY) }
    }

    /// Whether a subscription login is made on the VM rather than sent from the Mac.
    pub fn signs_in_on_vm(self) -> bool {
        self.auto_cloud && !self.mac_login
    }

    /// Whether a connection of `kind` stays off Cloud machines.
    pub fn keeps_from_cloud(self, kind: &str) -> bool {
        self.signs_in_on_vm() && SUBSCRIPTION_KINDS.contains(&kind)
    }

    /// Whether a login variable named `name` is refused on its way to a Cloud machine.
    pub fn refuses_variable(self, name: &str) -> bool {
        self.signs_in_on_vm() && SUBSCRIPTION_VARIABLES.contains(&name)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn off_by_default_and_with_autocloud_off() {
        for doc in [json!({}), json!({"cloud": {"autoCloudMacLogin": true}})] {
            let p = Policy::in_doc(&doc);
            assert!(!p.signs_in_on_vm());
            assert!(!p.keeps_from_cloud("claude-token"));
            assert!(!p.refuses_variable("CLAUDE_CODE_OAUTH_TOKEN"));
        }
    }

    #[test]
    fn autocloud_keeps_subscriptions_on_the_vm() {
        let p = Policy::in_doc(&json!({"cloud": {"autoCloud": true}}));
        assert!(p.signs_in_on_vm());
        for kind in SUBSCRIPTION_KINDS {
            assert!(p.keeps_from_cloud(kind));
        }
        for name in SUBSCRIPTION_VARIABLES {
            assert!(p.refuses_variable(name));
        }
        // API keys and CLI logins are not subscription logins sent from the Mac.
        assert!(!p.keeps_from_cloud("api-key"));
        assert!(!p.keeps_from_cloud("claude-login"));
        assert!(!p.refuses_variable("ANTHROPIC_API_KEY"));
    }

    #[test]
    fn the_mac_login_opt_in_keeps_the_old_path() {
        let p = Policy::in_doc(&json!({"cloud": {"autoCloud": true, "autoCloudMacLogin": true}}));
        assert!(!p.signs_in_on_vm());
        assert!(!p.keeps_from_cloud("chatgpt-plan"));
    }

    #[test]
    fn only_literal_true_counts() {
        let p = Policy::in_doc(&json!({"cloud": {"autoCloud": "true"}}));
        assert!(!p.signs_in_on_vm());
        let p = Policy::in_doc(&json!({"cloud": {"autoCloud": true, "autoCloudMacLogin": "yes"}}));
        assert!(p.signs_in_on_vm());
    }

    #[test]
    fn every_subscription_variable_is_a_work_vm_login_variable_too() {
        let work = ["CLAUDE_CODE_OAUTH_TOKEN", "CMUX_CHATGPT_ACCESS_TOKEN"];
        for name in SUBSCRIPTION_VARIABLES {
            assert!(work.contains(name), "{name}");
        }
    }
}
