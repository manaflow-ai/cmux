//! `acpmux host update`: push this build (or `--binary-dir`'s) to ssh peers, verify, roll back.
//! See `hosts.rs` (scripts), `host_migrate.rs`, `host_lock.rs`, `host_self_update.rs` (local).

use super::host_auto_update::take_auto_update_off;
use super::host_hold::{Holds, holds_path, now_ms};
use super::{
    IN_PLACE, LockLost, MIGRATING, NEWER_INSTALLED, NewerInstalled, OLD_SYSTEMD_UNITS, REFUSED,
    REMOTE_HOME, RESTORE_PREV, Remote, RemoteOut, RestartWindow, SYSTEMD_UNIT, SshRemote,
    connect_peer, daemon_unit, launchd_reload, linux_restart, lock_updates, migrate, migrate_back,
    old_unit_check, push_update, run, ssh_host,
};
use crate::cli::output::print_json;
use crate::client::Client;
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::process::Child;
use std::sync::Arc;

#[path = "host_self_update.rs"]
mod host_self_update;
pub(crate) use host_self_update::watch::run as watch_channel;
pub(crate) use host_self_update::{Channel, channel_url, self_update};

/// [`launchd_reload`], then [`super::LAUNCHD_START_GRACE`] (2 s) so status is not the old daemon's.
fn launchd_restart() -> String {
    format!("{} && sleep 2", launchd_reload(true))
}

/// Prefix of every [`update_peer`] script: reads home and socket from `acpmux.service` and its
/// drop-ins (`host_migrate.rs` writes `10-migrated.conf`), replacing the inherited pair if the
/// unit sets either, so ssh and `acpmux-update.service` reach the unit's daemon. Re-read per
/// script so a new drop-in counts. `ACPMUX_UPDATE_RESTART_WINDOW_SECS` sets `$acpmux_rw`.
///
/// `systemctl show -p Environment --value` shell-quotes words (`\"`, `\\`, `\$`, `` \` ``);
/// `acpmux_word` splits them as `sh` does, without expansion.
const SERVICE_ENV: &str = r#"acpmux_env=$(command -v systemctl >/dev/null 2>&1 && systemctl --user show acpmux.service -p Environment --value 2>/dev/null)
acpmux_char() { acpmux_c=${acpmux_env%"${acpmux_env#?}"}; acpmux_env=${acpmux_env#?}; }
acpmux_word() {
  acpmux_w=; acpmux_q=; acpmux_any=
  while [ -n "$acpmux_env" ]; do
    acpmux_char
    if [ "$acpmux_q" = "'" ]; then
      if [ "$acpmux_c" = "'" ]; then acpmux_q=; else acpmux_w=$acpmux_w$acpmux_c; fi
    elif [ "$acpmux_q" = '"' ]; then
      case $acpmux_c in '"') acpmux_q= ;; '\') acpmux_char; acpmux_w=$acpmux_w$acpmux_c ;; *) acpmux_w=$acpmux_w$acpmux_c ;; esac
    else
      case $acpmux_c in
        ' '|'	') [ -z "$acpmux_any" ] || return 0 ;;
        "'"|'"') acpmux_q=$acpmux_c; acpmux_any=1 ;;
        '\') acpmux_char; acpmux_w=$acpmux_w$acpmux_c; acpmux_any=1 ;;
        *) acpmux_w=$acpmux_w$acpmux_c; acpmux_any=1 ;;
      esac
    fi
  done
  [ -n "$acpmux_any" ]
}
acpmux_set=; acpmux_h=; acpmux_s=; acpmux_rw=
while acpmux_word; do case $acpmux_w in ACPMUX_HOME=?*) acpmux_h=${acpmux_w#ACPMUX_HOME=}; acpmux_set=1 ;; ACPMUX_SOCKET=?*) acpmux_s=${acpmux_w#ACPMUX_SOCKET=}; acpmux_set=1 ;; ACPMUX_UPDATE_RESTART_WINDOW_SECS=?*) acpmux_rw=${acpmux_w#ACPMUX_UPDATE_RESTART_WINDOW_SECS=} ;; esac; done
if [ -n "$acpmux_set" ]; then
  unset ACPMUX_HOME ACPMUX_SOCKET
  if [ -n "$acpmux_h" ]; then export ACPMUX_HOME="$acpmux_h"; fi
  if [ -n "$acpmux_s" ]; then export ACPMUX_SOCKET="$acpmux_s"; fi
fi
"#;

/// A host whose every script starts with [`SERVICE_ENV`].
pub(crate) struct ServiceEnv<'a>(pub(crate) &'a dyn Remote);

impl Remote for ServiceEnv<'_> {
    fn host(&self) -> &str {
        self.0.host()
    }

    fn exec(&self, script: &str, stdin: Option<&[u8]>) -> Result<RemoteOut> {
        self.0.exec(&format!("{SERVICE_ENV}{script}"), stdin)
    }

    fn push(&self, local: &Path, remote: &str) -> Result<()> {
        self.0.push(local, remote)
    }

    fn spawn(&self, script: &str) -> Result<Child> {
        self.0.spawn(script)
    }
}

/// Waits up to 20 s for a daemon; prints last status.
const AWAIT_DAEMON: &str = r#"i=0; while :; do s=$(~/.local/bin/acpmux --json daemon status 2>/dev/null); case "$s" in *'"pid":'*) break;; esac; [ "$i" -ge 30 ] && break; i=$((i+1)); sleep 1; done; printf '%s\n' "$s""#;

/// Time a restarted pushed build must keep answering as one process ([`settle_verdict`]),
/// else rollback and mark. 2026-11-28: builds answered `daemon status`, then parked all
/// runtime workers 2-9 s later (inbox restore took a std mutex its caller held); every host
/// kept them: placement died fleet-wide.
const SETTLE_SECS: u64 = 30;
/// Sets [`SETTLE_SECS`] for one run (0: off).
pub(crate) const SETTLE_ENV: &str = "ACPMUX_UPDATE_SETTLE_SECS";

/// Tests default to 0 (off).
fn settle_secs() -> u64 {
    std::env::var(SETTLE_ENV).ok().and_then(|v| v.trim().parse().ok()).unwrap_or(if cfg!(test) {
        0
    } else {
        SETTLE_SECS
    })
}

/// A wedged daemon's CLI gives up its hello: `"running": false`.
fn settle_script(secs: u64) -> String {
    format!("sleep {secs}; ~/.local/bin/acpmux --json daemon status 2>/dev/null")
}

/// Why `again` is not the same process as `first`, or None.
fn settle_verdict(first: &str, again: &str, secs: u64) -> Option<String> {
    let pid = |s: &str| {
        serde_json::from_str::<Value>(s.trim())
            .ok()
            .and_then(|v| v.get("pid").and_then(Value::as_u64))
    };
    match (pid(first), pid(again)) {
        (Some(a), Some(b)) if a == b => None,
        (Some(a), Some(b)) => Some(format!(
            "the restarted daemon (pid {a}) was gone {secs} s after its first answer (pid {b} answers)"
        )),
        _ => Some(format!(
            "the restarted daemon answered, then did not {secs} s later (a wedged runtime answers nothing)"
        )),
    }
}

/// Splits [`probe_script`]'s parts; own line, after an empty one.
const PROBE_SPLIT: &str = "ACPMUX_PROBE";

/// Marks a cmux Cloud VM; its daemon is `cmux link machine update`'s unless
/// [`cloud_vm_check`] says acpmux's.
pub(crate) const CLOUD_VM_MARK: &str = "/etc/cmux/vm-kind";

