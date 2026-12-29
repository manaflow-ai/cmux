//! `cmux link seed plan --local FOLDER --bundle OUT [--base SHA]`: plans a
//! `git-seed-v1` seed of a git working copy with a GitHub remote and
//! writes its bundle ([`plan`]). `start-chat`'s copy seeds through it
//! (`seed_cli::push`, called from `start_chat_cli.rs`).
//!
//! Output: one JSON line on stdout. A plan is `{"ok":true,"params":{...},
//! "skipped":[{"path","why"}],"submodules":[{"path","commit"}],
//! "bases":[...],"bundle_bytes":N,"unchanged":false}`, exit 0. A folder that takes the
//! streamed copy instead is `{"ok":false,"code":CODE,"why":TEXT}`, exit 1
//! ([`plan::FallbackCode`]). Bad usage exits 64.

pub mod carry;
mod git;
// The per-workspace remote of a folder with no remote (RFD 0066 piece 7).
mod github;
pub mod lfs;
pub mod plan;
mod secrets;
#[cfg(test)]
mod seed_perf_tests;
pub mod snapshot;
#[cfg(test)]
mod snapshot_tests;
#[cfg(test)]
mod tests;
pub mod workspace_remote;

use std::path::PathBuf;

use serde_json::json;

#[inline]
fn hex_digit(nibble: u8) -> u8 {
    if nibble < 10 { b'0' + nibble } else { b'a' + (nibble - 10) }
}

/// Encodes a 32-byte digest as 64 lowercase ASCII hex bytes on the stack.
pub(crate) fn hex_lower_32(digest: &[u8; 32]) -> [u8; 64] {
    let mut out = [0u8; 64];
    for (pair, &byte) in out.chunks_exact_mut(2).zip(digest.iter()) {
        if let [hi, lo] = pair {
            *hi = hex_digit(byte >> 4);
            *lo = hex_digit(byte & 0x0f);
        }
    }
    out
}

/// Encodes a 32-byte digest as `<64 lowercase hex>.json` on the stack.
pub(crate) fn hex_json_name(digest: &[u8; 32]) -> [u8; 69] {
    let mut out = [0u8; 69];
    let (hex, ext) = out.split_at_mut(64);
    for (pair, &byte) in hex.chunks_exact_mut(2).zip(digest.iter()) {
        if let [hi, lo] = pair {
            *hi = hex_digit(byte >> 4);
            *lo = hex_digit(byte & 0x0f);
        }
    }
    ext.copy_from_slice(b".json");
    out
}

const USAGE: &str = "usage: cmux link seed plan --local FOLDER --bundle OUT [--base SHA]";

/// The one https URL a machine clones (`https://github.com/OWNER/NAME.git`) and `OWNER/NAME`
/// of a GitHub remote URL in any form git takes; None for anything else.
pub fn github_url(url: &str) -> Option<(String, String)> {
    github::parse(url).map(|repo| (repo.url(), repo.slug()))
}

pub fn run(args: &[String]) -> i32 {
    if matches!(args.first().map(String::as_str), None | Some("-h" | "--help" | "help")) {
        println!("{USAGE}");
        return if args.is_empty() { 64 } else { 0 };
    }
    let Some((local, bundle, base)) = parse(args) else {
        eprintln!("{USAGE}");
        return 64;
    };
    let planned = match &base {
        Some(base) => plan::plan_with_base(&local, &bundle, base),
        None => plan::plan(&local, &bundle),
    };
    match planned {
        Ok(planned) => {
            let mut line = serde_json::to_value(&planned).unwrap_or_else(|_| json!({}));
            if let Some(object) = line.as_object_mut() {
                object.insert("ok".into(), json!(true));
            }
            println!("{line}");
            0
        }
        Err(fallback) => {
            println!(
                "{}",
                json!({ "ok": false, "code": fallback.code.as_str(), "why": fallback.why })
            );
            1
        }
    }
}

fn parse(args: &[String]) -> Option<(PathBuf, PathBuf, Option<String>)> {
    let (action, rest) = args.split_first()?;
    if action != "plan" {
        return None;
    }
    let (mut local, mut bundle, mut base) = (None, None, None);
    let mut rest = rest.iter();
    while let Some(flag) = rest.next() {
        let value = rest.next()?;
        match flag.as_str() {
            "--local" => local = Some(PathBuf::from(value)),
            "--bundle" => bundle = Some(PathBuf::from(value)),
            "--base" => base = Some(value.clone()),
            _ => return None,
        }
    }
    Some((local?, bundle?, base))
}

#[cfg(test)]
#[path = "seed_cli_tests.rs"]
mod cli_tests;
