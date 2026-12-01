use super::*;

/// A stub account mid-period: Pro, 3 of 5 machines running, 2 saved, part of the pool spent.
fn plan_answer() -> Value {
    json!({
        "plan_id": "next_pro",
        "upgrade_plan": "next_max",
        "limits": {
            "max_active": 5, "max_saved": 10, "memory_options_mb": [4096, 8192],
            "locked_memory_options_mb": [], "vm_hours_included": 100
        },
        "usage": {"active": 3, "saved": 2, "vm_hours_used": 40, "period_end": 1_798_761_600_i64},
        "spend_cap": {
            "state": "under", "spent_usd": 30.0, "cap_usd": 60.0, "included_usd": 20.0,
            "overage_usd": 40.0, "period_end": 1_798_761_600_000_i64, "checked_at": null,
            "pause_at": null, "paused_at": null
        }
    })
}

fn usage_answer() -> Value {
    json!({
        "period": "2026-12", "as_of": 1_796_000_000_000_i64, "metered_since": null,
        "vcpu_seconds": 0, "memory_gib_seconds": 0, "stored_gib_seconds": 0,
        "usd": {"vcpu": 0, "memory": 0, "stored": 0, "total": 0}, "gaps": [],
        "payment_method": {"attached": true, "brand": "visa", "last4": "4242"},
        "stripe_mode": "test",
        "plan": {"included_minutes": 6000, "used_minutes": 5100, "remaining_minutes": 900, "overage_usd": 0}
    })
}

fn awake() -> Awake {
    Awake { machines: 3, vcpus: 12, memory_gib: 48.0, complete: true }
}

fn find<'a>(summary: &'a Summary, id: &str) -> &'a Meter {
    summary.meters.iter().find(|meter| meter.id == id).unwrap_or_else(|| panic!("no {id} meter"))
}

#[test]
fn a_stub_account_reads_as_five_meters() {
    let summary = summarize(&plan_answer(), Some(&usage_answer()), Some(&awake()));
    assert!(summary.has_plan);
    assert_eq!(summary.plan_name, "Pro");
    assert_eq!(summary.upgrade_plan.as_deref(), Some("next_max"));
    assert_eq!(summary.period_end_ms, Some(1_798_761_600_000));
    let ids: Vec<_> = summary.meters.iter().map(|meter| meter.id).collect();
    assert_eq!(
        ids,
        ["machine_hours", "machines_running", "memory", "saved_machines", "spend_past_plan"]
    );
    // The plan's minutes win over plan.get's hours: 5100 of 6000 minutes, 85%: near.
    let hours = find(&summary, "machine_hours");
    assert_eq!((hours.used, hours.limit, hours.left), (85.0, Some(100.0), Some(15.0)));
    assert_eq!(hours.state, MeterState::Near);
    let running = find(&summary, "machines_running");
    assert_eq!((running.used, running.limit, running.state), (3.0, Some(5.0), MeterState::Ok));
    let memory = find(&summary, "memory");
    assert_eq!((memory.used, memory.limit, memory.state), (48.0, None, MeterState::NoLimit));
    // $30 spent of a $20 pool: $10 past the plan, of the $40 overage allowed.
    let past = find(&summary, "spend_past_plan");
    assert_eq!((past.used, past.limit, past.left), (10.0, Some(40.0), Some(30.0)));
    let card = summary.payment.as_ref().unwrap();
    assert_eq!((card.attached, card.last4.as_deref()), (true, Some("4242")));
    assert!(summary.test_mode);
    assert!(summary.missing.is_empty());
}

#[test]
fn free_plan_has_no_plan() {
    let summary = summarize(&json!({"plan_id": "free", "limits": {}, "usage": {}}), None, None);
    assert!(!summary.has_plan);
    assert_eq!(summary.plan_name, "Free");
    assert!(summary.meters.is_empty());
    assert_eq!(summary.missing, ["usage", "machines"]);
}

#[test]
fn a_platform_unlimited_count_is_no_limit() {
    let mut plan = plan_answer();
    plan["limits"]["max_active"] = json!(9_007_199_254_740_991_u64);
    let summary = summarize(&plan, None, None);
    let running = find(&summary, "machines_running");
    assert_eq!((running.limit, running.left, running.fraction), (None, None, None));
    assert_eq!(running.state, MeterState::NoLimit);
}

#[test]
fn without_the_minutes_the_hours_come_from_the_plan() {
    let summary = summarize(&plan_answer(), None, None);
    let hours = find(&summary, "machine_hours");
    assert_eq!((hours.used, hours.limit), (40.0, Some(100.0)));
}

#[test]
fn overage_off_makes_any_spend_past_the_plan_over() {
    let mut plan = plan_answer();
    plan["spend_cap"]["overage_usd"] = Value::Null;
    plan["spend_cap"]["spent_usd"] = json!(25.0);
    let summary = summarize(&plan, None, None);
    let past = find(&summary, "spend_past_plan");
    assert_eq!((past.used, past.limit, past.state), (5.0, Some(0.0), MeterState::Over));
}

#[test]
fn over_a_limit_clamps_the_bar_and_leaves_nothing() {
    let over = meter("machine_hours", "hours", 130.0, Some(100.0));
    assert_eq!((over.fraction, over.left, over.state), (Some(1.0), Some(0.0), MeterState::Over));
    let none_used = meter("spend_past_plan", "usd", 0.0, Some(0.0));
    assert_eq!(none_used.state, MeterState::Ok);
}

#[test]
fn the_plan_may_come_wrapped() {
    let summary = summarize(&json!({"value": {"plan": plan_answer()}}), None, None);
    assert_eq!(summary.plan_id, "next_pro");
}

#[test]
fn render_names_each_meter_and_what_is_missing() {
    let text = render(&summarize(&plan_answer(), None, Some(&awake())));
    assert!(text.starts_with("Plan: Pro\n"));
    assert!(text.contains("Machines running  3 of 5 (2 left)"));
    assert!(text.contains("Memory in use     48 GiB (no limit)"));
    assert!(text.contains("(usage could not be read; run again to retry)"));
}