/// `~/.config/systemd/user/acpmux.service` as a path under the user's home.
pub(crate) const OWN_UNIT: &str = ".config/systemd/user/acpmux.service";

/// A unit `host setup` wrote, from this build or an earlier one.
pub(crate) fn is_own_unit(text: &[u8]) -> bool {
    std::iter::once(SYSTEMD_UNIT).chain(OLD_SYSTEMD_UNITS).any(|unit| unit.as_bytes() == text)
}

/// `$acpmux_cloud` = 1 on a Cloud VM ([`CLOUD_VM_MARK`]) whose daemon is cmux's, else empty.
/// Fleet lane-host VMs (2026-10-30) also run acpmux's `acpmux.service`, which cmux never
/// updates: it is acpmux's when the unit is a regular file with acpmux's text and the
/// answering daemon is its main process. Sets `$p`, `$u` as [`daemon_unit`].
pub(crate) fn cloud_vm_check() -> String {
    format!(
        r#"acpmux_cloud=
if [ -e {CLOUD_VM_MARK} ]; then acpmux_cloud=1
{old}acpmux_f=$HOME/{OWN_UNIT}
if [ -f "$acpmux_f" ] && [ ! -L "$acpmux_f" ]; then acpmux_is_old "$acpmux_f"
if [ -z "$acpmux_ours" ] && cmp -s - "$acpmux_f" <<'ACPMUX_UNIT'
{SYSTEMD_UNIT}ACPMUX_UNIT
then acpmux_ours=yes; fi
if [ -n "$acpmux_ours" ]; then
{daemon}[ "$u" != acpmux.service ] || acpmux_cloud=
fi; fi; fi
"#,
        old = old_unit_check(),
        daemon = daemon_unit(),
    )
}

/// What [`probe_script`] prints on a cmux Cloud VM ([`CLOUD_VM_MARK`]).
const CLOUD_VM: &str = "ACPMUX_CLOUD_VM";

/// Prefix: why a cmux app owns acpmux.
const APP_MANAGED: &str = "ACPMUX_APP_MANAGED=";

/// Prints [`APP_MANAGED`] when the cmux app owns acpmux: `~/.local/bin/acpmux` links into a
/// `.app`, or `com.cmux.acpmux.daemon.<hash>` exists without `com.acpmux.daemon`. Updating
/// would break the link and find no job (cosmic-gray, 2026-10-31).
const APP_MANAGED_CHECK: &str = r#"acpmux_app=; acpmux_l=$(readlink "$HOME/.local/bin/acpmux" 2>/dev/null) && case "$acpmux_l" in *.app/*) acpmux_app="~/.local/bin/acpmux links into $acpmux_l";; esac
if [ -z "$acpmux_app" ] && [ ! -e "$HOME/Library/LaunchAgents/com.acpmux.daemon.plist" ]; then for acpmux_f in "$HOME"/Library/LaunchAgents/com.cmux.acpmux.daemon.*.plist; do [ -e "$acpmux_f" ] && { acpmux_app="launchd runs the daemon as ${acpmux_f##*/}"; break; }; done; fi
[ -z "$acpmux_app" ] || echo "ACPMUX_APP_MANAGED=$acpmux_app"
"#;

/// Prefix: the app's acpmux path.
const APP_HELD: &str = "ACPMUX_APP_HELD=";
/// The `reason` of a `current` update on such a Mac.
const APP_HELD_REASON: &str = "appHeld";

/// [`APP_HELD`]: `com.acpmux.daemon` runs a present app-bundled acpmux (`daemon_service.rs`
/// `launchd_program`), which updates with the app; a restart would fail the check. The
/// fallback `~/.local/bin/acpmux` still updates.
const APP_HELD_CHECK: &str = r#"acpmux_held=$(sed -n 's|.*<string>\([^<]*\.app/Contents/Resources/bin/acpmux\)</string>.*|\1|p' "$HOME/Library/LaunchAgents/com.acpmux.daemon.plist" 2>/dev/null | head -n 1 | sed 's/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g')
if [ -n "$acpmux_held" ] && [ -x "$acpmux_held" ]; then echo "ACPMUX_APP_HELD=$acpmux_held"; fi
"#;

/// Prefix so a login banner isn't read.
const UNAME: &str = "ACPMUX_UNAME=";

/// Read before any change: `uname -sm`, Cloud VM, daemon status, `if_idle` sessions (only of a
/// running daemon: `ls` starts one), unit move ([`migrate`] dry), restart window (unless `now`).
fn probe_script(if_idle: bool, now: bool) -> String {
    let ls = if if_idle {
        r#"case "$s" in *'"pid":'*) ~/.local/bin/acpmux --json ls 2>/dev/null;; esac"#
    } else {
        ":"
    };
    format!(
        "echo \"{UNAME}$(uname -sm)\"\nacpmux_nw={}\n{}if acpmux_window; then echo \"{WINDOW}$acpmux_why\"; fi\n{}[ -z \"$acpmux_cloud\" ] || echo {CLOUD_VM}\n{APP_MANAGED_CHECK}{APP_HELD_CHECK}echo; echo {PROBE_SPLIT}\ns=$(~/.local/bin/acpmux --json daemon status 2>/dev/null); printf '%s\\n' \"$s\"; echo; echo {PROBE_SPLIT}\n{ls}\necho; echo {PROBE_SPLIT}\n{}{}",
        u8::from(now),
        restart_window_check(),
        cloud_vm_check(),
        daemon_unit(),
        migrate(true)
    )
}

/// Starts [`probe_script`]'s line with why the restart window holds the daemon.
const WINDOW: &str = "ACPMUX_WINDOW=";

/// In [`REMOTE_HOME`]: host `date +%s` of the last daemon restart by any updater (timer,
/// `host update`, `host setup`, app); read under the lock so [`restart_window_check`] spans all.
pub(crate) const RESTART_STAMP: &str = "update.restarted";

/// One update restart per window: a 2 vCPU host (2026-11-15) restarted 13 times in 160 min,
/// each waking every harness. Inside it: `busy`, `restartWindow`.
pub(crate) const RESTART_WINDOW_SECS: u64 = 60 * 60;

/// Window in seconds (0: off); else unit's, then shell's [`RESTART_WINDOW_ENV`].
pub(crate) const RESTART_WINDOW_FILE: &str = "update.restart-window";

/// Window seconds; 0: off.
pub(crate) const RESTART_WINDOW_ENV: &str = "ACPMUX_UPDATE_RESTART_WINDOW_SECS";

/// The reason code of an update the restart window left alone.
pub(crate) const RESTART_WINDOW: &str = "restartWindow";

