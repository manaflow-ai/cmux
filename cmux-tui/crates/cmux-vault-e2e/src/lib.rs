//! cmux vault (vault-v1): the person's secrets and env values, synced to their own devices end to end encrypted,
//! and delivered to their Cloud machines sealed to each machine's daemon key (cmuxterm-hq
//! docs/design/e2e-vault.md). The server (cmux-platform `SealedVaultRoute.ts`) stores ciphertext only.
//!
//! - `crypto`: items, wraps, deliveries, safety codes.
//! - [`dotenv`]: "import from this .env".
//! - [`plan`]: which values a machine gets.
//! - `client`: every person operation over a `client::Http` and a `client::DeviceStore`, without I/O of its
//!   own, shared by the `cmux vault` CLI, the daemon, the iPhone and the tests.
//! - `machine`: the machine's side (cmux-host): open its deliveries, keep revisions monotonic, write
//!   `machine-secrets.env`.
//! - [`snapshot`]: which snapshots enter the reusable environment cache and which may be restored or forked
//!   (clean layers only; credential-bearing checkpoints held for containment; legacy kept as before, never cached).
//!
//! A value is never in a `Debug`, an error, a log line or an answer meant for display: [`mask`] is what shows.

#[cfg(feature = "crypto")]
pub mod client;
#[cfg(feature = "crypto")]
pub mod crypto;
pub mod dotenv;
#[cfg(feature = "crypto")]
pub mod machine;
pub mod plan;
pub mod snapshot;

#[cfg(all(test, feature = "crypto"))]
mod tests;

/// What every surface shows for a value.
pub fn mask(_value: &str) -> &'static str {
    "••••••••"
}

#[inline]
fn starts_with_ignore_ascii_case(haystack: &str, prefix: &str) -> bool {
    haystack
        .as_bytes()
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
}

/// The environment-name rule secrets follow (the machine config's, `cmux cloud secret`'s): `[A-Za-z_][A-Za-z0-9_]*`,
/// at most 128 bytes, not a name the shell, libc or cmux owns.
pub fn valid_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    let Some(&first) = bytes.first() else {
        return false;
    };
    if bytes.len() > 128
        || !(first.is_ascii_alphabetic() || first == b'_')
        || !bytes
            .get(1..)
            .unwrap_or_default()
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || *b == b'_')
    {
        return false;
    }
    // O(1) first-byte & length dispatch over RESERVED, RESERVED_PREFIXES, and REFUSED.
    let len = bytes.len();
    let blocked = match first.to_ascii_uppercase() {
        b'A' => {
            starts_with_ignore_ascii_case(name, "ACPMUX_")
                || (len == 18 && name.eq_ignore_ascii_case("ANTHROPIC_BASE_URL"))
        }
        b'B' => {
            starts_with_ignore_ascii_case(name, "BASH_FUNC_")
                || (len == 8 && name.eq_ignore_ascii_case("BASH_ENV"))
        }
        b'C' => {
            starts_with_ignore_ascii_case(name, "CMUX_")
                || (len == 6 && name.eq_ignore_ascii_case("CDPATH"))
                || (len == 23 && name.eq_ignore_ascii_case("CLAUDE_CODE_OAUTH_TOKEN"))
        }
        b'D' => starts_with_ignore_ascii_case(name, "DYLD_"),
        b'E' => len == 3 && name.eq_ignore_ascii_case("ENV"),
        b'H' => match len {
            4 => name.eq_ignore_ascii_case("HOME"),
            8 => name.eq_ignore_ascii_case("HOSTNAME"),
            _ => false,
        },
        b'I' => len == 3 && name.eq_ignore_ascii_case("IFS"),
        b'L' => {
            starts_with_ignore_ascii_case(name, "LD_")
                || match len {
                    4 => name.eq_ignore_ascii_case("LANG"),
                    7 => name.eq_ignore_ascii_case("LOGNAME"),
                    _ => false,
                }
        }
        b'O' => match len {
            6 => name.eq_ignore_ascii_case("OLDPWD"),
            15 => name.eq_ignore_ascii_case("OPENAI_BASE_URL"),
            _ => false,
        },
        b'P' => match len {
            3 => {
                name.eq_ignore_ascii_case("PWD")
                    || name.eq_ignore_ascii_case("PS1")
                    || name.eq_ignore_ascii_case("PS2")
                    || name.eq_ignore_ascii_case("PS4")
            }
            4 => name.eq_ignore_ascii_case("PATH"),
            14 => name.eq_ignore_ascii_case("PROMPT_COMMAND"),
            _ => false,
        },
        b'S' => {
            len == 5 && (name.eq_ignore_ascii_case("SHELL") || name.eq_ignore_ascii_case("SHLVL"))
        }
        b'T' => match len {
            4 => name.eq_ignore_ascii_case("TERM"),
            6 => name.eq_ignore_ascii_case("TMPDIR"),
            _ => false,
        },
        b'U' => len == 4 && name.eq_ignore_ascii_case("USER"),
        _ => false,
    };
    !blocked
}

