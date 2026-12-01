//! Who asked for an update that restarts a host's daemon.
//!
//! A host's daemon was swapped four times in one morning by updates pushed from other machines,
//! and nothing on the host said who asked: the daemon's swap line named only the replaced path,
//! and neither `host update` nor the swap wrote a row to the host's restart ledger file.
//!
//! - The updater ([`UpdateCaller::this`]) writes a caller record on the host before it installs
//!   the build: `~/.acpmux/update.caller` ([`CALLER_FILE`]), beside the restart stamp, with the
//!   asking host, the tool (`host update`, `host self-update`, the self-update timer), the session
//!   it runs in when known, and the builds it goes from and to ([`UpdateCaller::stamp_script`]).
//!   Its restart appends a ledger row there too ([`UpdateCaller::ledger_script`]).
//! - The daemon's swap (`daemon/exe_swap.rs`) reads a record written within [`FRESH`] and names
//!   its caller in the swap's log line and in a ledger row ([`swap_note`], [`record`]).
//!
//! An older updater writes no record, so the swap names "caller unknown" ([`UNKNOWN`]) and goes
//! on. A record or a ledger that cannot be written or read never stops an update or a swap: they
//! are evidence, not locks.

// The swap that reads the record runs only where the daemon watches its executable.
#![cfg_attr(not(any(target_os = "linux", target_os = "macos")), allow(dead_code))]

use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

/// The caller record, in `~/.acpmux` beside `update.restarted`.
pub(crate) const CALLER_FILE: &str = "update.caller";
/// The host's restart ledger file, under `$HOME`: one JSON row per restart, `t` first.
pub(crate) const LEDGER: &str = ".local/state/acpmux-restarts.jsonl";
/// What a swap with no fresh caller record names.
pub(crate) const UNKNOWN: &str = "caller unknown";
/// The self-update timer's own name for itself.
pub(crate) const TIMER: &str = "self-update timer";
/// A caller record older than this is another update's: the swap names no caller from it.
// timeout: not a deadline; an install and its swap land within seconds of the record.
pub(crate) const FRESH: Duration = Duration::from_secs(600);

/// One update's caller, as the updater knows it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct UpdateCaller {
    /// The machine that asked (its short host name), or how it reached this one.
    pub host: String,
    /// `host update`, `host self-update`, or [`TIMER`].
    pub tool: String,
    /// The acpmux session the command ran in, when it ran in one.
    pub session: Option<String>,
    /// The build that ran before, when the host answered with one.
    pub from: Option<String>,
    /// The build installed.
    pub to: Option<String>,
}

impl UpdateCaller {
    /// This process as an update's caller: `local` when it updates this machine (the
    /// self-update), else a push to another host.
    pub(crate) fn this(local: bool, from: Option<&str>, to: Option<&str>) -> Self {
        let env = |k: &str| std::env::var(k).ok().filter(|v| !v.trim().is_empty());
        Self::from_env(local, &short(&crate::hand::pair::hostname()), env, from, to)
    }

    /// [`Self::this`] with its environment and host name given.
    pub(crate) fn from_env(
        local: bool,
        hostname: &str,
        env: impl Fn(&str) -> Option<String>,
        from: Option<&str>,
        to: Option<&str>,
    ) -> Self {
        let session = env("ACPMUX_SESSION_NAME").or_else(|| env("ACPMUX_SESSION_ID"));
        let ssh_from =
            env("SSH_CONNECTION").and_then(|c| c.split_whitespace().next().map(str::to_owned));
        let (host, tool) = match (local, ssh_from) {
            // Another machine ran this machine's self-update over ssh.
            (true, Some(peer)) => (format!("ssh from {peer}"), "host self-update".to_owned()),
            // The timer's unit (systemd gives every service run an INVOCATION_ID), no session.
            (true, None) if session.is_none() && env("INVOCATION_ID").is_some() => {
                (hostname.to_owned(), TIMER.to_owned())
            }
            (true, None) => (hostname.to_owned(), "host self-update".to_owned()),
            (false, _) => (hostname.to_owned(), "host update".to_owned()),
        };
        Self { host, tool, session, from: from.map(str::to_owned), to: to.map(str::to_owned) }
    }