/// Defines `acpmux_window`: true (why in `$acpmux_why`) if an update restarted the running
/// daemon within the window ([`RESTART_STAMP`], host clock); `acpmux_window_refuses` also
/// prints [`REFUSED`] [`RESTART_WINDOW`] on stderr. Window: [`RESTART_WINDOW_FILE`], unit's
/// [`RESTART_WINDOW_ENV`], shell's, else [`RESTART_WINDOW_SECS`]. `$acpmux_nw` 1 skips it;
/// a future stamp expires; a loading daemon (live `daemon.lock` pid) is held, a stopped one
/// not. Rollback never runs it.
pub(crate) fn restart_window_check() -> String {
    format!(
        r#"acpmux_window() {{
  [ "${{acpmux_nw-}}" != 1 ] || return 1
  acpmux_rs=$(cat {REMOTE_HOME}/{RESTART_STAMP} 2>/dev/null | tr -cd '0-9'); [ -n "$acpmux_rs" ] || return 1
  acpmux_now=$(date +%s); [ "$acpmux_rs" -le "$acpmux_now" ] || return 1
  acpmux_ws=$(cat {REMOTE_HOME}/{RESTART_WINDOW_FILE} 2>/dev/null | tr -cd '0-9')
  [ -n "$acpmux_ws" ] || acpmux_ws=$(printf '%s' "${{acpmux_rw-}}" | tr -cd '0-9')
  [ -n "$acpmux_ws" ] || acpmux_ws=$(printf '%s' "${{{RESTART_WINDOW_ENV}-}}" | tr -cd '0-9')
  [ -n "$acpmux_ws" ] || acpmux_ws={RESTART_WINDOW_SECS}
  acpmux_age=$((acpmux_now - acpmux_rs)); [ "$acpmux_age" -lt "$acpmux_ws" ] || return 1
  acpmux_up= acpmux_st=
  case "$("$HOME/.local/bin/acpmux" --json daemon status 2>/dev/null)" in *'"pid": null'*|*'"pid":null'*) ;; *'"pid":'*) acpmux_up=1;; esac
  if [ -z "$acpmux_up" ]; then
    # Not answering is not "not running": a daemon still loading its sessions holds daemon.lock
    # before it answers (a fleet lane VM, 2026-11-28: ~270 sessions, 8+ min; every pass restarted it).
    acpmux_dp=$(head -n 1 {REMOTE_HOME}/daemon.lock 2>/dev/null | tr -cd '0-9')
    [ -n "$acpmux_dp" ] && kill -0 "$acpmux_dp" 2>/dev/null || return 1
    acpmux_st="; its daemon (pid $acpmux_dp) is still starting"
  fi
  acpmux_nx=$((acpmux_rs + acpmux_ws))
  # The case stays out of a $( ): the macOS sh (bash 3.2) refuses the whole script otherwise.
  case "$(uname -s 2>/dev/null)" in Linux*) acpmux_nt=$(date -u -d "@$acpmux_nx" +%H:%MZ 2>/dev/null);; *) acpmux_nt=$(date -u -r "$acpmux_nx" +%H:%MZ 2>/dev/null);; esac
  [ -n "$acpmux_nt" ] || acpmux_nt='?'
  acpmux_why="restart window: last update restart $((acpmux_age / 60)) min ago${{acpmux_st-}}; next after $acpmux_nt (--now restarts it now)"
}}
acpmux_window_refuses() {{
  acpmux_window || return 1
  echo "{REFUSED}{RESTART_WINDOW}"
  echo "$acpmux_why" >&2
}}
"#
    )
}

/// Atomic, owner-only, host clock.
pub(crate) fn stamp_restart() -> String {
    let stamp = format!("{REMOTE_HOME}/{RESTART_STAMP}");
    format!("(umask 077 && date +%s > {stamp}.$$ && mv -f {stamp}.$$ {stamp})")
}

/// A peer as [`probe_script`] found it.
#[derive(Debug)]
struct Probe {
    /// `uname -sm`, e.g. `Linux x86_64`.
    uname: String,
    /// The host is a cmux Cloud VM ([`CLOUD_VM_MARK`]).
    cloud_vm: bool,
    /// Why the cmux app owns the host's acpmux ([`APP_MANAGED_CHECK`]).
    app_managed: Option<String>,
    /// The cmux app's acpmux the LaunchAgent runs ([`APP_HELD_CHECK`]).
    app_held: Option<String>,
    /// The running daemon's build; None when none answers.
    build: Option<String>,
    /// Busy sessions bar the caller's turn; None: unreadable.
    busy: Option<Vec<String>>,
    /// Why its hand-written unit cannot be moved: a reason code and a message.
    refused: Option<(String, String)>,
    /// Why the host's restart window holds its daemon ([`restart_window_check`]).
    window: Option<String>,
}

impl Probe {
    /// None: ssh failed. `caller` counts on other daemons.
    fn parse(out: &RemoteOut, caller: Option<&Caller>) -> Option<Probe> {
        let mut parts = vec![String::new()];
        for line in out.stdout.lines() {
            if line == PROBE_SPLIT {
                parts.push(String::new());
            } else if let Some(part) = parts.last_mut() {
                part.push_str(line);
                part.push('\n');
            }
        }
        if parts.len() < 4 {
            return None;
        }
        let build = answering_build(&parts[1]);
        let replied = serde_json::from_str::<Value>(parts[1].trim()).is_ok();
        let busy = match (&build, replied) {
            (Some(_), _) => {
                let instance = serde_json::from_str::<Value>(parts[1].trim())
                    .ok()
                    .and_then(|v| v.get("personInstance")?.as_str().map(str::to_owned));
                let own = caller
                    .filter(|c| instance.as_deref() == Some(c.daemon.as_str()))
                    .map(|c| c.session.as_str());
                busy_sessions(&parts[2], own)
            }
            // A daemon that is not running runs no turn.
            (None, true) => Some(Vec::new()),
            (None, false) => None,
        };
        let refused = parts[3].lines().find_map(|l| l.strip_prefix(REFUSED)).map(|code| {
            let why = out.stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or(code);
            (code.to_owned(), why.trim().to_owned())
        });
        let cloud_vm = parts[0].lines().any(|l| l == CLOUD_VM);
        let app_managed =
            parts[0].lines().find_map(|l| l.strip_prefix(APP_MANAGED)).map(str::to_owned);
        let uname = parts[0].lines().find_map(|l| l.strip_prefix(UNAME)).unwrap_or_default();
        let uname = uname.trim().to_owned();
        let window = parts
            .first()
            .and_then(|p| p.lines().find_map(|l| l.strip_prefix(WINDOW)))
            .map(str::to_owned);
        let app_held = parts
            .first()
            .and_then(|p| p.lines().find_map(|l| l.strip_prefix(APP_HELD)))
            .map(str::to_owned);
        Some(Probe { uname, cloud_vm, app_managed, app_held, build, busy, refused, window })
    }
}

/// Why a restarted daemon's `abiRange` (`protocol/range.rs`) shares no wire ABI with this
/// build (N-1 rule), or None. It must still serve the replaced build's clients (app, peers),
/// so a gap rolls back like no answer. A daemon without the field is not judged.
pub(crate) fn abi_gap(status: &str) -> Option<String> {
    let v: Value = serde_json::from_str(status.trim()).ok()?;
    let range = v.get("abiRange")?;
    let field = |k: &str| range.get(k).and_then(Value::as_u64).and_then(|n| u32::try_from(n).ok());
    let (min, max) = (field("min")?, field("max")?);
    let theirs = crate::protocol::range::AbiRange { min: min.min(max), max };
    let ours = crate::protocol::range::AbiRange::ours();
    if ours.common(theirs).is_some() {
        return None;
    }
    Some(crate::protocol::range::incompatible(ours, theirs, "the restarted daemon").0)
}

fn answering_build(status: &str) -> Option<String> {
    let v: Value = serde_json::from_str(status.trim()).ok()?;
    v.get("pid").filter(|p| !p.is_null())?;
    Some(v.get("build").and_then(Value::as_str).unwrap_or_default().to_owned())
}

