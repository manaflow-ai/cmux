//! The plan usage limits from Claude Code's `rate_limit_event` (`usage_limits.rs`). Lines as
//! Claude Code 2.1.307 writes them: `utilization` is a 0-1 fraction.

use super::*;

/// The `usageLimits` of each update a line made.
async fn limits(t: &Translator, line: Value) -> Vec<Value> {
    t.inbound(&line)
        .await
        .iter()
        .filter_map(|m| match m {
            Message::Notification { params, .. } => {
                params.as_ref()?.pointer("/update/_meta/acpmux/usageLimits").cloned()
            }
            _ => None,
        })
        .collect()
}

fn event(info: Value) -> Value {
    json!({"type": "rate_limit_event", "rate_limit_info": info, "uuid": "u-1", "session_id": "s-1"})
}

#[tokio::test]
async fn a_rate_limit_event_names_each_window_in_percent() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let got = limits(
        &t,
        event(json!({
            "status": "allowed_warning",
            "rateLimitType": "seven_day_opus",
            "utilization": 0.815,
            "resetsAt": 1_790_000_000,
            "unifiedWindows": {
                "five_hour": {"utilization": 0.07, "resetsAt": 1_789_000_000},
                "seven_day": {"utilization": 0.4, "resetsAt": 1_790_500_000},
                "seven_day_fable": {"utilization": 0.123, "resetsAt": 1_790_600_000},
                "seven_day_overage_included": {"utilization": 0.1, "resetsAt": 1_790_500_000},
            },
            "isUsingOverage": false,
        })),
    )
    .await;
    assert_eq!(
        got,
        vec![json!({"windows": [
            {"id": "session", "usedPercent": 7.0, "resetsAt": 1_789_000_000},
            {"id": "weekly", "usedPercent": 40.0, "resetsAt": 1_790_500_000},
            {"id": "weekly_fable", "usedPercent": 12.3, "resetsAt": 1_790_600_000},
            {"id": "weekly_opus", "usedPercent": 81.5, "resetsAt": 1_790_000_000},
        ]})]
    );
}

#[tokio::test]
async fn fable_usage_follows_the_scope_across_model_switches() {
    let t = Translator::new("acp-1".into(), "default", "opus", "default");
    let got = limits(
        &t,
        event(json!({
            "unifiedWindows": {"seven_day": {"utilization": 0.21}},
            "usageScopes": {
                "claimed": {"usage_scope": "opus", "utilization": 0.7},
                "others": {"fable": {"utilization": 0.375, "resets_at": 2_000}}
            }
        })),
    )
    .await;
    assert_eq!(
        got,
        vec![json!({"windows": [
            {"id": "weekly", "usedPercent": 21.0},
            {"id": "weekly_fable", "usedPercent": 37.5, "resetsAt": 2_000},
        ]})]
    );
    let got = limits(
        &t,
        event(json!({
            "usageScopes": {"claimed": {"usage_scope": "fable", "utilization": 1.1}, "others": {}}
        })),
    )
    .await;
    assert_eq!(
        got,
        vec![json!({"windows": [
            {"id": "weekly", "usedPercent": 21.0},
            {"id": "weekly_fable", "usedPercent": 100.0},
        ]})]
    );
}

#[tokio::test]
async fn the_fable_scope_reading_wins_over_the_unified_fable_window() {
    let unified = json!({"seven_day_fable": {"utilization": 0.2, "resetsAt": 1_000}});
    let t = Translator::new("acp-1".into(), "default", "fable", "default");
    let got = limits(
        &t,
        event(json!({
            "unifiedWindows": unified,
            "usageScopes": {"claimed": {"usage_scope": "fable", "utilization": 0.9, "resets_at": 1_500}}
        })),
    )
    .await;
    assert_eq!(
        got,
        vec![json!({"windows": [{"id": "weekly_fable", "usedPercent": 90.0, "resetsAt": 1_500}]})]
    );
    // A scope reading without a usable utilization leaves the unified window.
    let t = Translator::new("acp-1".into(), "default", "fable", "default");
    let got = limits(
        &t,
        event(json!({
            "unifiedWindows": unified,
            "usageScopes": {"others": {"fable": {"utilization": "most"}}}
        })),
    )
    .await;
    assert_eq!(
        got,
        vec![json!({"windows": [{"id": "weekly_fable", "usedPercent": 20.0, "resetsAt": 1_000}]})]
    );
}