    /// The caller in a line's words: "host-a host update (session s1)", or [`TIMER`] alone.
    pub(crate) fn who(&self) -> String {
        let mut who = if self.tool == TIMER {
            TIMER.to_owned()
        } else {
            format!("{} {}", self.host, self.tool).trim().to_owned()
        };
        if let Some(s) = &self.session {
            who.push_str(&format!(" (session {s})"));
        }
        who
    }

    /// "from B1 to B2", each build as known.
    pub(crate) fn builds(&self) -> String {
        let b = |v: &Option<String>| v.clone().unwrap_or_else(|| "an unknown build".into());
        format!("from {} to {}", b(&self.from), b(&self.to))
    }

    fn json(&self) -> Value {
        json!({"host": self.host, "tool": self.tool, "session": self.session,
               "from": self.from, "to": self.to})
    }

    fn parse(text: &str) -> Option<Self> {
        let v: Value = serde_json::from_str(text.trim()).ok()?;
        let s = |k: &str| v.get(k).and_then(Value::as_str).map(str::to_owned);
        Some(Self {
            host: s("host")?,
            tool: s("tool")?,
            session: s("session"),
            from: s("from"),
            to: s("to"),
        })
    }

    /// Shell that writes this record on the host: owner-only, beside and renamed.
    pub(crate) fn stamp_script(&self) -> String {
        let file = format!("{}/{CALLER_FILE}", crate::cli::hosts::REMOTE_HOME);
        let body = crate::run_elsewhere::shell_quote(&self.json().to_string());
        format!(
            "(mkdir -p {} && umask 077 && printf '%s\\n' {body} > {file}.$$ && mv -f {file}.$$ {file})",
            crate::cli::hosts::REMOTE_HOME
        )
    }

    /// `before` (the restart stamp), then this update's ledger row on host `slot`.
    pub(crate) fn after_restart(&self, slot: &str, before: String) -> String {
        format!("{before}; {}", self.ledger_script(slot, "host update restart"))
    }

    /// Shell that appends this update's ledger row on the host (its clock): `slot` is the host
    /// as the updater names it, `step` what restarted.
    pub(crate) fn ledger_script(&self, slot: &str, step: &str) -> String {
        let rest = row_rest(&short(slot), step, &self.who(), &self.builds());
        let rest = crate::run_elsewhere::shell_quote(&rest);
        format!(
            "(mkdir -p ~/.local/state && printf '{{\"t\": %s, \"at\": \"%s\", %s}}\\n' \"$(date +%s)\" \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\" {rest} >> ~/{LEDGER}) 2>/dev/null"
        )
    }
}

fn short(host: &str) -> String {
    host.split('.').next().unwrap_or_default().to_lowercase()
}

/// A row's fields after `t` and `at`, in the ledger's order and spacing.
fn row_rest(slot: &str, step: &str, who: &str, why: &str) -> String {
    let w = |s: &str, n: usize| -> String {
        let words = s.split_whitespace().collect::<Vec<_>>().join(" ");
        Value::String(words.chars().take(n).collect()).to_string()
    };
    format!(
        "\"slot\": {}, \"step\": {}, \"who\": {}, \"why\": {}",
        Value::String(slot.to_owned()),
        Value::String(step.to_owned()),
        w(who, 120),
        w(why, 200)
    )
}

/// The caller of an update of host `host` (`localhost`: this machine, the self-update), going
/// from the build it runs to the one installed.
pub(crate) fn of(host: &str, (from, to): (&Option<String>, &Option<String>)) -> UpdateCaller {
    UpdateCaller::this(host == "localhost", from.as_deref(), to.as_deref())
}

/// The caller record in `acpmux` (the daemon's acpmux home) when written within [`FRESH`] of
/// `now`.
pub(crate) fn read(acpmux: &Path, now: SystemTime) -> Option<UpdateCaller> {
    let path = acpmux.join(CALLER_FILE);
    let age =
        now.duration_since(std::fs::metadata(&path).ok()?.modified().ok()?).unwrap_or_default();
    if age > FRESH {
        return None;
    }
    UpdateCaller::parse(&std::fs::read_to_string(&path).ok()?)
}

