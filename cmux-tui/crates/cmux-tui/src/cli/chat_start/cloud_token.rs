//! `cmux chat --cloud-token-file PATH` and `--cloud-token-stdin`: a chat start on a machine with
//! no signed-in cmux app (a Linux lane host, CI) signs in to Cloud the way `cmux machine add`
//! does, from the same resolver (`machine_join::device_credential`). The order is the flag
//! (`--cloud-token-file`, or `--cloud-token-stdin`), then `CMUX_CLOUD_ACCESS_TOKEN` (or an API
//! token in `CMUX_TOKEN`), then the app's session. Before this, a start there answered
//! `chat_target.signed_out` for `--on cloud`, and Auto never saw an account to place in Cloud.
//!
//! The credential is read once, first in `run_main` while this process has one thread
//! ([`take_from_args`]), and set as `CMUX_CLOUD_ACCESS_TOKEN` in this process's environment. Every
//! step of the start then sees it as if the caller had exported it: the headless Cloud route
//! (`cloud_start_chat/direct.rs`), Auto's account read and the children this binary runs for its
//! steps, which inherit the environment, never an argument. The flags themselves are taken out of
//! the start's words ([`strip`]), so a `--fallback` attempt's child never reads stdin again. The
//! token is never printed: an error names the file's path, never what it holds.

use std::path::PathBuf;
use std::sync::OnceLock;

use super::super::UsageError;

pub(super) const FILE_FLAG: &str = "--cloud-token-file";
pub(super) const STDIN_FLAG: &str = "--cloud-token-stdin";

/// Why the credential the flags named could not be read, kept from [`take_from_args`] for the
/// start to refuse with ([`strip`]). Unset: no flag, or the credential was read and set.
static REFUSED: OnceLock<String> = OnceLock::new();

/// The credential flags of a start's words.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Flags {
    pub file: Option<PathBuf>,
    pub stdin: bool,
}

impl Flags {
    fn any(&self) -> bool {
        self.file.is_some() || self.stdin
    }
}

/// The credential flags in `words` (a start's words after `chat` or `chat new`), and the other
/// words in order. A flag's value is never read as one of them (`--prompt --cloud-token-stdin`
/// is a prompt), nor anything after `--`.
pub(super) fn split(
    words: &[String],
    takes_value: &[&str],
) -> Result<(Flags, Vec<String>), UsageError> {
    let mut flags = Flags::default();
    let mut kept = Vec::with_capacity(words.len());
    let mut words = words.iter();
    while let Some(word) = words.next() {
        if word == "--" {
            kept.push(word.clone());
            kept.extend(words.by_ref().cloned());
            break;
        }
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value)),
            _ => (word.as_str(), None),
        };
        match flag {
            STDIN_FLAG if inline.is_none() => {
                if flags.stdin {
                    return Err(UsageError::new(format!("give {STDIN_FLAG} once")));
                }
                flags.stdin = true;
            }
            FILE_FLAG => {
                if flags.file.is_some() {
                    return Err(UsageError::new(format!("give {FILE_FLAG} once")));
                }
                let path = match inline {
                    Some(path) => path.to_owned(),
                    None => words
                        .next()
                        .cloned()
                        .ok_or_else(|| UsageError::new(format!("{FILE_FLAG} needs a path")))?,
                };
                if path.trim().is_empty() {
                    return Err(UsageError::new(format!("{FILE_FLAG} needs a path")));
                }
                flags.file = Some(path.into());
            }
            _ => {
                kept.push(word.clone());
                if inline.is_none() && takes_value.contains(&flag) {
                    if let Some(value) = words.next() {
                        kept.push(value.clone());
                    }
                }
            }
        }
    }
    if flags.file.is_some() && flags.stdin {
        return Err(UsageError::new(format!(
            "give the Cloud credential one way: {FILE_FLAG} PATH or {STDIN_FLAG}"
        )));
    }
    Ok((flags, kept))
}

/// The credential a chat start's `args` (this process's arguments, globals first) names with its
/// flags: `None` when it is no chat start or names none, else the token, or why it could not be
/// read. `machine add`'s own resolver reads it.
pub(super) fn credential_for(
    args: &[String],
    read: impl FnOnce(Option<PathBuf>, bool) -> Result<Option<String>, String>,
) -> Option<Result<String, String>> {
    let (_, command) = super::super::parse_globals(args).ok()?;
    let (scope, rest) = command.split_first()?;
    if scope != "chat" {
        return None;
    }
    let rest = super::start_words(rest)?;
    let flags = match split(rest, super::TAKES_VALUE) {
        Ok((flags, _)) if flags.any() => flags,
        // No flag: nothing to read. A usage error is the start's own to say ([`strip`]).
        Ok(_) | Err(_) => return None,
    };
    let path = flags.file.clone();
    Some(match read(flags.file, flags.stdin) {
        Ok(Some(token)) => Ok(token),
        Ok(None) => Err("no Cloud credential was given".to_owned()),
        Err(error) => Err(match path {
            Some(path) => format!("{error}: {}", path.display()),
            None => error,
        }),
    })
}

/// `machine add`'s resolver, on this process's stdin.
fn read_with_machine_add_resolver(
    file: Option<PathBuf>,
    stdin: bool,
) -> Result<Option<String>, String> {
    super::super::machine_join::device_credential(file, stdin)
}

/// Reads the credential a chat start's flags name and sets it as `CMUX_CLOUD_ACCESS_TOKEN` for
/// this process and every child it starts; keeps why it could not for [`strip`] to refuse with.
/// Nothing for any other command.
///
/// # Safety
///
/// Call it while this process has one thread (first in `run_main`): setting an environment
/// variable is unsound while another thread can read the environment.
pub(crate) unsafe fn take_from_args(args: &[String]) {
    match credential_for(args, read_with_machine_add_resolver) {
        None => {}
        // SAFETY: forwarded from this function's own contract (see # Safety).
        Some(Ok(token)) => unsafe {
            std::env::set_var(super::super::api_tokens::ACCESS_TOKEN_ENV, token);
        },
        Some(Err(error)) => {
            let _ = REFUSED.set(error);
        }
    }
}

/// A start's words without its credential flags, which [`take_from_args`] already read; `Err`
/// when they are malformed or the credential they name could not be read.
pub(super) fn strip(words: &[String]) -> Result<Vec<String>, UsageError> {
    let (flags, kept) = split(words, super::TAKES_VALUE)?;
    if flags.any() {
        if let Some(error) = REFUSED.get() {
            return Err(UsageError::new(error.clone()));
        }
    }
    Ok(kept)
}

#[cfg(test)]
#[path = "cloud_token_tests.rs"]
mod tests;