#[tokio::test]
async fn a_later_event_updates_only_its_window() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let both = json!({"status": "allowed", "unifiedWindows": {
        "five_hour": {"utilization": 0.2, "resetsAt": 100},
        "seven_day": {"utilization": 0.3, "resetsAt": 200},
    }});
    limits(&t, event(both)).await;
    // The limiting window alone, past its cap (utilization above 1 reads 100), no reset time.
    let got = limits(
        &t,
        event(json!({"status": "rejected", "rateLimitType": "five_hour", "utilization": 1.25})),
    )
    .await;
    assert_eq!(
        got,
        vec![json!({"windows": [
            {"id": "session", "usedPercent": 100.0},
            {"id": "weekly", "usedPercent": 30.0, "resetsAt": 200},
        ]})]
    );
}

#[tokio::test]
async fn a_malformed_or_overage_only_event_sends_nothing() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    for line in [
        json!({"type": "rate_limit_event"}),
        event(json!("allowed")),
        event(json!({"usageScopes": {"others": {"fable": {"utilization": "half"}}}})),
        event(json!({"usageScopes": {"claimed": {"usage_scope": "other", "utilization": 0.8}}})),
        event(json!({"status": "allowed"})),
        event(json!({"status": "allowed", "rateLimitType": "five_hour"})),
        event(json!({"status": "allowed", "rateLimitType": "five_hour", "utilization": "half"})),
        event(json!({"status": "allowed", "rateLimitType": "overage", "utilization": 0.5})),
        event(json!({"status": "allowed", "unifiedWindows": [1, 2]})),
        event(json!({"status": "allowed", "unifiedWindows": {"seven_day": "full"}})),
        event(json!({"status": "allowed", "unifiedWindows": {
            "seven_day_overage_included": {"utilization": 0.5, "resetsAt": 1},
        }})),
    ] {
        assert!(t.inbound(&line).await.is_empty(), "{line}");
    }
    // A later good event is not mixed with anything from those.
    let got = limits(
        &t,
        event(json!({"status": "allowed", "rateLimitType": "seven_day_sonnet",
        "utilization": 0, "resetsAt": "soon"})),
    )
    .await;
    assert_eq!(got, vec![json!({"windows": [{"id": "weekly_sonnet", "usedPercent": 0.0}]})]);
}

#[test]
fn saved_limits_keep_the_windows_a_newer_one_does_not_name() {
    let saved = json!({"plan": "max", "windows": [
        {"id": "session", "usedPercent": 10.0, "resetsAt": 1},
        {"id": "weekly", "usedPercent": 20.0, "resetsAt": 2},
    ]});
    let newer = json!({"windows": [
        {"id": "weekly", "usedPercent": 25.0, "resetsAt": 2},
        {"id": "weekly_opus", "usedPercent": 5.0},
    ]});
    assert_eq!(
        merge_usage_limits(Some(&saved), &newer),
        json!({"plan": "max", "windows": [
            {"id": "session", "usedPercent": 10.0, "resetsAt": 1},
            {"id": "weekly", "usedPercent": 25.0, "resetsAt": 2},
            {"id": "weekly_opus", "usedPercent": 5.0},
        ]})
    );
    assert_eq!(merge_usage_limits(None, &newer), newer);
}

#[test]
fn only_a_used_up_window_is_a_limit_reached() {
    assert!(!usage_limit_reached(None, 1_000));
    assert!(!usage_limit_reached(Some(&json!({"windows": []})), 1_000));
    let some = json!({"windows": [{"id": "session", "usedPercent": 99.5}, {"id": "weekly", "usedPercent": 40.0}]});
    assert!(!usage_limit_reached(Some(&some), 1_000));
    let full = json!({"windows": [{"id": "session", "usedPercent": 10.0}, {"id": "weekly", "usedPercent": 100.0}]});
    assert!(usage_limit_reached(Some(&full), 1_000));
    // A used-up window whose reset time passed is no longer reached.
    let resets = json!({"windows": [{"id": "session", "usedPercent": 100.0, "resetsAt": 2_000}]});
    assert!(usage_limit_reached(Some(&resets), 1_999));
    assert!(!usage_limit_reached(Some(&resets), 2_000));
}

/// Claude Code retrying a refused model call (`api_retry`, 2.1.332) says so as `modelRetry`, so
/// the turn's activity names it (`hub/activity.rs`) instead of a silent running turn.
#[tokio::test]
async fn an_api_retry_names_the_model_retry() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let line = json!({"type": "system", "subtype": "api_retry", "attempt": 3, "max_retries": 10,
        "retry_delay_ms": 4000, "error_status": 429, "error": "rate_limit",
        "uuid": "u-2", "session_id": "s-1"});
    let got: Vec<Value> = t
        .inbound(&line)
        .await
        .iter()
        .filter_map(|m| match m {
            Message::Notification { params, .. } => {
                params.as_ref()?.pointer("/update/_meta/acpmux/modelRetry").cloned()
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        got,
        vec![json!({"attempt": 3, "maxRetries": 10, "retryDelayMs": 4000,
            "errorStatus": 429, "error": "rate_limit"})]
    );
}
