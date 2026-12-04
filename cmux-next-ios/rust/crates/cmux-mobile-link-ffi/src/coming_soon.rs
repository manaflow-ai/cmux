//! Whether the app shows "Coming Soon" instead of itself: the App Store pause
//! before launch.
//!
//! The switch is a remote feature flag, `ios-coming-soon-enabled-release`, in
//! the team's flag registry (`web/app/lib/feature-flags.ts`). The app reads it
//! from cmux.com's `POST /api/client-config`, the endpoint every cmux client
//! already uses for its flags. Off by default: a missing flag, an unreadable
//! answer and a first launch with no network are all off.
//!
//! The decision is this module's; Swift (`ComingSoonGate`, CmuxMobileLive) only
//! fetches, stores the last answer and draws what this says. The rules:
//!
//! - The last answer the app read wins until a new one arrives (stale while
//!   revalidate). An answer that cannot be read changes nothing.
//! - The App Review demo account never sees it (its server-written
//!   `cmuxReviewDemoContent` metadata, or the demo address), so a review never
//!   meets a paused app.
//! - DEBUG and Demo builds never read the remote flag unless the developer
//!   switch `coming-soon` says `remote`: the App Review gate and every UI test
//!   run with it off, whatever the production flag is.

use serde_json::Value;

/// The flag's key in the registry and in the client-config answer.
pub const COMING_SOON_FLAG_KEY: &str = "ios-coming-soon-enabled-release";

/// The flag's key, for Swift.
#[uniffi::export]
pub fn coming_soon_flag_key() -> String {
    COMING_SOON_FLAG_KEY.to_owned()
}

/// The flag's value in a client-config answer (`{"featureFlags": {...}, ...}`):
/// `Some(true)` or `Some(false)` when the answer says, `None` when it cannot
/// be read (not JSON, no `featureFlags` object, or the flag missing from an
/// answer whose flags failed to compute). A flag missing from a complete
/// answer is off: the flag does not exist yet or was deleted.
#[uniffi::export]
pub fn coming_soon_flag_from_config(body: String) -> Option<bool> {
    let Ok(Value::Object(config)) = serde_json::from_str::<Value>(&body) else { return None };
    let Some(Value::Object(flags)) = config.get("featureFlags") else { return None };
    match flags.get(COMING_SOON_FLAG_KEY) {
        Some(Value::Bool(on)) => Some(*on),
        // A multivariate flag: any variant but an empty or "false" one is on.
        Some(Value::String(variant)) => {
            let variant = variant.trim();
            Some(!variant.is_empty() && !variant.eq_ignore_ascii_case("false"))
        }
        Some(_) => None,
        None if config.get("errorsWhileComputingFlags") == Some(&Value::Bool(true)) => None,
        None => Some(false),
    }
}

/// Whether this build reads the remote flag at all. A release build always
/// does; a developer build only with the `coming-soon` switch at `remote`.
#[uniffi::export]
pub fn coming_soon_fetches(dev_switch: Option<String>, reads_dev_switch: bool) -> bool {
    !reads_dev_switch || dev_switch.as_deref() == Some("remote")
}

