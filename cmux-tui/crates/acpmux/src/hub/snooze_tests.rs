//! Tests for daemon-owned chat snooze (`snooze.rs`): preset resolution, custom durations/dates,
//! wake-early when the agent needs the user, returning with an unread mark, one-shot timer
//! deadline calculation, and person-prompt wake.

use super::*;
use crate::config::{Config, StoreMode};
use chrono::FixedOffset;
use std::path::Path;

fn fixed_dt(y: i32, m: u32, d: u32, hh: u32, mm: u32, offset_hours: i32) -> DateTime<FixedOffset> {
    let tz = FixedOffset::east_opt(offset_hours * 3600).unwrap();
    tz.with_ymd_and_hms(y, m, d, hh, mm, 0).single().unwrap()
}

fn tag(session: &Session, key: &str) -> Option<String> {
    session.read_meta(|m| m.tags.get(key).map(|t| t.value.clone()))
}

#[test]
fn parses_all_snooze_presets_relative_to_local_clock() {
    // Wednesday 2026-12-09 10:00:00 -08:00
    let morning = fixed_dt(2026, 12, 9, 10, 0, -8);
    assert_eq!(
        parse_snooze_target("1h", morning).unwrap(),
        SnoozeUntil::AtMs((morning + ChronoDuration::hours(1)).timestamp_millis() as u64),
    );
    assert_eq!(
        parse_snooze_target("tonight", morning).unwrap(),
        SnoozeUntil::AtMs(fixed_dt(2026, 12, 9, 18, 0, -8).timestamp_millis() as u64),
    );
    assert_eq!(
        parse_snooze_target("tomorrow", morning).unwrap(),
        SnoozeUntil::AtMs(fixed_dt(2026, 12, 10, 9, 0, -8).timestamp_millis() as u64),
    );
    // Next Monday after Wednesday Dec 9 is Monday Dec 14 at 09:00.
    assert_eq!(
        parse_snooze_target("next-week", morning).unwrap(),
        SnoozeUntil::AtMs(fixed_dt(2026, 12, 14, 9, 0, -8).timestamp_millis() as u64),
    );
    assert_eq!(parse_snooze_target("until-needed", morning).unwrap(), SnoozeUntil::UntilNeeded);

    // After 18:00, "tonight" rolls to tomorrow 18:00 so it is always in the future.
    let late = fixed_dt(2026, 12, 9, 19, 30, -8);
    assert_eq!(
        parse_snooze_target("tonight", late).unwrap(),
        SnoozeUntil::AtMs(fixed_dt(2026, 12, 10, 18, 0, -8).timestamp_millis() as u64),
    );

    // On a Monday, "next-week" goes to the following Monday (+7 days), never today.
    let monday = fixed_dt(2026, 12, 7, 8, 0, -8);
    assert_eq!(
        parse_snooze_target("next-week", monday).unwrap(),
        SnoozeUntil::AtMs(fixed_dt(2026, 12, 14, 9, 0, -8).timestamp_millis() as u64),
    );
}

#[test]
fn parses_custom_durations_and_timestamps_and_rejects_past() {
    let now = fixed_dt(2026, 12, 9, 10, 0, 0);
    assert_eq!(
        parse_snooze_target("30m", now).unwrap(),
        SnoozeUntil::AtMs((now + ChronoDuration::minutes(30)).timestamp_millis() as u64),
    );
    assert_eq!(
        parse_snooze_target("2d", now).unwrap(),
        SnoozeUntil::AtMs((now + ChronoDuration::days(2)).timestamp_millis() as u64),
    );
    let future_iso = "2026-12-10T15:30:00Z";
    assert_eq!(
        parse_snooze_target(future_iso, now).unwrap(),
        SnoozeUntil::AtMs(
            DateTime::parse_from_rfc3339(future_iso).unwrap().timestamp_millis() as u64
        ),
    );
    assert!(parse_snooze_target("2026-12-08T00:00:00Z", now).is_err(), "past timestamp rejected");
    assert!(parse_snooze_target("0m", now).is_err(), "zero duration rejected");
}