/// Sessions (not peers') in a turn or permission wait, from `acpmux --json ls`; None if not
/// a list. Skips `caller`'s turn (it runs the update), not its permissions.
pub fn busy_sessions(ls: &str, caller: Option<&str>) -> Option<Vec<String>> {
    let v: Value = serde_json::from_str(ls.trim()).ok()?;
    let busy = v
        .get("sessions")?
        .as_array()?
        .iter()
        .filter(|s| s.get("peer").is_none())
        .filter(|s| {
            let asks = s.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0;
            if caller.is_some() && s.get("sessionId").and_then(Value::as_str) == caller {
                return asks;
            }
            asks || !s.get("turn").unwrap_or(&Value::Null).is_null()
                || matches!(s.get("status").and_then(Value::as_str), Some("running" | "waiting"))
                // `starting`: a restart kills it. Older rows lack it: touched within 2 min counts.
                || match s.get("starting") {
                    Some(starting) => starting.as_bool() == Some(true),
                    None => ["updatedAt", "createdAt"].iter().any(|k| {
                        s.get(*k)
                            .and_then(Value::as_u64)
                            .is_some_and(|at| crate::store::now_ms().saturating_sub(at) < 120_000)
                    }),
                }
        })
        .map(|s| s.get("name").and_then(Value::as_str).unwrap_or("?").to_owned())
        .collect();
    Some(busy)
}

/// Release target for a `uname -sm` or `std::env::consts` OS and arch.
fn target_triple(os: &str, arch: &str) -> Option<&'static str> {
    match (os, arch) {
        ("Linux" | "linux", "x86_64" | "amd64") => Some("x86_64-unknown-linux-musl"),
        ("Linux" | "linux", "aarch64" | "arm64") => Some("aarch64-unknown-linux-musl"),
        ("Darwin" | "macos", "arm64" | "aarch64") => Some("aarch64-apple-darwin"),
        ("Darwin" | "macos", "x86_64") => Some("x86_64-apple-darwin"),
        _ => None,
    }
}

/// The target of a machine whose `uname -sm` is `uname`.
fn uname_target(uname: &str) -> Option<&'static str> {
    let mut words = uname.split_whitespace();
    target_triple(words.next()?, words.next()?)
}

/// The target this binary runs on.
fn local_target() -> Option<&'static str> {
    target_triple(std::env::consts::OS, std::env::consts::ARCH)
}

/// A build id's commit: same commit is same code (date, `+dirty` ignored); `nogit` has none.
fn build_commit(build: &str) -> Option<&str> {
    let hash = build.split_whitespace().next()?.split('+').next()?;
    (hash.len() >= 7 && hash != "nogit").then_some(hash)
}

/// Why `--keep-newer` keeps `running` over `pushing`: `+dirty` (an own build, kept even over a
/// binary with no build), or a later build day (self-update moved past it). No date: not newer.
fn keeps_over(running: &str, pushing: Option<&str>) -> Option<&'static str> {
    let head = running.split_whitespace().next()?;
    if head.contains("+dirty.") {
        return Some("ownBuild");
    }
    fn date(build: &str) -> Option<&str> {
        build.split_whitespace().nth(1).filter(|d| d.len() == 10)
    }
    match (date(running), pushing.and_then(date)) {
        (Some(running), Some(pushing)) if running > pushing => Some("newer"),
        _ => None,
    }
}

/// Whether two build ids name one commit (short hashes of two lengths too).
fn same_commit(a: &str, b: &str) -> bool {
    match (build_commit(a), build_commit(b)) {
        (Some(a), Some(b)) => a.starts_with(b) || b.starts_with(a),
        _ => false,
    }
}

/// The build id in `acpmux --version`'s `acpmux <version> (<build>)`.
fn version_build(version: &str) -> Option<&str> {
    let open = version.find('(')?;
    let close = version.rfind(')')?;
    version.get(open + 1..close)
}

/// A binary's build id, read from its bytes so other platforms' binaries are not run: the
/// `STAMP` (acpmux-build-id), else the first `<version> (<build id>)`, never rustc's own.
fn embedded_build(bytes: &[u8]) -> Option<String> {
    let mut first = None;
    let mut from = 0;
    while let Some(i) = bytes[from..].windows(2).position(|w| w == b" (") {
        let at = from + i;
        from = at + 2;
        if at == 0 || !bytes[at - 1].is_ascii_digit() {
            continue;
        }
        let rest = &bytes[from..bytes.len().min(from + 80)];
        let Some(end) = rest.iter().position(|&b| b == b')') else { continue };
        let Ok(text) = std::str::from_utf8(&rest[..end]) else { continue };
        if !is_build_id(text) {
            continue;
        }
        // The version before " (": back to the space (or other byte) before it.
        let prefix = bytes.get(..at).unwrap_or_default();
        let start = prefix
            .iter()
            .rposition(|&b| !(b.is_ascii_alphanumeric() || b == b'.' || b == b'-' || b == b'+'))
            .map_or(0, |p| p.saturating_add(1));
        let before = prefix.get(..start).unwrap_or_default();
        if before.ends_with(b"acpmux ") {
            return Some(text.to_owned());
        }
        if before.ends_with(b"rustc version ") || before.ends_with(b"rustc ") {
            continue;
        }
        first.get_or_insert_with(|| text.to_owned());
    }
    first
}

/// `<7-40 hex>[+dirty.<8 hex>] <YYYY-MM-DD>`, as build.rs writes it.
fn is_build_id(text: &str) -> bool {
    let Some((head, date)) = text.split_once(' ') else { return false };
    let (hash, dirty) = head.split_once('+').map_or((head, None), |(h, d)| (h, Some(d)));
    let hex = |s: &str| s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
    let date_ok = date.len() == 10
        && date
            .bytes()
            .enumerate()
            .all(|(i, b)| if i == 4 || i == 7 { b == b'-' } else { b.is_ascii_digit() });
    (7..=40).contains(&hash.len())
        && hex(hash)
        && dirty.is_none_or(|d| d.strip_prefix("dirty.").is_some_and(|fp| fp.len() == 8 && hex(fp)))
        && date_ok
}

/// What `host update` did on one peer: its row's `outcome`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Outcome {
    /// The daemon restarted on the pushed binary and answers with its build.
    Updated,
    /// The daemon already runs the pushed binary's commit; nothing changed.
    Current,
    /// `--if-idle`, sessions busy or unread; no change.
    Busy,
    /// No binary for the peer's target; no change.
    NeedsBinary,
    /// Failed mid-change; previous build restored.
    RolledBack,
    /// Refused before any change, or the rollback failed too.
    Failed,
    /// The peer is held (`host hold`, `host_hold.rs`): not reached at all.
    Held,
}

impl Outcome {
    fn as_str(self) -> &'static str {
        match self {
            Self::Updated => "updated",
            Self::Current => "current",
            Self::Busy => "busy",
            Self::NeedsBinary => "needsBinary",
            Self::RolledBack => "rolledBack",
            Self::Failed => "failed",
            Self::Held => "held",
        }
    }

    /// Whether the command fails (exit 1) for it.
    fn failed(self) -> bool {
        matches!(self, Self::RolledBack | Self::Failed)
    }
}

/// One peer's row in `host update`'s output (see [`update`]).
#[derive(Debug)]
struct PeerUpdate {
    outcome: Outcome,
    target: Option<&'static str>,
    /// The build the peer's daemon runs afterwards; None when none answers.
    build: Option<String>,
    /// The pushed binary's `--version`.
    version: Option<String>,
    /// The restarted daemon's `--json daemon status`, cut to 400 bytes.
    status: Option<String>,
    reason: Option<String>,
    error: Option<String>,
    migrated_from: Option<String>,
    /// Why the host is left without its self-update timer, when it is.
    auto_update_off: Option<String>,
    /// [`IN_PLACE`]'s `noGuiLogin`/`bootstrapFailed`.
    in_place: Option<String>,
}

impl PeerUpdate {
    fn new() -> Self {
        PeerUpdate {
            outcome: Outcome::Failed,
            target: None,
            build: None,
            version: None,
            status: None,
            reason: None,
            error: None,
            migrated_from: None,
            auto_update_off: None,
            in_place: None,
        }
    }