/// Names the shell, the loader or cmux own (the machine config applier's list, short form).
#[allow(dead_code)]
#[rustfmt::skip]
const RESERVED: &[&str] = &[
    "PATH", "HOME", "USER", "LOGNAME", "SHELL", "IFS", "ENV", "BASH_ENV", "PROMPT_COMMAND", "PWD", "OLDPWD", "TERM",
    "HOSTNAME", "SHLVL", "TMPDIR", "LANG", "PS1", "PS2", "PS4", "CDPATH",
];
#[allow(dead_code)]
const RESERVED_PREFIXES: &[&str] = &["CMUX_", "ACPMUX_", "LD_", "DYLD_", "BASH_FUNC_"];
/// Never in the vault: a Claude subscription login is signed in per machine; base URLs reroute every agent.
#[allow(dead_code)]
const REFUSED: &[&str] = &["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_BASE_URL", "OPENAI_BASE_URL"];

/// Where a value goes.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Scope {
    /// Every machine.
    All,
    /// Machines set up from `owner/name` (lowercased).
    Repo(String),
    /// One machine, `vm_…`.
    Machine(String),
}

#[inline]
fn valid_repo_part(part: &str) -> bool {
    !part.is_empty()
        && part.len() <= 100
        && part != "."
        && part != ".."
        && part.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

impl Scope {
    pub fn parse(text: &str) -> Option<Scope> {
        if text == "*" {
            return Some(Scope::All);
        }
        if let Some(repo) = text.strip_prefix("repo:") {
            let (owner, name) = repo.split_once('/')?;
            if name.contains('/') || !valid_repo_part(owner) || !valid_repo_part(name) {
                return None;
            }
            return Some(Scope::Repo(repo.to_ascii_lowercase()));
        }
        if let Some(vm) = text.strip_prefix("machine:") {
            return is_vm(vm).then(|| Scope::Machine(vm.to_owned()));
        }
        None
    }

    pub fn wire(&self) -> String {
        match self {
            Scope::All => "*".to_owned(),
            Scope::Repo(repo) => format!("repo:{repo}"),
            Scope::Machine(vm) => format!("machine:{vm}"),
        }
    }

    /// For display: `every machine`, `repo owner/name`, `machine vm_…`.
    pub fn label(&self) -> String {
        match self {
            Scope::All => "every machine".to_owned(),
            Scope::Repo(repo) => format!("repo {repo}"),
            Scope::Machine(vm) => format!("machine {vm}"),
        }
    }

    /// Higher wins for one name on one machine.
    pub fn rank(&self) -> u8 {
        match self {
            Scope::All => 0,
            Scope::Repo(_) => 1,
            Scope::Machine(_) => 2,
        }
    }
}

pub fn is_vm(id: &str) -> bool {
    id.len() == 23
        && id.starts_with("vm_")
        && id.bytes().skip(3).all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
}

/// base64url without padding, the wire's form; decoding also takes padded and standard base64.
pub mod b64 {
    use base64::Engine as _;
    use base64::engine::general_purpose::{STANDARD, URL_SAFE, URL_SAFE_NO_PAD};

    pub fn encode(bytes: &[u8]) -> String {
        URL_SAFE_NO_PAD.encode(bytes)
    }

    pub fn decode(text: &str) -> Option<Vec<u8>> {
        let bytes = text.as_bytes();
        let mut has_std = false;
        let mut has_pad = false;
        for &b in bytes {
            if b == b'+' || b == b'/' {
                has_std = true;
            } else if b == b'=' {
                has_pad = true;
            }
        }
        if has_std {
            STANDARD.decode(bytes).ok()
        } else if has_pad {
            URL_SAFE.decode(bytes).ok()
        } else {
            URL_SAFE_NO_PAD.decode(bytes).ok()
        }
    }
}
