use super::*;
use std::time::Duration;

#[test]
fn a_background_task_keeps_the_chat_up_at_least_seven_minutes() {
    assert_eq!(period_for(NextEvent::BgTask, Duration::from_secs(120)), BG_TASK_IDLE);
    // A longer configured period is kept.
    let long = Duration::from_secs(900);
    assert_eq!(period_for(NextEvent::BgTask, long), long);
}

#[test]
fn a_far_continuation_sleeps_after_thirty_seconds() {
    assert_eq!(period_for(NextEvent::FarResume, Duration::from_secs(120)), FAR_RESUME_IDLE);
    // A shorter configured period is kept.
    let short = Duration::from_secs(5);
    assert_eq!(period_for(NextEvent::FarResume, short), short);
}

#[test]
fn a_slow_resume_keeps_the_chat_warm_at_least_ten_minutes() {
    assert_eq!(period_for(NextEvent::SlowResume, Duration::from_secs(120)), SLOW_RESUME_IDLE);
    // A longer configured period is kept.
    let long = Duration::from_secs(900);
    assert_eq!(period_for(NextEvent::SlowResume, long), long);
}

#[test]
fn nothing_known_keeps_the_configured_period() {
    let idle = Duration::from_secs(120);
    assert_eq!(period_for(NextEvent::Unknown, idle), idle);
}

#[tokio::test]
async fn hub_next_event_extends_idle_period_for_slow_resuming_sessions_only() {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    let idle = crate::hub::IDLE_CHILD;

    // Fast or unmeasured resume keeps the 2-minute default.
    assert_eq!(hub.next_event(&session), NextEvent::Unknown);
    assert_eq!(hub.idle_period_for(&session, idle), idle);

    session
        .idle_rhythm
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .record_resume_ms(SLOW_RESUME_THRESHOLD_MS - 1);
    assert_eq!(hub.next_event(&session), NextEvent::Unknown);
    assert_eq!(hub.idle_period_for(&session, idle), idle);

    // At or above SLOW_RESUME_THRESHOLD_MS, keep the warm harness for 10 minutes.
    session
        .idle_rhythm
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .record_resume_ms(SLOW_RESUME_THRESHOLD_MS);
    assert_eq!(hub.next_event(&session), NextEvent::SlowResume);
    assert_eq!(hub.idle_period_for(&session, idle), SLOW_RESUME_IDLE);

    // Host overload still sheds hidden slow-resuming chats, while keeping shown ones warm.
    assert_eq!(
        crate::hub::host_level::load_idle_period(SLOW_RESUME_IDLE, true, false),
        crate::hub::host_level::LOAD_IDLE
    );
    assert_eq!(
        crate::hub::host_level::load_idle_period(SLOW_RESUME_IDLE, true, true),
        SLOW_RESUME_IDLE
    );
}

#[test]
fn a_wake_names_its_sender() {
    assert_eq!(prompt_wake_cause(true, None), "person");
    assert_eq!(prompt_wake_cause(false, None), "prompt");
    let bg = json!({"kind": "notice", "bgTaskId": "t1"});
    assert_eq!(prompt_wake_cause(false, Some(&bg)), "bg-notice");
    let resume = json!({"kind": "auto_resume", "attempt": 2});
    assert_eq!(prompt_wake_cause(false, Some(&resume)), "auto_resume");
    let msg = json!({"kind": "agent_message", "from": "a"});
    assert_eq!(prompt_wake_cause(false, Some(&msg)), "agent-msg");
    let parked = json!({"kind": "rate_limit_parked"});
    assert_eq!(prompt_wake_cause(false, Some(&parked)), "rate-hold");
    let notice = json!({"kind": "notice"});
    assert_eq!(prompt_wake_cause(false, Some(&notice)), "notice");
    let resent = json!({"kind": "agent_message", "waited": true});
    assert_eq!(prompt_wake_cause(false, Some(&resent)), "outbox");
    let odd = json!({"kind": "something_new"});
    assert_eq!(prompt_wake_cause(false, Some(&odd)), "prompt");
}