    fn end(mut self, outcome: Outcome, reason: &str, error: impl Into<String>) -> Self {
        self.outcome = outcome;
        self.reason = Some(reason.to_owned());
        self.error = Some(error.into());
        self
    }

    fn to_json(&self, peer: &str, host: &str) -> Value {
        let mut v = json!({
            "peer": peer,
            "host": host,
            "outcome": self.outcome.as_str(),
            "ok": !self.outcome.failed(),
            "build": self.build,
        });
        let optional = [
            ("target", self.target.map(str::to_owned)),
            ("version", self.version.clone()),
            ("status", self.status.clone()),
            ("reason", self.reason.clone()),
            ("error", self.error.clone()),
            ("migratedFrom", self.migrated_from.clone()),
            ("autoUpdateOff", self.auto_update_off.clone()),
            ("inPlace", self.in_place.clone()),
        ];
        for (key, value) in optional {
            if let Some(value) = value {
                v[key] = json!(value);
            }
        }
        v
    }

    /// The human line after `NAME (HOST): `.
    fn line(&self) -> String {
        let error = self.error.as_deref().unwrap_or("");
        match self.outcome {
            Outcome::Updated => {
                let version = self.version.as_deref().unwrap_or("updated");
                let line = match &self.migrated_from {
                    Some(unit) => format!("{version} (moved from {unit} to acpmux.service)"),
                    None => version.to_owned(),
                };
                let line = match &self.in_place {
                    Some(why) => format!("{line} (started in place: {why})"),
                    None => line,
                };
                match &self.auto_update_off {
                    Some(why) => format!("{line}; auto-update off: {why}"),
                    None => line,
                }
            }
            Outcome::Current if self.reason.as_deref() == Some(NEWER_INSTALLED) => {
                format!("kept: {error}")
            }
            Outcome::Current if self.reason.as_deref() == Some(APP_HELD_REASON) => error.to_owned(),
            Outcome::Current => format!("current ({})", self.build.as_deref().unwrap_or("?")),
            Outcome::Busy if self.reason.as_deref() == Some(RESTART_WINDOW) => {
                format!("left alone: {error}")
            }
            Outcome::Busy => format!("busy, left alone: {error}"),
            Outcome::NeedsBinary => format!("needs a binary: {error}"),
            Outcome::RolledBack => format!("rolled back: {error}"),
            Outcome::Failed => error.to_owned(),
            Outcome::Held => format!("held, left alone: {error}"),
        }
    }
}

/// `current` reason ([`UpdateOptions::same_build_installed`]).
pub(crate) const SAME_BUILD_SILENT: &str = "sameBuildSilent";

pub(crate) struct UpdateOptions {
    /// Push `<dir>/acpmux-<target>` instead of this binary.
    pub binary_dir: Option<PathBuf>,
    /// Leave a peer whose sessions run a turn or wait on a permission alone.
    pub if_idle: bool,
    /// Spare newer or own builds (`newer`, `ownBuild`); checked under lock.
    pub keep_newer: bool,
    /// `--allow-downgrade`; else the host refuses older commits (`newerInstalled`).
    pub allow_downgrade: bool,
    /// The session this command runs in, and its daemon.
    pub caller: Option<Caller>,
    /// `--now`: ignore the host's restart window.
    pub now: bool,
    /// Installed binary is the push build (`Step::Current`). Unless `now`, a silent daemon is left
    /// to its unit ([`super::hosts`]); same-binary restarts cut every carrier circuit
    /// (cmuxterm-hq#36581).
    pub same_build_installed: bool,
}

/// `host update`'s session: `ACPMUX_SESSION_ID` plus its daemon's `personInstance` (random
/// per run); session ids are daemon-local.
pub(crate) struct Caller {
    pub session: String,
    pub daemon: String,
}

/// [`update_peer`] under the host lock ([`lock_updates`]) after [`Remote::reachable`], so no
/// other update touches the binary or `acpmux.prev`; `updateRunning` while one runs.
fn update_locked(remote: &dyn Remote, opts: &UpdateOptions) -> PeerUpdate {
    // Fail fast on a dead host: lock and probe ssh are unbounded past connect.
    if let Err(e) = remote.reachable() {
        return PeerUpdate::new().end(Outcome::Failed, "unreachable", format!("{e:#}"));
    }
    match lock_updates(remote) {
        Ok(Some(lock)) => update_peer(&lock.fence(remote), opts),
        Ok(None) => {
            let why = format!(
                "another update of {} is running (its acpmux-update.timer, or a host update): run this again once it ended",
                remote.host()
            );
            PeerUpdate::new().end(Outcome::Failed, "updateRunning", why)
        }
        Err(e) => PeerUpdate::new().end(Outcome::Failed, "unreachable", e.to_string()),
    }
}

/// [`update_locked`] unless `name` is held ([`Holds::why`]): no ssh, row `held`. Holds are
/// read last-moment; unreadable ones skip too (`failed`, `holdsUnreadable`).
fn update_unless_held(
    name: &str,
    remote: &dyn Remote,
    holds: &Path,
    now: u64,
    opts: &UpdateOptions,
) -> PeerUpdate {
    let holds = match Holds::read(holds) {
        Ok(holds) => holds,
        Err(e) => {
            return PeerUpdate::new().end(Outcome::Failed, "holdsUnreadable", format!("{e:#}"));
        }
    };
    match holds.why(name, remote.host(), now) {
        Some(why) => PeerUpdate::new().end(Outcome::Held, "held", why),
        None => update_locked(remote, opts),
    }
}

