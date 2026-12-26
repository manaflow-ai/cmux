//! What `host update` finds on a peer before it changes anything ([`Probe`]), and whether that peer
//! is a Mac that runs the cmux app. Such a Mac's agent daemon holds that app's chats and agents, and
//! the person there updates it with the app: an automatic push from another machine (`--keep-newer`,
//! what the app runs by itself) changes nothing there. `RemoteAppMac.swift` asks the same for cmux-tui.

use super::*;

/// Starts [`APP_RUNS_CHECK`]'s line.
const APP_RUNS: &str = "ACPMUX_APP_RUNS=1";

/// Shell that prints [`APP_RUNS`] on a Mac where the cmux app, its cmux-tui or its acpmux runs, or
/// a daemon of an app's session, or whose processes cannot be read.
pub(super) const APP_RUNS_CHECK: &str = r#"if [ "$(uname -s 2>/dev/null | cut -d' ' -f1)" = Darwin ]; then
if acpmux_c=$(ps -U "$(id -u)" -o comm= 2>/dev/null) && acpmux_a=$(ps -U "$(id -u)" -o args= 2>/dev/null) && [ -n "$acpmux_c" ]; then
printf '%s\n' "$acpmux_c" | grep -Eq '/Contents/MacOS/cmux( DEV[^/]*)?$|\.app/Contents/Resources/bin/(cmux|acpmux)' && echo ACPMUX_APP_RUNS=1
printf '%s\n' "$acpmux_a" | grep -Eq -e '--headless .*--session cmux-app([ -]|$)' && echo ACPMUX_APP_RUNS=1
else echo ACPMUX_APP_RUNS=1; fi; fi
"#;

/// Shell defining `acpmux_app_refuses`: with `leave` (an automatic push) it asks [`APP_RUNS_CHECK`]
/// again, right before a binary is replaced or the daemon restarted, since the app may have started
/// after the [`Probe`]. True on such a Mac (it prints [`REFUSED`] [`APP_HELD_REASON`] and why on stderr).
pub(crate) fn leave_app_check(leave: bool) -> String {
    if !leave {
        return "acpmux_app_refuses() { return 1; }\n".to_owned();
    }
    format!(
        r#"acpmux_app_refuses() {{
[ -n "$({APP_RUNS_CHECK})" ] || return 1
echo "{REFUSED}{APP_HELD_REASON}"
echo "the cmux app runs there; its acpmux is updated on that Mac" >&2
}}
"#
    )
}

/// `restart` as [`update_peer`] runs it: an automatic push (`leave`) asks once more in the script
/// that restarts, since the app may have started there after the install.
pub(super) fn unless_app(restart: String, leave: bool) -> String {
    if !leave {
        return restart;
    }
    format!("{}if acpmux_app_refuses; then exit 3; fi\n{restart}", leave_app_check(true))
}

/// The host kept its acpmux because the cmux app runs there ([`leave_app_check`]): why.
#[derive(Debug)]
pub(crate) struct LeftToApp(pub String);

impl std::fmt::Display for LeftToApp {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for LeftToApp {}

/// A peer as [`probe_script`] found it.
#[derive(Debug)]
pub(super) struct Probe {
    /// `uname -sm`, e.g. `Linux x86_64`.
    pub(super) uname: String,
    /// The host is a cmux Cloud VM ([`CLOUD_VM_MARK`]).
    pub(super) cloud_vm: bool,
    /// Why the cmux app owns the host's acpmux ([`APP_MANAGED_CHECK`]).
    pub(super) app_managed: Option<String>,
    /// The cmux app's acpmux the LaunchAgent runs ([`APP_HELD_CHECK`]).
    pub(super) app_held: Option<String>,
    /// The cmux app runs on the host ([`APP_RUNS_CHECK`]).
    pub(super) app_runs: bool,
    /// The running daemon's build; None when none answers.
    pub(super) build: Option<String>,
    /// Its own sessions that run a turn or wait on a permission (asked
    /// for), but the caller's turn; None when they could not be read.
    pub(super) busy: Option<Vec<String>>,
    /// Why its hand-written unit cannot be moved: a reason code and a message.
    pub(super) refused: Option<(String, String)>,
    /// Why the host's restart window holds its daemon ([`restart_window_check`]).
    pub(super) window: Option<String>,
}

impl Probe {
    /// None when the script did not run (ssh failed). The `caller`'s turn
    /// counts only on another daemon than the caller's.
    pub(super) fn parse(out: &RemoteOut, caller: Option<&Caller>) -> Option<Probe> {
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
        let app_runs = parts[0].lines().any(|l| l == APP_RUNS);
        Some(Probe {
            uname,
            cloud_vm,
            app_managed,
            app_held,
            app_runs,
            build,
            busy,
            refused,
            window,
        })
    }
}