/// Whether the app shows Coming Soon now.
///
/// `fetched` is this launch's answer (`None` until one is read), `cached` the
/// last answer an earlier launch stored (`None` on a first launch). `exempt`:
/// the signed-in account is the App Review demo account. In a developer build
/// (`reads_dev_switch`) the `coming-soon` switch decides: `on` acts as if the
/// flag were on, `remote` reads it as a release build does, anything else
/// (`off`, unset, unknown) is off. The exemption applies in every case.
#[uniffi::export]
pub fn coming_soon_shows(
    fetched: Option<bool>,
    cached: Option<bool>,
    exempt: bool,
    dev_switch: Option<String>,
    reads_dev_switch: bool,
) -> bool {
    if exempt {
        return false;
    }
    let remote = || fetched.or(cached).unwrap_or(false);
    if !reads_dev_switch {
        return remote();
    }
    match dev_switch.as_deref() {
        Some("on") => true,
        Some("remote") => remote(),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(flags: &str) -> String {
        format!(r#"{{"featureFlags":{flags},"featureFlagPayloads":{{}},"errorsWhileComputingFlags":false}}"#)
    }

    #[test]
    fn reads_the_flag_from_a_client_config_answer() {
        assert_eq!(
            coming_soon_flag_from_config(config(r#"{"ios-coming-soon-enabled-release":true}"#)),
            Some(true)
        );
        assert_eq!(
            coming_soon_flag_from_config(config(r#"{"ios-coming-soon-enabled-release":false}"#)),
            Some(false)
        );
        assert_eq!(
            coming_soon_flag_from_config(config(r#"{"ios-coming-soon-enabled-release":"test"}"#)),
            Some(true)
        );
        assert_eq!(
            coming_soon_flag_from_config(config(r#"{"ios-coming-soon-enabled-release":"false"}"#)),
            Some(false)
        );
        assert_eq!(
            coming_soon_flag_from_config(config(r#"{"ios-coming-soon-enabled-release":" "}"#)),
            Some(false)
        );
    }

    #[test]
    fn a_flag_missing_from_a_complete_answer_is_off() {
        // Today's production answer: the flag is not created yet.
        assert_eq!(coming_soon_flag_from_config(config(r#"{"cmux-for-windows":false}"#)), Some(false));
    }

    #[test]
    fn an_unreadable_answer_changes_nothing() {
        assert_eq!(coming_soon_flag_from_config(String::new()), None);
        assert_eq!(coming_soon_flag_from_config("<html>".into()), None);
        assert_eq!(coming_soon_flag_from_config(r#"{"error":"rate_limited"}"#.into()), None);
        assert_eq!(coming_soon_flag_from_config(r#"{"featureFlags":[]}"#.into()), None);
        assert_eq!(coming_soon_flag_from_config(config(r#"{"ios-coming-soon-enabled-release":1}"#)), None);
        let partial = r#"{"featureFlags":{"cmux-for-windows":false},"errorsWhileComputingFlags":true}"#;
        assert_eq!(coming_soon_flag_from_config(partial.into()), None);
        // A partial answer that does carry the flag is read.
        let carried =
            r#"{"featureFlags":{"ios-coming-soon-enabled-release":true},"errorsWhileComputingFlags":true}"#;
        assert_eq!(coming_soon_flag_from_config(carried.into()), Some(true));
    }

    #[test]
    fn release_builds_follow_the_flag() {
        // Flag off: the app.
        assert!(!coming_soon_shows(Some(false), None, false, None, false));
        // Flag on: Coming Soon.
        assert!(coming_soon_shows(Some(true), None, false, None, false));
        // A release build ignores a developer switch left in its container.
        assert!(!coming_soon_shows(Some(false), None, false, Some("on".into()), false));
    }

    #[test]
    fn the_review_demo_account_never_sees_it() {
        assert!(!coming_soon_shows(Some(true), Some(true), true, None, false));
        assert!(!coming_soon_shows(None, None, true, Some("on".into()), true));
        assert!(!coming_soon_shows(Some(true), None, true, Some("remote".into()), true));
    }

    #[test]
    fn the_last_answer_applies_until_a_new_one_arrives() {
        // Offline (nothing fetched): the cached answer.
        assert!(coming_soon_shows(None, Some(true), false, None, false));
        assert!(!coming_soon_shows(None, Some(false), false, None, false));
        // A new answer replaces it.
        assert!(!coming_soon_shows(Some(false), Some(true), false, None, false));
        assert!(coming_soon_shows(Some(true), Some(false), false, None, false));
    }

    #[test]
    fn a_first_launch_offline_is_off() {
        assert!(!coming_soon_shows(None, None, false, None, false));
    }

    #[test]
    fn developer_builds_are_off_unless_the_switch_says() {
        assert!(!coming_soon_shows(Some(true), Some(true), false, None, true));
        assert!(!coming_soon_shows(Some(true), Some(true), false, Some("off".into()), true));
        assert!(!coming_soon_shows(Some(true), Some(true), false, Some("bogus".into()), true));
        assert!(coming_soon_shows(None, None, false, Some("on".into()), true));
        assert!(coming_soon_shows(None, Some(true), false, Some("remote".into()), true));
        assert!(!coming_soon_shows(None, None, false, Some("remote".into()), true));
    }

    #[test]
    fn only_release_builds_and_the_remote_switch_fetch() {
        assert!(coming_soon_fetches(None, false));
        assert!(coming_soon_fetches(Some("off".into()), false));
        assert!(!coming_soon_fetches(None, true));
        assert!(!coming_soon_fetches(Some("on".into()), true));
        assert!(coming_soon_fetches(Some("remote".into()), true));
    }
}
