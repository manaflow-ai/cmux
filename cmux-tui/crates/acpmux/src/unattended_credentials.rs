//! LAUNCH-NO-CREDENTIAL-PROMPTS: a model probe or a sign-in check that acpmux
//! runs on its own (`_acpmux/models`, the live lists, the harness check) never
//! makes a harness ask the person for credentials. A harness with no provider
//! of its own picked falls back to the AWS SDK's default chain (Hermes Agent
//! does at `session/new`), and that chain runs `~/.aws/config`'s
//! `credential_process`, a Touch ID or keychain helper (2026-12-12: a probe of
//! `hermes acp` raised a Touch ID prompt). Such a run gets no AWS config or
//! credentials file and no instance metadata lookup, unless the person picked
//! AWS for it: an AWS variable in the harness's env or the machine's.

use std::collections::BTreeMap;

/// Variables by which a person picks AWS (Bedrock) for a harness. Any one of
/// them set keeps the AWS SDK's chain as it is.
const AWS_CHOICE: &[&str] = &[
    "AWS_PROFILE",
    "AWS_ACCESS_KEY_ID",
    "AWS_BEARER_TOKEN_BEDROCK",
    "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI",
    "AWS_CONTAINER_CREDENTIALS_FULL_URI",
    "AWS_WEB_IDENTITY_TOKEN_FILE",
    "CLAUDE_CODE_USE_BEDROCK",
];

#[cfg(unix)]
const NO_FILE: &str = "/dev/null";
#[cfg(windows)]
const NO_FILE: &str = "NUL";

/// What an unattended run sets: no `credential_process`, no static keys file,
/// no EC2 metadata probe.
pub const GUARD: &[(&str, &str)] = &[
    ("AWS_CONFIG_FILE", NO_FILE),
    ("AWS_SHARED_CREDENTIALS_FILE", NO_FILE),
    ("AWS_EC2_METADATA_DISABLED", "true"),
];

/// What every unattended run sets regardless of provider: never open a browser
/// OAuth tab on its own. Without `NO_BROWSER=true`, Gemini CLI in ACP mode
/// skips its consent prompt and opens Google's OAuth page in the system browser
/// whenever cached credentials are missing, expired, or rejected.
pub const NO_BROWSER_GUARD: &[(&str, &str)] =
    &[("NO_BROWSER", "true"), ("NO_OPEN_BROWSER", "1"), ("CODEROUTER_NO_BROWSER", "1")];

/// `env` (a harness's own) for a run nobody asked to sign in: with [`GUARD`]
/// added unless the person picked AWS for it, and [`NO_BROWSER_GUARD`] always.
pub fn guarded(env: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    guarded_with(env, |key| std::env::var(key).ok().or_else(|| crate::login_env::var(key)))
}

/// [`guarded`] with the machine's environment read through `machine`.
pub fn guarded_with(
    env: &BTreeMap<String, String>,
    machine: impl Fn(&str) -> Option<String>,
) -> BTreeMap<String, String> {
    let set = |v: Option<&str>| v.is_some_and(|v| !v.trim().is_empty());
    let picked = AWS_CHOICE
        .iter()
        .any(|key| set(env.get(*key).map(String::as_str)) || set(machine(key).as_deref()));
    let mut out = env.clone();
    if !picked {
        for (key, value) in GUARD {
            out.insert((*key).to_owned(), (*value).to_owned());
        }
    }
    for (key, value) in NO_BROWSER_GUARD {
        out.insert((*key).to_owned(), (*value).to_owned());
    }
    out
}

/// Suppresses unsolicited interactive browser OAuth launches on headless child
/// processes built by `agent/command.rs`: non-session probes set every entry in
/// [`NO_BROWSER_GUARD`], while live headless ACP sessions for Gemini CLI and
/// Cursor suppress their out-of-band browser launches (explicit user sign-in
/// runs separately through `agent_login`).
pub(crate) fn apply_headless_browser_guard(
    cmd: &mut tokio::process::Command,
    kind: crate::config::HarnessKind,
    family: &str,
    base: &str,
    is_probe: bool,
) {
    if is_probe {
        for (key, value) in NO_BROWSER_GUARD {
            cmd.env(key, value);
        }
    } else if kind == crate::config::HarnessKind::Acp {
        if family == "gemini" || base == "gemini" {
            cmd.env("NO_BROWSER", "true");
        }
        if family == "cursor" || base == "cursor" {
            cmd.env("NO_OPEN_BROWSER", "1");
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "unattended_credentials_tests.rs"]
mod tests;
