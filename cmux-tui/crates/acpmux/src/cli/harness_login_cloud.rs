//! Gemini CLI on a Cloud machine with `cloud.autoCloud` on signs in with an API key or a Cloud
//! project only (cmuxterm-hq docs/findings/2026-11-29-autocloud-subscription-login-terms.md). Its
//! ACP `initialize` still lists a personal Google sign-in (`oauth-personal`), which
//! `cmux harness login gemini --list` showed on a Cloud machine. Here that list keeps only
//! [`CLOUD_METHODS`], `--method` refuses the others, and a login with no method says
//! [`CLOUD_LINE`] in place of starting a sign-in. With the setting off, or on a Mac, nothing changes.

use super::harness_login::AuthMethod;

/// What a Gemini sign-in on a Cloud machine says.
pub const CLOUD_LINE: &str = "Use a Gemini API key to run Gemini in Cloud";

/// The Gemini CLI auth methods a Cloud machine keeps: an API key, and a Cloud project.
pub const CLOUD_METHODS: &[&str] = &["gemini-api-key", "vertex-ai"];

/// Whether harness `family` signs in with a key only here: Gemini, `cloud.autoCloud` on, and
/// this machine a Cloud machine.
pub fn key_only(family: Option<&str>, auto_cloud: bool, cloud_vm: bool) -> bool {
    family == Some("gemini") && auto_cloud && cloud_vm
}

/// [`key_only`] for profile `id` on this machine now.
pub fn key_only_here(cfg: &crate::config::Config, id: &str) -> bool {
    let family = cfg.family(id).unwrap_or_else(|| id.to_owned());
    key_only(Some(family.as_str()), crate::fork_place::enabled(), crate::cloud_host::is_cloud_vm())
}

/// `methods` as this machine offers them: with `key_only`, [`CLOUD_METHODS`] only.
pub fn offered(methods: Vec<AuthMethod>, key_only: bool) -> Vec<AuthMethod> {
    if !key_only {
        return methods;
    }
    methods.into_iter().filter(|m| CLOUD_METHODS.contains(&m.id.as_str())).collect()
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "harness_login_cloud_tests.rs"]
mod tests;