/// Push, restart, verify the pushed build, else roll back; nothing changes
/// before the push. Scripts get [`SERVICE_ENV`]; `remote` is lock-fenced, so
/// steps after the lease fail.
fn update_peer(remote: &dyn Remote, opts: &UpdateOptions) -> PeerUpdate {
    let remote = &ServiceEnv(remote);
    let up = PeerUpdate::new();
    let caller = opts.caller.as_ref();
    let probe = match remote.exec(&probe_script(opts.if_idle, opts.now), None) {
        Ok(out) => match Probe::parse(&out, caller) {
            Some(probe) => probe,
            None => {
                let why = out.stderr.trim();
                return up.end(
                    Outcome::Failed,
                    "unreachable",
                    format!("ssh {} failed: {why}", remote.host()),
                );
            }
        },
        Err(e) => return up.end(Outcome::Failed, lock_lost_or(&e, "unreachable"), e.to_string()),
    };
    let mut up =
        PeerUpdate { target: uname_target(&probe.uname), build: probe.build.clone(), ..up };
    if probe.cloud_vm {
        let why = format!(
            "{} is a cmux Cloud VM: update it with `cmux link machine update --to-bundled`",
            remote.host()
        );
        return up.end(Outcome::Failed, "cloudMachine", why);
    }
    if let Some(owner) = &probe.app_managed {
        let why = format!(
            "{}'s acpmux belongs to the cmux app ({owner}): the app updates it, so nothing was changed",
            remote.host()
        );
        return up.end(Outcome::Failed, "appManaged", why);
    }
    let Some(target) = up.target else {
        let why = format!("no acpmux build runs on {} ({})", remote.host(), probe.uname);
        return up.end(Outcome::Failed, "unsupportedPlatform", why);
    };
    let (binary, binary_build) = match &opts.binary_dir {
        Some(dir) => {
            let path = dir.join(format!("acpmux-{target}"));
            if !path.is_file() {
                let why = format!("{} has no acpmux-{target}", dir.display());
                return up.end(Outcome::NeedsBinary, "noBinary", why);
            }
            let build = std::fs::read(&path).ok().and_then(|bytes| embedded_build(&bytes));
            (path, build)
        }
        // Never a macOS binary to Linux, or one architecture to another.
        None if local_target() != Some(target) => {
            let why = format!(
                "this acpmux is {}, {} is {target}: pass --binary-dir with a build for it",
                local_target().unwrap_or("another platform"),
                remote.host()
            );
            return up.end(Outcome::NeedsBinary, "wrongPlatform", why);
        }
        None => match crate::self_command::SelfCommand::current() {
            Ok(own) => (own.exe, Some(crate::hub::build().to_owned())),
            Err(e) => return up.end(Outcome::Failed, "noBinary", e.to_string()),
        },
    };
    if let (Some(running), Some(pushing)) = (&probe.build, &binary_build)
        && same_commit(running, pushing)
    {
        // No build: moving a hand-written unit starts its path's binary.
        up.outcome = Outcome::Current;
        return up;
    }
    // Under the lock: a fresh self-update is never undone.
    if opts.keep_newer
        && let Some(running) = &probe.build
        && let Some(reason) = keeps_over(running, binary_build.as_deref())
    {
        let pushing = binary_build.as_deref().unwrap_or("a binary with no build id");
        let why = format!("{} runs {running}, kept over {pushing}", remote.host());
        return up.end(Outcome::Current, reason, why);
    }
    if opts.if_idle {
        match &probe.busy {
            Some(names) if names.is_empty() => {}
            Some(names) => {
                let why = format!("mid-turn or waiting on a permission: {}", names.join(", "));
                return up.end(Outcome::Busy, "busy", why);
            }
            None => {
                let why = "its sessions could not be read, so one may be mid-turn";
                return up.end(Outcome::Busy, "unknown", why);
            }
        }
    }
    if let Some((reason, why)) = &probe.refused {
        return up.end(Outcome::Failed, reason, why.clone());
    }
    // A daemon restarted within the host's window (timer or any `host update`)
    // is left alone; `push_update` refuses it too, asking first saves the copy.
    if let Some(why) = probe.window.clone() {
        return up.end(Outcome::Busy, RESTART_WINDOW, why);
    }
    // `downgrade_check` refuses older builds; ask before copying.
    if !opts.allow_downgrade
        && let Some(why) = older_than_installed(remote, &binary)
    {
        return up.end(Outcome::Current, NEWER_INSTALLED, why);
    }
    // Same build, silent daemon: the unit restarts it; a restart only cuts carrier circuits.
    if opts.same_build_installed && !opts.now && probe.build.is_none() {
        let why = format!(
            "{}'s installed acpmux already is this build and its daemon did not answer: left to its unit, not restarted",
            remote.host()
        );
        return up.end(Outcome::Current, SAME_BUILD_SILENT, why);
    }
    // Peer changes from here; stamp the asker.
    let asker = crate::update_caller::of(remote.host(), (&probe.build, &binary_build));
    let _ = run(remote, &asker.stamp_script());
    let running = probe.build.as_deref().and_then(build_commit);
    let version = match push_update(remote, &binary, running, opts.allow_downgrade, opts.now) {
        Ok(version) => version,
        // The host's install step kept its restart window: nothing changed.
        Err(e) if e.is::<RestartWindow>() => {
            return up.end(Outcome::Busy, RESTART_WINDOW, e.to_string());
        }
        // Newer build kept, as with `--keep-newer`.
        Err(e) if e.is::<NewerInstalled>() => {
            return up.end(Outcome::Current, NEWER_INSTALLED, e.to_string());
        }
        // The install verifies before replacing, so the old binary stays. A host
        // gone mid-push (idle GCP VM stopped) is unreachable, not broken.
        Err(e) => {
            let reason = if lost_the_host(&e) { "unreachable" } else { "pushFailed" };
            return up.end(Outcome::Failed, lock_lost_or(&e, reason), e.to_string());
        }
    };
    let pushed = version_build(&version).map(str::to_owned);
    up.version = Some(version);
    if let (Some(pushed), Some(expected)) = (&pushed, &binary_build)
        && !same_commit(pushed, expected)
    {
        let mut why = format!("the pushed binary reports build {pushed}, not {expected}");
        if let Err(e) = run(remote, RESTORE_PREV) {
            why.push_str(&format!("; putting the previous one back failed: {e}"));
        }
        return up.end(Outcome::Failed, "pushMismatch", why);
    }
    // The LaunchAgent runs the app's acpmux, which updates with the app; a
    // restart would fail the pushed-build check and roll back. The pushed binary
    // stays as fallback, reported `current`. Only while a daemon answers: a
    // booted-out job takes the restart below.
    if let Some(held) = &probe.app_held
        && probe.build.is_some()
    {
        let why =
            format!("this Mac's daemon runs the cmux app's acpmux {held}; it updates with the app");
        return up.end(Outcome::Current, APP_HELD_REASON, why);
    }
    // A turn may start during the copy: recheck, restore the binary if busy.
    if opts.if_idle {
        let again = match remote.exec(&probe_script(true, opts.now), None) {
            Ok(out) => Some(out),
            Err(e) if e.is::<LockLost>() => {
                return up.end(Outcome::Failed, "lockLost", e.to_string());
            }
            Err(_) => None,
        };
        let busy = match again.as_ref().and_then(|out| Probe::parse(out, caller)) {
            Some(Probe { busy: Some(names), .. }) if names.is_empty() => None,
            Some(Probe { busy: Some(names), .. }) => {
                Some(("busy", format!("mid-turn or waiting on a permission: {}", names.join(", "))))
            }
            _ => Some(("unknown", "its sessions could not be read, so one may be mid-turn".into())),
        };
        if let Some((reason, mut why)) = busy {
            up.version = None;
            if let Err(e) = run(remote, RESTORE_PREV) {
                why.push_str(&format!("; putting the previous binary back failed: {e}"));
                return up.end(Outcome::Failed, reason, why);
            }
            return up.end(Outcome::Busy, reason, why);
        }
    }
    let linux = probe.uname.starts_with("Linux");
    let restart = if linux { linux_restart(false, true) } else { launchd_restart() };
    let restarted = restart_checked(remote, &restart, pushed.as_deref());
    // The daemon stopped (refusals stop nothing): the window starts now and the
    // ledger names the asker. Write failures lose only those.
    if !restarted.refused {
        let _ = run(remote, &asker.after_restart(remote.host(), stamp_restart()));
    }
    let (reason, why) = match restarted.result {
        Ok(status) => {
            up.auto_update_off = restarted.auto_update_off;
            up.in_place = restarted.in_place;
            up.build = answering_build(&status);
            up.status = Some(cut(status, 400));
            up.migrated_from = restarted.migrating;
            up.outcome = Outcome::Updated;
            return up;
        }
        Err(failure) => failure,
    };
    // The lease went: nothing more runs there, a rollback neither.
    if reason == "lockLost" {
        return up.end(Outcome::Failed, &reason, why);
    }
    // ssh dropped mid-restart (`Connection to UNKNOWN port 65535 timed out`,
    // huge-blue 2026-11-06): re-ask; silent is unreachable, never rolled back.
    if restarted.link_lost {
        match remote.exec(AWAIT_DAEMON, None) {
            Ok(out) if out.ok => {
                let status = out.stdout.trim().to_owned();
                if let Some(build) = answering_build(&status)
                    && pushed.as_deref().is_none_or(|want| same_commit(&build, want))
                {
                    up.build = Some(build);
                    up.status = Some(cut(status, 400));
                    up.migrated_from = restarted.migrating;
                    up.outcome = Outcome::Updated;
                    return up;
                }
            }
            Err(e) if e.is::<LockLost>() => {
                return up.end(Outcome::Failed, "lockLost", e.to_string());
            }
            Err(e) => {
                return up.end(Outcome::Failed, "unreachable", format!("{why}; then: {e:#}"));
            }
            Ok(out) if lost_the_host_text(&out.stderr) => {
                let again = out.stderr.trim();
                return up.end(Outcome::Failed, "unreachable", format!("{why}; then: {again}"));
            }
            // It answers, on another build or not at all: roll back below.
            Ok(_) => {}
        }
    }
    // Refused before the daemon was touched: only the binary goes back.
    if restarted.refused {
        let mut why = why;
        if let Err(e) = run(remote, RESTORE_PREV) {
            why.push_str(&format!("; putting the previous binary back failed: {e}"));
        }
        return up.end(Outcome::Failed, &reason, why);
    }
    let rollback = match &restarted.migrating {
        Some(unit) => match migrate_back(unit) {
            Some(script) => script,
            None => {
                let why = format!("{why}; cannot move it back to {unit}");
                return up.end(Outcome::Failed, &reason, why);
            }
        },
        None => {
            let restart = if linux {
                format!("systemctl --user reset-failed acpmux.service >/dev/null 2>&1; {restart}")
            } else {
                restart
            };
            format!(
                "{RESTORE_PREV} || {{ echo 'no previous binary to put back' >&2; exit 1; }}\n{restart}"
            )
        }
    };
    let back = restart_checked(remote, &rollback, None);
    match back.result {
        Ok(status) => {
            up.build = answering_build(&status);
            up.in_place = back.in_place;
            up.end(Outcome::RolledBack, &reason, why)
        }
        // Refused before it stopped anything: whatever runs keeps running.
        Err((_, again)) if back.refused => {
            let status = remote.exec(AWAIT_DAEMON, None).map(|o| o.stdout).unwrap_or_default();
            up.build = answering_build(&status);
            let why = format!("{why}; the rollback stopped nothing ({again})");
            up.end(Outcome::Failed, &reason, why)
        }
        Err((_, again)) => {
            up.build = None;
            up.end(Outcome::Failed, &reason, format!("{why}; the rollback failed too: {again}"))
        }
    }
}

