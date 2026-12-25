//! Part of `Hub`; see `hub/mod.rs`. A probe's recorded failure per harness: set when a probe or a
//! sign-in fails to start, cleared when one answers (`ProbeState::answered`).

use crate::hub::Hub;
use crate::hub::probe_retry::ProbeKind;

/// The first Antigravity CLI with `agy acp`, the ACP server acpmux runs (its changelog, 1.5.0:
/// "Added `acp` to `agy --help`"). An older `agy` cannot list models or start a chat.
const AGY_ACP_SINCE: &str = "1.5.0";

/// The hint for an Antigravity harness (`antigravity`) whose installed `agy` (`version`, as its
/// `--version` printed it) predates [`AGY_ACP_SINCE`].
fn agy_too_old(harness: &str, version: Option<&str>) -> Option<String> {
    if harness != "antigravity" {
        return None;
    }
    let version = version?.split_whitespace().next()?;
    (crate::harness_health::probe::compare_versions(version, AGY_ACP_SINCE)
        == Some(std::cmp::Ordering::Less))
    .then(|| {
        format!(
            "Antigravity CLI {version} is too old for cmux: `agy acp` needs {AGY_ACP_SINCE} or newer. Update it with `agy update`"
        )
    })
}

impl Hub {
    /// Why the probe of `name` failed, as the picker shows it: an Antigravity CLI older than
    /// [`AGY_ACP_SINCE`] has no `agy acp` at all, so the reason is the version and the update,
    /// not the error its missing subcommand gave. The Antigravity tab otherwise falls back to the
    /// legacy Gemini CLI route (Default / Auto Edit / YOLO modes, no reasoning level) with nothing
    /// saying why (#74400).
    pub(in crate::hub) fn explain_probe_failure(&self, name: &str, error: String) -> String {
        let row = self.health.rows().into_iter().find(|row| row.id == name);
        match row.as_ref().and_then(|row| agy_too_old(name, row.version.as_deref())) {
            Some(hint) => format!("{hint} ({error})"),
            None => error,
        }
    }

    /// Records a probe or sign-in start failure for `harness` and notifies watchers if the error
    /// changed so pickers stop routing new chats or forks to a signed-out harness immediately.
    #[cfg(all(test, acpmux_tests_hub))]
    pub(in crate::hub) async fn record_probe_error(&self, harness: &str, error: String) {
        let changed = self.probe_state().record(harness, &error);
        if changed {
            self.announce_harnesses().await;
        }
    }

    /// Clears a recorded probe or sign-in failure for `harness` and notifies watchers if one was
    /// present. A successful probe also proves that the configured launcher can start, so clear
    /// a stale launcher refusal left by an earlier startup PATH check. This matters when a CLI is
    /// installed or becomes visible after the daemon starts (for example `agy` in ~/.local/bin).
    /// It answered, so a retry streak (`probe_retry.rs`) ends too, and a checking harness is ready.
    pub(in crate::hub) async fn clear_probe_error(&self, harness: &str) {
        self.clear_probe_error_for(harness, None).await;
    }

    /// `kind`: the probe that answered, whose episode alone ends; None: a chat started.
    pub(in crate::hub) async fn clear_probe_error_for(
        &self,
        harness: &str,
        kind: Option<ProbeKind>,
    ) {
        // One locked step (`ProbeState::answered`): streak, retry, reason and confirmation end.
        let changed = self.probe_answered(harness, kind);
        let launcher_removed = self.config.write().await.unavailable.remove(harness).is_some();
        if changed || launcher_removed {
            self.announce_harnesses().await;
        }
    }

    /// Clears a probe result only while that run is still the latest overlapping run.
    pub(in crate::hub) async fn clear_probe_error_for_run(
        &self,
        harness: &str,
        kind: ProbeKind,
        generation: u64,
    ) {
        if !self.probe_run_is_current(harness, kind, generation) {
            return;
        }
        let changed = self.probe_answered_for_generation(harness, kind, generation);
        let launcher_removed = self.config.write().await.unavailable.remove(harness).is_some();
        if changed || launcher_removed {
            self.announce_harnesses().await;
        }
    }
}

/// The picker's reason for an Antigravity CLI too old for `agy acp` names its version and
/// `agy update`, not the error its missing subcommand gave; a newer or unknown one keeps it.
#[cfg(all(test, acpmux_tests_hub))]
#[test]
fn an_agy_older_than_its_acp_server_says_to_update() {
    let hint = agy_too_old("antigravity", Some("1.4.12"));
    assert!(
        hint.as_deref().is_some_and(|s| s.contains("1.4.12") && s.contains("agy update")),
        "{hint:?}"
    );
    assert_eq!(agy_too_old("antigravity", Some("1.5.0")), None);
    assert_eq!(agy_too_old("antigravity", Some("1.5.24")), None);
    assert_eq!(agy_too_old("antigravity", None), None);
    assert_eq!(agy_too_old("gemini", Some("0.9.0")), None);
}
