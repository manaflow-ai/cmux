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
        "plan": {"included_minutes": 24_000, "used_minutes": 20_400, "remaining_minutes": 3_600, "overage_usd": 0}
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
    assert_eq!(summary.plan_name, "cmux NEXT Pro");
    assert_eq!(summary.upgrade_plan.as_deref(), Some("next_max"));
    assert_eq!(summary.period_end_ms, Some(1_798_761_600_000));
    let ids: Vec<_> = summary.meters.iter().map(|meter| meter.id).collect();
    assert_eq!(
        ids,
        ["machine_hours", "machines_running", "memory", "saved_machines", "spend_past_plan"]
    );
    // The plan's vCPU-minutes win over plan.get's hours: 20,400 of 24,000 vCPU-min = 85 of 100 standard (4 vCPU) hours, 85%: near.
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
    assert_eq!(summary.plan_name, "free");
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
    // The plan names Austin's cmux NEXT plans use (#72049).
    assert!(text.starts_with("Plan: cmux NEXT Pro\n"), "{text}");
    assert!(text.contains("Machines running  3 of 5 (2 left)"));
    assert!(text.contains("Memory in use     48 GiB (no limit)"));
    assert!(text.contains("(usage: not read, so its meters are left out)"));
}

#[test]
fn next_pro_pool_converts_vcpu_minutes_to_standard_hours_and_hides_overage_meter() {
    let plan = json!({
        "plan_id": "next_pro",
        "upgrade_plan": "next_max",
        "limits": {"max_active": 32, "max_saved": 100, "max_concurrent_memory_gib": 512},
        "usage": {"active": 6, "saved": 14, "period_end": 1_798_761_600_000_i64},
        "pool": {
            "included_minutes": 225_000,
            "used_minutes": 75_000,
            "overage_usd": 0.0,
            "spend_limit_usd": 0.0,
            "period_end": 1_798_761_600_000_i64
        }
    });
    let summary = summarize(&plan, None, Some(&awake()));
    let hours = find(&summary, "machine_hours");
    assert_eq!((hours.used, hours.limit, hours.left), (312.5, Some(937.5), Some(625.0)));
    let memory = find(&summary, "memory");
    assert_eq!((memory.used, memory.limit, memory.state), (48.0, Some(512.0), MeterState::Ok));
    assert!(summary.meters.iter().all(|m| m.id != "spend_past_plan"));
}

#[test]
fn next_max_pool_reports_spend_past_plan_against_spend_limit() {
    let plan = json!({
        "plan_id": "next_max",
        "upgrade_plan": null,
        "limits": {"max_active": 64, "max_saved": 300},
        "usage": {"active": 10, "saved": 40},
        "pool": {
            "included_minutes": 900_000,
            "used_minutes": 924_000,
            "overage_usd": 82.4,
            "spend_limit_usd": 100.0,
            "period_end": 1_798_761_600_000_i64
        }
    });
    let summary = summarize(&plan, None, None);
    assert_eq!(summary.period_end_ms, Some(1_798_761_600_000));
    let hours = find(&summary, "machine_hours");
    assert_eq!((hours.used, hours.limit, hours.state), (3850.0, Some(3750.0), MeterState::Over));
    let past = find(&summary, "spend_past_plan");
    assert_eq!((past.used, past.limit, past.state), (82.4, Some(100.0), MeterState::Near));
}

/// The router's `/v1/inference/included` answer for a NEXT Pro team (cmux-platform PlanInclusion.ts).
fn included_answer(used: f64) -> Value {
    json!({
        "state": "included", "plan": "next_pro", "plan_label": "Pro",
        "models": [{"id": "particle-ai/particle-1", "name": "Particle-1"}, {"id": "anthropic/claude-opus-5.5", "name": "Claude Opus 5.5"}],
        "monthly_usd": 15.0, "daily_usd": 3.0, "used_usd": used, "used_today_usd": 0.5,
        "resets_at": 1_798_761_600_000_i64
    })
}

