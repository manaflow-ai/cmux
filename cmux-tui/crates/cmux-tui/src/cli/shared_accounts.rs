//! `cmux accounts shared`: AI accounts (Claude, ChatGPT, Google) that a person connects once and
//! every one of their Cloud workspaces can use, or only the workspaces they name.
//!
//! The accounts live with the workspaces, never on this machine: this module checks the words and
//! hands them to [`HELPER`], the program that comes with the person's Cloud and knows how to reach
//! it. A credential is never an argument here. The helper asks for an API key on the terminal, and a
//! subscription signs in on the vendor's own page.
//!
//! Off by default: `cloud.sharedAccounts: true` in cmux-next.json (a hidden key, like
//! `cloud.runnableLinks`) or `CMUX_SHARED_ACCOUNTS=1` turns it on. Off, only this module's help
//! names it.

use std::ffi::OsStr;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode};

pub(super) const USAGE: &str = "\
cmux accounts shared: AI accounts for all your Cloud workspaces (off by default).

Usage:
  cmux accounts shared [list] [--json]
      The connected accounts, and the workspaces that use each one.
  cmux accounts shared add claude|codex|google [--api-key] [--for WORKSPACE,...]
      Sign in with a subscription, or with --api-key paste a key when it asks. Every workspace can
      use the account; --for limits it to the workspaces you name.
  cmux accounts shared use ACCOUNT [WORKSPACE...]
      Choose the account for every workspace, or only for the ones you name.
  cmux accounts shared use default WORKSPACE...
      Return those workspaces to the account the others use.
  cmux accounts shared remove ACCOUNT
      Disconnect it. Its workspaces return to the default account.

ACCOUNT is an ID or an email address from the list.
Turn it on with \"cloud\": {\"sharedAccounts\": true} in cmux-next.json, or CMUX_SHARED_ACCOUNTS=1.
";

/// The hidden settings key under `cloud`.
const SETTING: &str = "sharedAccounts";
const ENV: &str = "CMUX_SHARED_ACCOUNTS";
/// The program that reaches the person's Cloud, on `PATH` or in `~/.local/bin`.
const HELPER: &str = "cmux-cloud-accounts";

/// Whether shared accounts are on: the env says so, or else `cloud.sharedAccounts` is JSON `true`.
/// Anything else, an absent key included, is off.
fn enabled(env: Option<&str>, settings: Option<&Value>) -> bool {
    match env.map(str::trim) {
        Some("1" | "true" | "on" | "yes") => return true,
        Some("0" | "false" | "off" | "no") => return false,
        _ => {}
    }
    settings.and_then(|root| root.get("cloud")).and_then(|cloud| cloud.get(SETTING))
        == Some(&Value::Bool(true))
}

/// A name the helper cannot read as an option.
fn name(word: &str) -> bool {
    !word.is_empty() && !word.starts_with('-') && !word.contains(char::is_control)
}

/// The helper's words for `words` (after `accounts shared`). The refusal never repeats a word:
/// someone may paste a key where a name belongs.
fn helper_args(words: &[String], json: bool) -> Result<Vec<String>, &'static str> {
    let words: Vec<&str> = words.iter().map(String::as_str).collect();
    let args: Vec<&str> = match words.as_slice() {
        [] | ["list"] if json => vec!["list", "--json"],
        [] | ["list"] => vec!["list"],
        _ if json => return Err("--json works with `cmux accounts shared list` only"),
        ["add", provider @ ("claude" | "codex" | "google"), options @ ..] => {
            let mut args = vec!["add", *provider];
            let mut options = options.iter();
            while let Some(option) = options.next() {
                match *option {
                    "--api-key" => args.push("--api-key"),
                    "--for" => match options.next() {
                        Some(names) if names.split(',').all(name) => args.extend(["--for", *names]),
                        _ => return Err("--for needs workspace names, separated by commas"),
                    },
                    _ => return Err("add takes only --api-key and --for WORKSPACE,..."),
                }
            }
            args
        }
        ["add", ..] => return Err("add needs one of claude, codex or google"),
        ["use", "default"] => return Err("use default needs the workspaces to return"),
        ["use", rest @ ..] if !rest.is_empty() && rest.iter().all(|word| name(word)) => words,
        ["use", ..] => return Err("use needs an account, then any workspace names"),
        ["remove", account] if name(account) => words,
        ["remove", ..] => return Err("remove needs one account"),
        _ => return Err("unknown command"),
    };
    Ok(args.into_iter().map(str::to_owned).collect())
}

/// The helper on `path`, else in `home`'s `.local/bin`.
fn find_helper(path: Option<&OsStr>, home: Option<&Path>) -> Option<PathBuf> {
    super::agents_doctor::on_path(path, HELPER).or_else(|| {
        let bin = home?.join(".local/bin");
        super::agents_doctor::on_path(Some(bin.as_os_str()), HELPER)
    })
}

/// `Some(exit code)` when `args` is `accounts shared ...`; the app answers the other words.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, words) = super::parse_globals(args).ok()?;
    let [scope, noun, words @ ..] = words.as_slice() else { return None };
    if scope != "accounts" || noun != "shared" {
        return None;
    }
    Some(run(&global, words))
}

fn run(global: &GlobalArgs, words: &[String]) -> i32 {
    if words.iter().any(|word| matches!(word.as_str(), "-h" | "--help"))
        || words.first().is_some_and(|word| word == "help")
    {
        print!("{USAGE}");
        return 0;
    }
    let env = std::env::var(ENV).ok();
    if !enabled(env.as_deref(), crate::feature_flags::settings().as_ref()) {
        let message = format!(
            "shared accounts are off: set \"cloud\": {{\"{SETTING}\": true}} in cmux-next.json or {ENV}=1"
        );
        return failure(global, "accounts.shared_off", &message, 1);
    }
    if global.machine.is_some() {
        let message = "--machine: shared accounts belong to all your Cloud workspaces";
        return failure(global, "usage.invalid", message, 2);
    }
    let json = matches!(global.output, OutputMode::Json | OutputMode::JsonLines);
    let args = match helper_args(words, json) {
        Ok(args) => args,
        Err(message) => {
            let message = format!("{message}; run `cmux accounts shared --help`");
            return failure(global, "usage.invalid", &message, 2);
        }
    };
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let Some(helper) = find_helper(std::env::var_os("PATH").as_deref(), home.as_deref()) else {
        let message = format!(
            "`{HELPER}` is not installed: it comes with your Cloud and goes on PATH or in ~/.local/bin"
        );
        return failure(global, "accounts.no_helper", &message, 3);
    };
    // In place of this process: the helper has the terminal, Ctrl-C and the exit code.
    use std::os::unix::process::CommandExt as _;
    let error = std::process::Command::new(&helper).args(args).exec();
    let message = format!("could not run {}: {error}", helper.display());
    failure(global, "accounts.helper_failed", &message, 1)
}

fn failure(global: &GlobalArgs, code: &str, message: &str, exit: i32) -> i32 {
    super::wire::print_local_error(
        &json!({"code": code, "message": message, "details": {}, "retryable": false}),
        global.output,
        exit,
    )
}

#[cfg(test)]
#[path = "shared_accounts_tests.rs"]
mod tests;