/// Its `acpmux-commit-time=<secs>;` stamp (`COMMIT_STAMP`), as `acpmux_ct` reads.
fn embedded_commit_time(bytes: &[u8]) -> Option<u64> {
    crate::daemon::start_exe::embedded_commit_time(bytes)
}

/// Why [`super::downgrade_check`] would refuse `binary` as older; None if
/// accepted or unreadable.
fn older_than_installed(remote: &dyn Remote, binary: &Path) -> Option<String> {
    let script = format!("{}acpmux_ct ~/.local/bin/acpmux", super::downgrade_check());
    let out = remote.exec(&script, None).ok().filter(|o| o.ok)?;
    let installed: u64 = out.stdout.trim().parse().ok().filter(|t| *t > 0)?;
    let pushed = embedded_commit_time(&std::fs::read(binary).ok()?);
    let at = |secs: u64| {
        i64::try_from(secs)
            .ok()
            .and_then(|s| chrono::DateTime::from_timestamp(s, 0))
            .map_or_else(|| secs.to_string(), |t| t.format("%Y-%m-%dT%H:%M:%SZ").to_string())
    };
    let pushed = match pushed {
        None => "a commit from before acpmux stamped commit times".to_owned(),
        Some(0) => return None,
        Some(p) if p >= installed => return None,
        Some(p) => format!("a commit of {}", at(p)),
    };
    Some(format!(
        "{}: the installed acpmux is built from a newer commit ({}) than the pushed binary ({pushed}), so nothing was changed: pass --allow-downgrade to move it back",
        remote.host(),
        at(installed)
    ))
}

/// Whether ssh/scp lost the host during a push step (timeout, no route,
/// dropped copy) rather than the host refusing; read from ssh's words, as
/// both exit 255.
fn lost_the_host(e: &anyhow::Error) -> bool {
    lost_the_host_text(&format!("{e:#}"))
}

/// ssh keepalive timeout: `Connection to H port P timed out`; via a proxy,
/// `UNKNOWN port 65535`.
fn lost_the_host_text(text: &str) -> bool {
    let text = text.to_lowercase();
    if text.lines().any(|l| l.contains("connection to ") && l.ends_with(" timed out")) {
        return true;
    }
    [
        "ssh: connect to host ",
        "ssh: could not resolve hostname",
        "connection timed out during banner exchange",
        "kex_exchange_identification:",
        "timeout, server ",
        "closed by remote host",
        "connection closed by ",
        "connection reset by ",
        "client_loop: send disconnect",
        "broken pipe",
        "lost connection",
        "network is unreachable",
        "no route to host",
    ]
    .iter()
    .any(|words| text.contains(words))
}

/// `lockLost` for an update whose lease went ([`LockLost`]), else `reason`.
fn lock_lost_or<'a>(e: &anyhow::Error, reason: &'a str) -> &'a str {
    if e.is::<LockLost>() { "lockLost" } else { reason }
}

/// A restart script's run, then the daemon's answer.
struct Restarted {
    /// The hand-written unit a migration started moving the daemon from.
    migrating: Option<String>,
    /// The script refused before it changed anything ([`REFUSED`]).
    refused: bool,
    /// The daemon's status, or why it failed: a reason code and a message.
    result: std::result::Result<String, (String, String)>,
    /// Why the script left the host without its self-update timer.
    auto_update_off: Option<String>,
    /// Why the script started the daemon in place ([`IN_PLACE`]).
    in_place: Option<String>,
    /// ssh dropped ([`lost_the_host`]): daemon unknown.
    link_lost: bool,
}

/// Restart, then [`AWAIT_DAEMON`] (on `want`'s commit).
fn restart_checked(remote: &dyn Remote, script: &str, want: Option<&str>) -> Restarted {
    let failed = |migrating: Option<String>, refused: bool, reason: &str, why: String| Restarted {
        migrating,
        refused,
        result: Err((reason.to_owned(), why)),
        auto_update_off: None,
        in_place: None,
        link_lost: false,
    };
    let lost = |mut restarted: Restarted| {
        restarted.link_lost = true;
        restarted
    };
    let out = match remote.exec(script, None) {
        Ok(out) => out,
        Err(e) if !e.is::<LockLost>() && lost_the_host(&e) => {
            return lost(failed(None, false, "restartFailed", e.to_string()));
        }
        Err(e) => return failed(None, false, lock_lost_or(&e, "restartFailed"), e.to_string()),
    };
    let migrating = out.stdout.lines().find_map(|l| l.strip_prefix(MIGRATING)).map(str::to_owned);
    if !out.ok {
        let why = match out.stderr.lines().rev().find(|l| !l.trim().is_empty()) {
            Some(line) => line.trim().to_owned(),
            None => "the restart failed and said nothing".to_owned(),
        };
        if let Some(code) = out.stdout.lines().find_map(|l| l.strip_prefix(REFUSED)) {
            return failed(migrating, true, code, why);
        }
        if lost_the_host_text(&out.stderr) {
            return lost(failed(migrating, false, "restartFailed", why));
        }
        return failed(migrating, false, "restartFailed", why);
    }
    let status = match remote.exec(AWAIT_DAEMON, None) {
        Ok(out) if !out.ok && lost_the_host_text(&out.stderr) => {
            return lost(failed(migrating, false, "noAnswer", out.stderr.trim().to_owned()));
        }
        Ok(out) => out.stdout.trim().to_owned(),
        Err(e) if !e.is::<LockLost>() && lost_the_host(&e) => {
            return lost(failed(migrating, false, "noAnswer", e.to_string()));
        }
        Err(e) => return failed(migrating, false, lock_lost_or(&e, "noAnswer"), e.to_string()),
    };
    let Some(build) = answering_build(&status) else {
        let why = "the daemon did not answer within 30 s of its restart".to_owned();
        return failed(migrating, false, "noAnswer", why);
    };
    if let Some(want) = want
        && !same_commit(&build, want)
    {
        let why = format!("the restarted daemon runs build {build}, not the pushed {want}");
        return failed(migrating, false, "buildMismatch", why);
    }
    if let Some(why) = abi_gap(&status) {
        return failed(migrating, false, "abiIncompatible", why);
    }
    // Only a pushed build must settle ([`settle_secs`]); rollbacks stay quick.
    let settle = if want.is_some() { settle_secs() } else { 0 };
    if settle > 0 {
        let again = match remote.exec(&settle_script(settle), None) {
            Ok(out) if !out.ok && lost_the_host_text(&out.stderr) => {
                return lost(failed(migrating, false, "noAnswer", out.stderr.trim().to_owned()));
            }
            Ok(out) => out.stdout,
            Err(e) if !e.is::<LockLost>() && lost_the_host(&e) => {
                return lost(failed(migrating, false, "noAnswer", e.to_string()));
            }
            Err(e) => {
                return failed(migrating, false, lock_lost_or(&e, "noAnswer"), e.to_string());
            }
        };
        if let Some(why) = settle_verdict(&status, &again, settle) {
            return failed(migrating, false, "noAnswer", why);
        }
    }
    let auto_update_off = take_auto_update_off(&out.stdout).1;
    let in_place = out.stdout.lines().find_map(|l| l.strip_prefix(IN_PLACE)).map(str::to_owned);
    Restarted {
        migrating,
        refused: false,
        result: Ok(status),
        auto_update_off,
        in_place,
        link_lost: false,
    }
}

