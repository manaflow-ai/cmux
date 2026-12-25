//! Grant and console readiness from the same staged helper a share will run.

use super::{helper, state::Shared};
use serde_json::{Value, json};
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

const REFRESH_EVERY: Duration = Duration::from_secs(60);
/// Once Screen Recording and Accessibility are both granted for the active console user,
/// re-probe less often: macOS TCC grants rarely disappear on their own, cutting steady-state
/// `<helper> permissions` subprocess spawns from 1,440/day to 96/day (15x fewer).
const GRANTED_REFRESH_EVERY: Duration = Duration::from_secs(15 * 60);

fn refresh_delay(report: &Value) -> Duration {
    let granted = report.get("state").and_then(Value::as_str) == Some("granted");
    let this_user = report.get("session").and_then(Value::as_str) == Some("this_user");
    if granted && this_user { GRANTED_REFRESH_EVERY } else { REFRESH_EVERY }
}

/// Staging and the fresh TCC probe run outside the hub socket and async executor.
pub(super) async fn refresh(shared: Arc<Shared>) {
    let home = shared.home.clone();
    loop {
        let home = home.clone();
        let delay = match tokio::task::spawn_blocking(move || read(&home)).await {
            Ok(report) => {
                let delay = refresh_delay(&report);
                shared.set_screen_share(report);
                delay
            }
            Err(e) => {
                tracing::warn!("{}: readiness probe ended: {e}", super::LOG);
                REFRESH_EVERY
            }
        };
        tokio::time::sleep(delay).await;
    }
}

fn read(home: &Path) -> Value {
    static OS_VERSION: OnceLock<Option<String>> = OnceLock::new();
    let (holder, grants) = match helper::resolve(home) {
        Ok(resolved) => (
            Some(helper::listed_as(&resolved.executable)),
            helper::probe_grants(home, &resolved.executable),
        ),
        Err(_) => (None, Err("A verified Screen Sharing helper is unavailable")),
    };
    report(
        holder.as_deref(),
        grants.as_ref().map_err(|reason| *reason),
        console_session(),
        OS_VERSION.get_or_init(os_version).as_deref(),
        crate::store::now_ms(),
    )
}

fn console_session() -> &'static str {
    let Ok(console) = std::fs::metadata("/dev/console") else { return "unknown" };
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    match console.uid() {
        0 => "nobody",
        owner if owner == uid => "this_user",
        _ => "other_user",
    }
}

fn os_version() -> Option<String> {
    let read = |flag| {
        let result = cmux_process::Command::new("/usr/bin/sw_vers")
            .arg(flag)
            .output_within(Duration::from_secs(2))
            .ok()?;
        let value = String::from_utf8_lossy(&result.stdout).trim().to_owned();
        (result.status.success() && !value.is_empty()).then_some(value)
    };
    let version = read("-productVersion")?;
    Some(match read("-buildVersion") {
        Some(build) => format!("{version} ({build})"),
        None => version,
    })
}

fn report(
    holder: Option<&str>,
    grants: Result<&Value, &str>,
    session: &str,
    os_version: Option<&str>,
    checked_at_ms: u64,
) -> Value {
    let mut missing = Vec::new();
    let (state, grant_detail) = match grants {
        Ok(grants) => {
            let mut titles = Vec::new();
            for (key, title) in
                [("screen_recording", "Screen Recording"), ("accessibility", "Accessibility")]
            {
                if grants.get(key).and_then(Value::as_bool) != Some(true) {
                    missing.push(key);
                    titles.push(title);
                }
            }
            let holder = holder.unwrap_or("the Screen Sharing helper");
            if missing.is_empty() {
                ("granted", format!("{holder} has Screen Recording and Accessibility"))
            } else {
                (
                    "needs_grant",
                    format!("Allow {holder} in Privacy & Security > {}", titles.join(" and ")),
                )
            }
        }
        Err(reason) => ("not_installed", reason.to_owned()),
    };
    let detail = match session {
        "nobody" => format!("{grant_detail}. Nobody is logged in at the screen."),
        "other_user" => format!("{grant_detail}. Another user is logged in at the screen."),
        _ => grant_detail,
    };
    json!({
        "schema": "cmux.screen-share.status/1", "state": state, "missing": missing,
        "holder": holder, "session": session, "osVersion": os_version,
        "checkedAtMs": checked_at_ms, "detail": detail,
    })
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn screen_share_readiness_reports_grants_session_and_probe_failure() {
        let grants = json!({"screen_recording": true, "accessibility": false});
        let holder = Some("cmux NIGHTLY Helper");
        let needs_grant = report(holder, Ok(&grants), "this_user", Some("26.5"), 10);
        assert_eq!(needs_grant["schema"], "cmux.screen-share.status/1");
        assert_eq!(needs_grant["state"], "needs_grant");
        assert_eq!(needs_grant["missing"], json!(["accessibility"]));
        assert_eq!(needs_grant["holder"], json!(holder));
        assert_eq!(needs_grant["osVersion"], "26.5");
        assert_eq!(needs_grant["checkedAtMs"], 10);

        let grants = json!({"screen_recording": true, "accessibility": true});
        let granted = report(holder, Ok(&grants), "this_user", Some("26.5"), 11);
        assert_eq!(granted["state"], "granted");
        assert_eq!(granted["missing"], json!([]));

        let failed = report(holder, Err("Helper did not answer"), "other_user", None, 12);
        assert_eq!(failed["state"], "not_installed");
        assert_eq!(failed["missing"], json!([]));
        assert_eq!(failed["session"], "other_user");
        assert_eq!(
            failed["detail"],
            "Helper did not answer. Another user is logged in at the screen."
        );
    }

    #[test]
    fn refresh_delay_backs_off_only_when_granted_for_active_console_user() {
        let granted_grants = json!({"screen_recording": true, "accessibility": true});
        let missing_grants = json!({"screen_recording": true, "accessibility": false});
        let holder = Some("cmux NIGHTLY Helper");

        let ready = report(holder, Ok(&granted_grants), "this_user", Some("26.5"), 1);
        assert_eq!(refresh_delay(&ready), GRANTED_REFRESH_EVERY);

        let needs_grant = report(holder, Ok(&missing_grants), "this_user", Some("26.5"), 2);
        assert_eq!(refresh_delay(&needs_grant), REFRESH_EVERY);

        let not_installed = report(holder, Err("missing"), "this_user", Some("26.5"), 3);
        assert_eq!(refresh_delay(&not_installed), REFRESH_EVERY);

        let other_user = report(holder, Ok(&granted_grants), "other_user", Some("26.5"), 4);
        assert_eq!(refresh_delay(&other_user), REFRESH_EVERY);

        let nobody = report(holder, Ok(&granted_grants), "nobody", Some("26.5"), 5);
        assert_eq!(refresh_delay(&nobody), REFRESH_EVERY);
    }
}