/// The same answer from the router with plan credits (a fixture amount: the router decides it).
fn included_credits(used: f64) -> Value {
    let mut answer = included_answer(used / 110.0);
    let fields = answer.as_object_mut().expect("an object");
    fields.insert("monthly_credits".into(), json!(1_500));
    fields.insert("daily_credits".into(), json!(300));
    fields.insert("used_credits".into(), json!(used));
    fields.insert("used_today_credits".into(), json!(40));
    answer
}

#[test]
fn the_plans_included_models_read_in_plan_credits_when_the_router_answers_them() {
    let summary =
        with_included(summarize(&plan_answer(), None, None), Some(&included_credits(1_200.0)));
    let models = find(&summary, "ai_models");
    assert_eq!(
        (models.unit, models.used, models.limit, models.left),
        ("credits", 1_200.0, Some(1_500.0), Some(300.0))
    );
    assert_eq!(models.state, MeterState::Near);
    assert!(
        render(&summary)
            .contains("AI models         1200 credits of 1500 credits (300 credits left)"),
        "{}",
        render(&summary)
    );
    // Credits used up: over, nothing left.
    let over = included_meter(&included_credits(1_520.0)).expect("a meter");
    assert_eq!((over.left, over.state), (Some(0.0), MeterState::Over));
}

#[test]
fn the_plans_included_models_read_as_one_usd_meter() {
    let summary =
        with_included(summarize(&plan_answer(), None, None), Some(&included_answer(12.0)));
    let models = find(&summary, "ai_models");
    assert_eq!(
        (models.unit, models.used, models.limit, models.left),
        ("usd", 12.0, Some(15.0), Some(3.0))
    );
    assert_eq!(models.state, MeterState::Near);
    assert!(!summary.missing.contains(&"models"));
    // Last, after the machine meters, so the page keeps its order.
    assert_eq!(summary.meters.last().map(|meter| meter.id), Some("ai_models"));
    assert!(render(&summary).contains("AI models         $12.00 of $15.00 ($3.00 left)"));
}

#[test]
fn a_used_up_allowance_is_over_and_never_left_below_zero() {
    let models = included_meter(&included_answer(16.5)).expect("a meter");
    assert_eq!(
        (models.left, models.fraction, models.state),
        (Some(0.0), Some(1.0), MeterState::Over)
    );
}

#[test]
fn no_allowance_is_no_meter_and_not_missing() {
    for state in ["off", "none"] {
        let answer =
            json!({"state": state, "plan": null, "models": [], "monthly_usd": 0, "used_usd": 0});
        assert_eq!(included_meter(&answer), None, "{state}");
        let summary = with_included(summarize(&plan_answer(), None, None), Some(&answer));
        assert!(summary.meters.iter().all(|meter| meter.id != "ai_models"), "{state}");
        assert!(!summary.missing.contains(&"models"), "{state}");
    }
    // An answer without its amount is not read as a zero allowance.
    assert_eq!(included_meter(&json!({"state": "included", "used_usd": 1})), None);
}

#[test]
fn a_failed_included_read_is_named_missing() {
    let summary = with_included(summarize(&plan_answer(), None, None), None);
    assert!(summary.meters.iter().all(|meter| meter.id != "ai_models"));
    assert!(summary.missing.contains(&"models"));
}

/// Seeded secrets on the wire (cmux_egress::capture): the person's sign-in rides only in
/// `Authorization` of the included-models read. tests/egress_seeded.json names this test for
/// `cmux_tui::cli::billing_usage`.
#[test]
fn seeded_sign_in_rides_only_in_authorization() {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    cmux_egress::capture::install().unwrap();
    let sign_in = "SEEDbillingUsageBearer-6d1e";
    let source =
        crate::cli::inference_gateway::TokenSource::Command(format!("printf %s {sign_in}"));
    // The capture server answers `200 {}`: an object, read as the included models' answer.
    let _ = read_included_with(&source, &|_| None);
    let sent = cmux_egress::capture::requests_to("cmux-platform-production.debussy.workers.dev");
    assert!(sent.iter().any(|r| r.method == "GET" && r.target == INCLUDED_PATH), "{sent:?}");
    let places = cmux_egress::capture::leaks(sign_in);
    assert!(!places.is_empty(), "{sent:?}");
    assert!(places.iter().all(|p| p.ends_with(": header authorization")), "{places:?}");
}