/// `text` cut to at most `max` bytes, on a character boundary.
fn cut(mut text: String, max: usize) -> String {
    if text.len() > max {
        let mut end = max;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
    }
    text
}

/// Update one ssh peer, or every one, to this binary (or the one for its
/// target in `--binary-dir`) and restart it; see [`update_peer`].
///
/// `--json` prints `{"updated": [ROW...], "peers": [...]}` (the peers as
/// `host ls --json` lists them), one ROW per peer:
///
/// ```json
/// {"peer": "huge-blue", "host": "huge-blue", "outcome": "updated", "ok": true,
///  "build": "d5829ffea 2026-10-21", "target": "x86_64-unknown-linux-musl",
///  "version": "acpmux 1.0.0 (d5829ffea 2026-10-21)", "status": "{...}",
///  "migratedFrom": "acpmux-agent-huge-blue.service"}
/// ```
///
/// - `outcome`: `updated`, `current` (already that commit; or, reason
///   `newerInstalled`, the host's install step kept its binary of a newer
///   commit, unless `--allow-downgrade`; or, reason `appHeld`, the Mac's
///   `com.acpmux.daemon` runs a cmux app's acpmux that updates with the app: the
///   pushed binary is installed as its fallback and the daemon is not restarted), `busy`
///   (`--if-idle`), `held` (`host hold`: not reached at all),
///   `needsBinary` (`--binary-dir` lacks `acpmux-<target>`, or without it
///   this binary is for another target),
///   `rolledBack` (the restarted daemon failed its check; the previous
///   binary and unit run again) or `failed`. Only `updated` and `rolledBack`
///   restarted the daemon (a `busy` after the push only refreshed
///   `acpmux.prev`); `ok` is false for `rolledBack` and `failed`.
/// - `build`: the build the peer's daemon runs afterwards, null when none
///   answers. `target`: the peer's release target, once known.
/// - `version` and `status`: the pushed binary's `--version` and the
///   restarted daemon's status text (cut to 400 bytes), after a push.
/// - `reason` and `error`, on every outcome but `updated` and `current`: a
///   code (`busy`, `unknown`, `held`, `holdsUnreadable` (`host hold`'s
///   file could not be read, so the peer was not reached), `noBinary`,
///   `wrongPlatform`, `unsupportedPlatform`, `cloudMachine`, `appManaged` (the cmux app
///   installs and runs the host's acpmux: nothing changed), `unreachable`, `updateRunning`
///   (another update of the host, such as its self-update timer, holds its
///   update lock), `lockLost` (this update's hold on that lock ended, its
///   connection dropped: it changed nothing more), `pushFailed`, `pushMismatch`,
///   `restartFailed`, `noAnswer`, `buildMismatch`, and for a daemon under a
///   hand-written unit `unitConflict`, `listenConflict`, `unitArgs`,
///   `unitSettings`, `unitElsewhere`, `noLinger`; on macOS `launchdRefused`:
///   launchd starts no job now, so the daemon was left running) and a message.
/// - `migratedFrom`: the hand-written unit the daemon was moved from to
///   `acpmux.service`.
/// - `inPlace`: a macOS daemon started in place, not as its launchd job:
///   `noGuiLogin` (no one is logged in at the screen) or `bootstrapFailed`.
///
/// Exits 1 when any peer is `rolledBack` or `failed`.
pub(crate) async fn update(
    client: Arc<Client>,
    name: Option<String>,
    all: bool,
    opts: UpdateOptions,
    json_out: bool,
) -> Result<()> {
    let peers = client.request("_acpmux/peers", json!({})).await?;
    let list: Vec<Value> =
        peers.get("peers").and_then(Value::as_array).cloned().unwrap_or_default();
    let targets: Vec<(String, String)> = list
        .iter()
        .filter_map(|p| {
            let n = p.get("name").and_then(Value::as_str)?;
            let host = ssh_host(p.get("url").and_then(Value::as_str)?)?;
            Some((n.to_owned(), host))
        })
        .filter(|(n, _)| all || name.as_deref() == Some(n.as_str()))
        .collect();
    if targets.is_empty() {
        return Err(anyhow!("no ssh peer to update (name one, or --all)"));
    }
    let holds = holds_path();
    let mut rows = Vec::new();
    for (n, host) in targets {
        let up = update_unless_held(&n, &SshRemote(&host), &holds, now_ms(), &opts);
        if !json_out {
            if up.outcome.failed() {
                eprintln!("{n} ({host}): {}", up.line());
            } else {
                println!("{n} ({host}): {}", up.line());
            }
        }
        rows.push((n, host, up));
    }
    let mut peers = json!({});
    // Reconnect restarted daemons.
    for (name, _, _) in
        rows.iter().filter(|r| matches!(r.2.outcome, Outcome::Updated | Outcome::RolledBack))
    {
        peers = connect_peer(&client, name, None).await?;
    }
    if peers.get("peers").is_none() {
        peers = client.request("_acpmux/peers", json!({})).await?;
    }
    if json_out {
        let updated: Vec<Value> = rows.iter().map(|(n, h, up)| up.to_json(n, h)).collect();
        print_json(&json!({"updated": updated, "peers": peers.get("peers")}));
    } else {
        for p in peers.get("peers").and_then(Value::as_array).cloned().unwrap_or_default() {
            println!(
                "{:<16} {:<10} {}",
                p.get("name").and_then(Value::as_str).unwrap_or(""),
                if p.get("connected").and_then(Value::as_bool).unwrap_or(false) {
                    "connected"
                } else {
                    "offline"
                },
                p.get("remoteBuild").and_then(Value::as_str).unwrap_or("?")
            );
        }
    }
    if rows.iter().any(|r| r.2.outcome.failed()) {
        std::process::exit(1);
    }
    Ok(())
}

#[cfg(test)]
#[path = "host_update_tests.rs"]
mod tests;
