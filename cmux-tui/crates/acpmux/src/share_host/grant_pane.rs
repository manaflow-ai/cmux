//! Opens one macOS privacy pane after the Consent carrier admits a same-account peer.

use serde_json::{Value, json};

#[derive(Debug, PartialEq, Eq)]
enum Grant {
    ScreenRecording,
    Accessibility,
}

impl Grant {
    fn settings_url(&self) -> &'static str {
        match self {
            Self::ScreenRecording => {
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            }
            Self::Accessibility => {
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            }
        }
    }
}

fn refused(reason: &str, error: &str) -> Value {
    json!({"ok": false, "reason": reason, "error": error})
}

fn requested_grant(body: &Value, active_device: &str) -> Result<Grant, Value> {
    let grant = match body.get("grant").and_then(Value::as_str) {
        Some("screen_recording") => Grant::ScreenRecording,
        Some("accessibility") => Grant::Accessibility,
        _ => return Err(refused("request.malformed", "unknown Screen Sharing grant")),
    };
    let device = body.get("deviceId").and_then(Value::as_str).filter(|id| !id.is_empty());
    match device {
        Some(id) if id == active_device => Ok(grant),
        Some(_) => Err(refused("screen_share.wrong_device", "this Mac serves a different device")),
        None => Err(refused("request.malformed", "a Screen Sharing device ID is required")),
    }
}

#[cfg(target_os = "macos")]
pub(crate) async fn open(body: Value) -> Value {
    use super::{helper, readiness, state};
    use std::time::Duration;

    let unavailable =
        || refused("screen_share.offline", "this Mac's Screen Sharing host is offline");
    let Some((host, device)) = state::online_host() else { return unavailable() };
    let grant = match requested_grant(&body, &device) {
        Ok(grant) => grant,
        Err(answer) => return answer,
    };
    let resolve = tokio::task::spawn_blocking(move || helper::resolve(&host.home));
    if !matches!(tokio::time::timeout(Duration::from_secs(8), resolve).await, Ok(Ok(Ok(_)))) {
        return refused(
            "screen_share.helper_unavailable",
            "a verified Screen Sharing helper is unavailable",
        );
    }
    // The hub can assign a replacement device while the helper is being verified.
    if state::online_host().is_none_or(|(_, current)| current != device) {
        return unavailable();
    }
    if readiness::console_session() != "this_user" {
        return refused(
            "screen_share.no_console_session",
            "the joined macOS user must be logged in at the screen",
        );
    }
    let opened = tokio::time::timeout(
        Duration::from_secs(5),
        tokio::process::Command::new("/usr/bin/open")
            .arg(grant.settings_url())
            .kill_on_drop(true)
            .status(),
    )
    .await;
    if matches!(opened, Ok(Ok(status)) if status.success()) {
        json!({"ok": true})
    } else {
        refused(
            "screen_share.settings_unavailable",
            "macOS could not open the Screen Sharing grant pane",
        )
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn screen_share_grant_pane_accepts_the_live_device_and_fixed_grants() {
        for (field, pane) in [
            ("screen_recording", "Privacy_ScreenCapture"),
            ("accessibility", "Privacy_Accessibility"),
        ] {
            let body = json!({"grant": field, "deviceId": "the-mac"});
            let url = requested_grant(&body, "the-mac").unwrap().settings_url();
            assert_eq!(
                url,
                format!("x-apple.systempreferences:com.apple.preference.security?{pane}")
            );
        }
    }

    #[test]
    fn screen_share_grant_pane_rejects_wrong_device_and_invalid_input() {
        let wrong = json!({"grant": "accessibility", "deviceId": "old-device"});
        assert_eq!(
            requested_grant(&wrong, "the-mac").unwrap_err()["reason"],
            "screen_share.wrong_device"
        );
        for malformed in [
            json!({"grant": "accessibility"}),
            json!({"grant": "accessibility", "deviceId": 123}),
            json!({"grant": "accessibility", "deviceId": ""}),
            json!({"grant": "camera", "deviceId": "the-mac"}),
        ] {
            assert_eq!(
                requested_grant(&malformed, "the-mac").unwrap_err()["reason"],
                "request.malformed"
            );
        }
    }
}