/// The swap's words for its caller: "asked by host-a host update (session s1), from B1 to B2",
/// or "caller unknown" when no fresh record names one.
pub(crate) fn swap_note(caller: Option<&UpdateCaller>) -> String {
    match caller {
        Some(c) => format!("asked by {}, {}", c.who(), c.builds()),
        None => UNKNOWN.to_owned(),
    }
}

/// The host's ledger file under `home`.
pub(crate) fn ledger_path(home: &Path) -> PathBuf {
    home.join(LEDGER)
}

/// Append one ledger row for a restart on this host, just before it; a write that fails stops
/// nothing. Returns the row written (or that would have been).
pub(crate) fn record(
    home: &Path,
    step: &str,
    caller: Option<&UpdateCaller>,
    why: &str,
    now: SystemTime,
) -> String {
    let t = now.duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or_default();
    let at = chrono::DateTime::<chrono::Utc>::from(now).format("%Y-%m-%dT%H:%M:%SZ");
    let who = caller.map_or_else(|| UNKNOWN.to_owned(), UpdateCaller::who);
    let why = match caller {
        Some(c) => format!("{why}; {}", c.builds()),
        None => why.to_owned(),
    };
    let slot = short(&crate::hand::pair::hostname());
    let line = format!("{{\"t\": {t}, \"at\": \"{at}\", {}}}", row_rest(&slot, step, &who, &why));
    let path = ledger_path(home);
    let _ = (|| -> std::io::Result<()> {
        use std::io::Write as _;
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(&path)?;
        writeln!(f, "{line}")
    })();
    line
}

/// `acpmux machine update-caller`, run by an updater about to replace this machine's acpmux
/// executable (the app's, before Sparkle installs): leave its caller record in every acpmux home
/// here the swap may read ([`homes`]) and print the homes written. Evidence, never a gate: a home
/// that cannot be written is skipped.
pub(crate) fn stamp_here(
    tool: String,
    from: Option<String>,
    to: Option<String>,
    json_out: bool,
) -> anyhow::Result<()> {
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.trim().is_empty());
    let caller = UpdateCaller {
        host: short(&crate::hand::pair::hostname()),
        tool,
        session: env("ACPMUX_SESSION_NAME").or_else(|| env("ACPMUX_SESSION_ID")),
        from,
        to,
    };
    let chief_root = env("CMUX_NEXT_CHIEF_ROOT").map(PathBuf::from).or_else(|| {
        dirs::home_dir().map(|u| cmux_agent_pane_policy::build_identity::chief_homes_root(&u))
    });
    let written = write_homes(&caller, &homes(&crate::config::home(), chief_root.as_deref()));
    if json_out {
        println!("{}", json!({"caller": caller.json(), "homes": written}));
    } else {
        for home in &written {
            println!("{}", home.display());
        }
    }
    Ok(())
}

/// The acpmux homes a swap of this machine's acpmux may read its record from, each once: this
/// build's (`ACPMUX_HOME`, else the build's own) and each existing Chief's under `chief_root`.
pub(crate) fn homes(own: &Path, chief_root: Option<&Path>) -> Vec<PathBuf> {
    let mut chiefs: Vec<PathBuf> = chief_root
        .and_then(|root| std::fs::read_dir(root).ok())
        .into_iter()
        .flatten()
        .filter_map(|e| Some(e.ok()?.path().join("acpmux")))
        .filter(|p| p.is_dir() && p != own)
        .collect();
    chiefs.sort();
    std::iter::once(own.to_owned()).chain(chiefs).collect()
}

/// Write `caller`'s record into each home (owner-only, beside and renamed); a home that cannot
/// be written is skipped. Returns the homes written.
pub(crate) fn write_homes(caller: &UpdateCaller, homes: &[PathBuf]) -> Vec<PathBuf> {
    let body = format!("{}\n", caller.json());
    homes
        .iter()
        .filter(|home| {
            (|| -> std::io::Result<()> {
                std::fs::create_dir_all(home)?;
                let tmp = home.join(format!("{CALLER_FILE}.{}", std::process::id()));
                std::fs::write(&tmp, &body)?;
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt as _;
                    std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600))?;
                }
                std::fs::rename(&tmp, home.join(CALLER_FILE))
            })()
            .is_ok()
        })
        .cloned()
        .collect()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "update_caller_tests.rs"]
mod tests;