#[test]
fn wake_early_triggers_only_when_agent_needs_user() {
    let snoozed_at = Some(1_000);
    // Normal idle/completed turn: stays snoozed.
    assert!(!should_wake_for_agent_need(snoozed_at, false, None, None));
    // Pending permission approval always wakes.
    assert!(should_wake_for_agent_need(snoozed_at, true, None, None));
    // Pre-existing question asked before snooze does not wake immediately.
    assert!(!should_wake_for_agent_need(snoozed_at, false, Some(900), None));
    // New question asked after snooze wakes immediately.
    assert!(should_wake_for_agent_need(snoozed_at, false, Some(1_001), None));
    // Pre-existing failure does not wake; fresh failure wakes.
    assert!(!should_wake_for_agent_need(snoozed_at, false, None, Some(1_000)));
    assert!(should_wake_for_agent_need(snoozed_at, false, None, Some(1_500)));
}

#[test]
fn next_deadline_picks_earliest_timed_snooze_and_ignores_until_needed() {
    assert_eq!(next_wake_deadline_ms([]), None);
    assert_eq!(
        next_wake_deadline_ms([
            SnoozeState::None,
            SnoozeState::Active { until: SnoozeUntil::UntilNeeded, snoozed_at: Some(10) },
        ]),
        None
    );
    assert_eq!(
        next_wake_deadline_ms([
            SnoozeState::Active { until: SnoozeUntil::AtMs(5_000), snoozed_at: Some(10) },
            SnoozeState::Active { until: SnoozeUntil::AtMs(2_000), snoozed_at: Some(10) },
            SnoozeState::Active { until: SnoozeUntil::UntilNeeded, snoozed_at: Some(10) },
        ]),
        Some(2_000)
    );
    assert_eq!(
        next_wake_deadline_ms([
            SnoozeState::Expired { until_ms: 900 },
            SnoozeState::Active { until: SnoozeUntil::AtMs(3_000), snoozed_at: Some(10) },
        ]),
        Some(900)
    );
}

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

#[tokio::test]
async fn hub_snooze_wakes_on_deadline_and_agent_need_with_unread_mark() {
    let (hub, session) = chat().await;

    // 1. Snooze until a deadline in the future.
    let now = now_ms();
    let wake_at = now + 60_000;
    assert!(hub.snooze(&session, SnoozeUntil::AtMs(wake_at)).unwrap());
    assert_eq!(tag(&session, SNOOZED_UNTIL_TAG).as_deref(), Some(wake_at.to_string().as_str()));
    assert!(tag(&session, SNOOZED_AT_TAG).is_some());
    assert!(!session.read_meta(|m| m.unread));

    // Not due yet: pass returns wake_at and keeps chat snoozed.
    assert_eq!(hub.wake_due_snoozes_pass(now + 10_000), Some(wake_at));
    assert!(tag(&session, SNOOZED_UNTIL_TAG).is_some());

    // Deadline passes: wakes with unread mark + snoozeWokeAt!
    assert_eq!(hub.wake_due_snoozes_pass(wake_at), None);
    assert_eq!(tag(&session, SNOOZED_UNTIL_TAG), None);
    assert_eq!(tag(&session, SNOOZED_AT_TAG), None);
    assert!(tag(&session, SNOOZE_WOKE_AT_TAG).is_some());
    assert!(session.read_meta(|m| m.unread), "waking from snooze marks the chat unread");

    // 2. Snooze until-needed: wakes immediately when agent needs the user, with unread mark.
    hub.mark_read_answered(&session).unwrap();
    assert!(!session.read_meta(|m| m.unread));
    assert!(hub.snooze(&session, SnoozeUntil::UntilNeeded).unwrap());
    assert_eq!(tag(&session, SNOOZED_UNTIL_TAG).as_deref(), Some(UNTIL_NEEDED));
    assert_eq!(tag(&session, SNOOZE_WOKE_AT_TAG), None);

    hub.wake_snoozed_on_agent_needs_user(&session);
    assert_eq!(tag(&session, SNOOZED_UNTIL_TAG), None);
    assert!(tag(&session, SNOOZE_WOKE_AT_TAG).is_some());
    assert!(session.read_meta(|m| m.unread), "early wake marks the chat unread");

    // 3. Person prompt wakes a snoozed chat without stamping snoozeWokeAt.
    hub.mark_read_answered(&session).unwrap();
    assert!(hub.snooze(&session, SnoozeUntil::UntilNeeded).unwrap());
    hub.wake_snoozed_on_person_prompt(&session);
    assert_eq!(tag(&session, SNOOZED_UNTIL_TAG), None);
    assert_eq!(tag(&session, SNOOZE_WOKE_AT_TAG), None);

    hub.shutdown_all().await;
}
