//! The `cmux-tui` verbs acpmux runs, checked against the `cmux-tui` installed beside it before
//! acpmux runs one (hq `docs/rfd/drafts/versioned-method-registry.md`: the caller reads what its
//! peer serves instead of guessing).
//!
//! The case it ends, 2026-11-24 (hq `docs/findings/2026-11-29-version-skew-30d.md`, class RM):
//! acpmux self-updated without its `cmux-tui`, the Chief harness ran `cmux-tui chief acp` on a
//! binary with no `chief` verb, and every wake logged `cmux: unknown resource scope "chief"`.
//! Now a verb the installed peer lacks is a typed [`PeerNeedsUpdate`]: the start fails at once
//! with a message naming the verb and the fix, one log line names the verb, nothing is spawned,
//! and nothing crashes.
//!
//! The peer's served list is read from its own help, the way the handbook rule
//! (`probe-calls-a-verb-the-product-lacks.md`) reads capabilities from the build under test:
//! `cmux-tui SCOPE --help` must exit 0 and name the verb. The answer is kept per binary identity
//! (path, size, modification time), so a self-update that replaces the binary is read again and
//! a binary unchanged costs one `stat`.
//!
//! Every verb acpmux runs is in [`CALLED_VERBS`]; `spec/peer-verbs.json` says, per verb, whether
//! the oldest `cmux-tui` acpmux supports serves it or acpmux gates it here. The detector
//! (`peer_verbs_tests.rs`) fails a verb added to acpmux's calls without either.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime};

/// A `cmux-tui` verb acpmux runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Verb {
    /// The words acpmux puts after the binary, as one string (`"chief acp"`).
    pub name: &'static str,
    /// The argv after the binary that prints the help listing it.
    pub help: &'static [&'static str],
    /// What that help prints when the verb is served.
    pub needle: &'static str,
}

/// The Chief harness (`config/discover.rs` `add_chief`).
pub const CHIEF_ACP: Verb =
    Verb { name: "chief acp", help: &["chief", "--help"], needle: "chief acp" };
/// A project MCP server started once the checkout is in (`agent_tools/project_mcp.rs`).
pub const REPO_MCP_LAZY: Verb =
    Verb { name: "repo mcp-lazy", help: &["repo", "mcp-lazy", "--help"], needle: "mcp-lazy" };

/// Every `cmux-tui` verb acpmux runs. A new call adds its verb here and to
/// `spec/peer-verbs.json`, or the detector fails.
pub const CALLED_VERBS: &[Verb] = &[CHIEF_ACP, REPO_MCP_LAZY];

/// The JSON-RPC error code of a start refused for [`PeerNeedsUpdate`] (its data names `peer`,
/// `verb` and `path`), so a client shows "update cmux" instead of a failed start.
pub const PEER_NEEDS_UPDATE: i64 = -32060;

/// How long a help read may take before the verb counts as missing.
const PROBE_BOUND: Duration = Duration::from_secs(5);

/// The installed peer lacks a verb acpmux runs: the peer needs an update.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PeerNeedsUpdate {
    pub peer: &'static str,
    pub verb: &'static str,
    pub path: PathBuf,
}

impl PeerNeedsUpdate {
    pub fn message(&self) -> String {
        format!(
            "{} at {} needs an update: it has no `{}` verb, which this acpmux runs. Update both together (`acpmux host self-update`, or update the cmux app).",
            self.peer,
            self.path.display(),
            self.verb
        )
    }
}

impl std::fmt::Display for PeerNeedsUpdate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message())
    }
}

type Identity = (PathBuf, u64, Option<SystemTime>);

fn identity(path: &Path) -> Option<Identity> {
    let meta = std::fs::metadata(path).ok()?;
    Some((path.to_path_buf(), meta.len(), meta.modified().ok()))
}

static SERVED: Mutex<Option<HashMap<(Identity, &'static str), bool>>> = Mutex::new(None);

/// Whether the `cmux-tui` at `cli` serves `verb`, read once per binary identity. A binary that
/// cannot be read counts as serving it: the start goes ahead and fails as it did.
pub fn served(cli: &Path, verb: Verb) -> bool {
    served_by(cli, verb, &probe)
}

pub(crate) fn served_by(cli: &Path, verb: Verb, probe: &dyn Fn(&Path, Verb) -> bool) -> bool {
    let Some(id) = identity(cli) else { return true };
    let key = (id, verb.name);
    if let Some(known) =
        SERVED.lock().unwrap_or_else(|e| e.into_inner()).as_ref().and_then(|m| m.get(&key))
    {
        return *known;
    }
    let ok = probe(cli, verb);
    if !ok {
        tracing::warn!(peer = "cmux-tui", verb = verb.name, path = %cli.display(), "peer needs update: the installed cmux-tui has no `{}` verb", verb.name);
    }
    SERVED.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert_default().insert(key, ok);
    ok
}

/// `cli VERB.help…` exits 0 within [`PROBE_BOUND`] and prints `verb.needle`.
pub fn probe(cli: &Path, verb: Verb) -> bool {
    let child = Command::new(cli)
        .args(verb.help)
        .env("CMUX_NO_UPDATE_CHECK", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn();
    let Ok(mut child) = child else { return false };
    let start = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if start.elapsed() < PROBE_BOUND => {
                std::thread::sleep(Duration::from_millis(10))
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return false;
            }
        }
    }
    let Ok(out) = child.wait_with_output() else { return false };
    let text =
        format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
    out.status.success() && text.contains(verb.needle)
}

/// The verb of [`CALLED_VERBS`] an argv runs on a `cmux-tui`, if it runs one: its first word
/// is a file named `cmux-tui` or `cmux` and the next words are the verb's.
pub fn called_verb(argv: &[String]) -> Option<(PathBuf, Verb)> {
    let (program, rest) = argv.split_first()?;
    let name = Path::new(program).file_name()?.to_str()?;
    if name != "cmux-tui" && name != "cmux" {
        return None;
    }
    CALLED_VERBS.iter().copied().find_map(|verb| {
        let words: Vec<&str> = verb.name.split(' ').collect();
        let matches = rest.len() >= words.len() && rest.iter().zip(&words).all(|(a, b)| a == b);
        matches.then(|| (PathBuf::from(program), verb))
    })
}

/// A start whose argv runs a `cmux-tui` verb the installed one lacks: why it is not started.
/// Whether `cli` serves [`REPO_MCP_LAZY`]; shaped for `Option::filter` on the found binary. A
/// cmux-tui without it counts as none, so project MCP servers start at once (logged once).
pub fn serves_mcp_lazy(cli: &impl AsRef<Path>) -> bool {
    served(cli.as_ref(), REPO_MCP_LAZY)
}

pub fn check_argv(argv: &[String]) -> Result<(), PeerNeedsUpdate> {
    check_argv_by(argv, &probe)
}

pub(crate) fn check_argv_by(
    argv: &[String],
    probe: &dyn Fn(&Path, Verb) -> bool,
) -> Result<(), PeerNeedsUpdate> {
    let Some((cli, verb)) = called_verb(argv) else { return Ok(()) };
    if served_by(&cli, verb, probe) {
        Ok(())
    } else {
        Err(PeerNeedsUpdate { peer: "cmux-tui", verb: verb.name, path: cli })
    }
}

#[cfg(test)]
#[path = "peer_verbs_tests.rs"]
mod tests;
