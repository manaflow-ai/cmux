//! The host's refusal of an older build ([`downgrade_check`]) and the errors a push refused with.
use super::{APP_HELD_REASON, LeftToApp, REFUSED, RESTART_WINDOW, RemoteOut};

/// The reason code [`downgrade_check`] refuses a push with.
pub(crate) const NEWER_INSTALLED: &str = "newerInstalled";

/// Shell defining `acpmux_downgrade INSTALLED PUSHED`, which runs on the
/// host, under its update lock, right before a pushed binary replaces the
/// installed one: true (it prints [`REFUSED`] [`NEWER_INSTALLED`] and why on
/// stderr) when INSTALLED is built from a newer commit than PUSHED, by the
/// `acpmux-commit-time=<secs>;` stamp each carries (acpmux-build-id's
/// `COMMIT_STAMP`), read from their bytes. A pushed binary with no stamp is
/// from before the stamp, so older than any stamped one. An installed binary
/// with no stamp (or 0, a build that could not tell) is never protected, and
/// `$d` 1 (`--allow-downgrade`) turns the check off. gcp-codex-swarm-08,
/// 2026-11-15: its self-update timer installed one build, then a cmux app
/// whose bundled acpmux was hours older pushed that one over it, again and
/// again, as the app's update queue does for every peer on another build.
pub(crate) fn downgrade_check() -> String {
    format!(
        r#"acpmux_ct() {{ LC_ALL=C grep -aoE 'acpmux-commit-time=[0-9]+;' "$1" 2>/dev/null | head -n 1 | tr -cd '0-9'; }}
acpmux_at() {{ case "$(uname -s 2>/dev/null)" in Linux*) date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ;; *) date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ;; esac 2>/dev/null || echo "$1"; }}
acpmux_downgrade() {{
  [ "$d" != 1 ] && [ -f "$1" ] || return 1
  acpmux_i=$(acpmux_ct "$1"); case "$acpmux_i" in ''|0) return 1;; esac
  acpmux_n=$(acpmux_ct "$2")
  if [ -z "$acpmux_n" ]; then acpmux_w="a commit from before acpmux stamped commit times"
  elif [ "$acpmux_n" = 0 ] || [ "$acpmux_n" -ge "$acpmux_i" ]; then return 1
  else acpmux_w="a commit of $(acpmux_at "$acpmux_n")"; fi
  echo "{REFUSED}{NEWER_INSTALLED}"
  echo "the installed acpmux is built from a newer commit ($(acpmux_at "$acpmux_i")) than the pushed binary ($acpmux_w), so nothing was changed: pass --allow-downgrade to move it back" >&2
}}
"#
    )
}

/// The host refused a push of an older build ([`downgrade_check`]): why.
#[derive(Debug)]
pub(crate) struct NewerInstalled(pub String);

impl std::fmt::Display for NewerInstalled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for NewerInstalled {}

/// The host's install step kept its restart window
/// ([`restart_window_check`]): why. Nothing was changed.
#[derive(Debug)]
pub(crate) struct RestartWindow(pub String);

impl std::fmt::Display for RestartWindow {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for RestartWindow {}

/// Why the host refused a push (`push_update`): its restart window, the cmux app there, a newer
/// build installed, or the script's own failure. Nothing was changed.
pub(crate) fn push_refused(host: &str, out: &RemoteOut) -> anyhow::Error {
    let said = |code: &str| {
        let line = format!("{REFUSED}{code}");
        out.stdout.lines().any(|l| l.trim() == line)
    };
    let why = out.stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or_default().trim();
    if said(RESTART_WINDOW) {
        RestartWindow(why.to_owned()).into()
    } else if said(APP_HELD_REASON) {
        LeftToApp(format!("{host}: {why}")).into()
    } else if said(NEWER_INSTALLED) {
        NewerInstalled(format!("{host}: {why}")).into()
    } else {
        anyhow::anyhow!("ssh {host} failed: {}", out.stderr.trim())
    }
}
