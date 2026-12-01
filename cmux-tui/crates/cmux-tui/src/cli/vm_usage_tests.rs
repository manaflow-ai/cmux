use super::*;

fn usage_answer() -> Value {
    json!({
        "period": "2026-11",
        "as_of": 1_795_960_000_000_i64,
        "metered_since": 1_793_491_200_000_i64,
        "vcpu_seconds": 72_000,
        "memory_gib_seconds": 288_000,
        "stored_gib_seconds": 26_280_000,
        "usd": {"vcpu": 0.9, "memory": 1.16, "stored": 1.0, "total": 3.06},
        "gaps": [],
        "payment_method": {"attached": false},
        "stripe_mode": "test",
        // The wire's whole CloudUsagePlan: a partial one does not decode, and the summary then refuses the answer.
        "plan": {"plan_id": "next_team", "kind": "monthly", "included_minutes": 90000, "released_minutes": 90000,
                 "next_release_at": null, "used_minutes": 1200, "remaining_minutes": 88800, "percent": 1.3,
                 "overage_minutes": 0, "overage_usd": 0, "overage_vcpu_hour_usd": 0.05, "ends_at": null}
    })
}

fn machine(status: &str, cpu: i64, memory_mb: i64) -> Value {
    json!({
        "id": "m1", "team": "t1", "creator": "u1", "name": null,
        "size": {"cpu": cpu, "memory_mb": memory_mb},
        "status": status,
        "image": {"id": "img", "daemon_version": null},
        "host": null, "classic": false, "created_at": 0, "last_active_at": null,
        "idle_policy": {"idle_seconds": 600}, "error": null, "revision": "r1"
    })
}

#[test]
fn machine_fixture_is_a_real_wire_row() {
    let row: cmux_cloud_wire::CloudMachine =
        serde_json::from_value(machine("running", 4, 8192)).expect("fixture matches the wire");
    assert_eq!(row.size.cpu, Some(4));
}

#[test]
fn summary_keeps_the_meter_numbers_and_converts_units() {
    let view = summarize(&usage_answer(), None).unwrap();
    assert_eq!(view.vcpu_seconds, 72_000.0);
    assert_eq!(view.vcpu_hours, 20.0);
    assert_eq!(view.memory_gib_hours, 80.0);
    assert!((view.stored_gib_months - 10.0).abs() < 1e-9);
    // The server's dollars, untouched: no second price.
    assert_eq!(view.usd["total"], json!(3.06));
    assert_eq!(view.plan.as_ref().unwrap()["remaining_minutes"], json!(88800));
}

#[test]
fn non_finite_and_negative_meters_read_as_zero() {
    let mut raw = usage_answer();
    raw["vcpu_seconds"] = json!("NaN");
    raw["memory_gib_seconds"] = json!(-5);
    let view = summarize(&raw, None).unwrap();
    assert_eq!(view.vcpu_seconds, 0.0);
    assert_eq!(view.memory_gib_seconds, 0.0);
}

#[test]
fn awake_counts_running_and_starting_machines_only() {
    let machines = [
        machine("running", 4, 8192),
        machine("starting", 2, 4096),
        machine("paused", 16, 65536),
        machine("failed", 8, 16384),
    ];
    let awake = count_awake(&machines, true);
    assert_eq!(awake, Awake { machines: 2, vcpus: 6, memory_gib: 12.0, complete: true });
}

#[test]
fn an_unreadable_row_marks_the_count_partial_not_zero() {
    let rows = [machine("running", 4, 8192), json!({"status": 7}), json!({"status": "running"})];
    let awake = count_awake(&rows, true);
    assert_eq!(awake, Awake { machines: 2, vcpus: 4, memory_gib: 8.0, complete: false });
}

#[test]
fn render_shows_both_units_awake_and_gaps() {
    let mut raw = usage_answer();
    raw["gaps"] = json!(["m1:2026-11-29T13:00Z"]);
    let awake = Awake { machines: 1, vcpus: 4, memory_gib: 8.0, complete: false };
    let text = render(&summarize(&raw, Some(awake)).unwrap());
    assert!(text.contains("Cloud usage, 2026-11"), "{text}");
    assert!(text.contains("20.0 vCPU-h") && text.contains("(72000 vCPU-s)"), "{text}");
    assert!(text.contains("$3.06"), "{text}");
    assert!(text.contains("1200 of 90000 machine min, 88800 left"), "{text}");
    assert!(text.contains("Awake now: 1+ machine (4 vCPU, 8.00 GiB)"), "{text}");
    assert!(text.contains("not counted yet"), "{text}");
}

#[test]
fn render_without_machine_list_says_unknown() {
    let text = render(&summarize(&usage_answer(), None).unwrap());
    assert!(text.contains("Awake now: unknown"), "{text}");
}

#[test]
fn since_must_name_the_served_period() {
    assert!(check_since(None, "2026-11").is_ok());
    assert!(check_since(Some("2026-11"), "2026-11").is_ok());
    assert!(check_since(Some("2026-10"), "2026-11").unwrap_err().contains("current period"));
    assert!(check_since(Some("last-week"), "2026-11").unwrap_err().contains("YYYY-MM"));
}

#[test]
fn parse_reads_since_and_help() {
    let words = |list: &[&str]| list.iter().map(|w| (*w).to_owned()).collect::<Vec<_>>();
    assert!(parse(&words(&["--help"])).unwrap().is_none());
    assert_eq!(
        parse(&words(&["--since", "2026-11"])).unwrap().unwrap().since.as_deref(),
        Some("2026-11")
    );
    assert_eq!(
        parse(&words(&["--since=2026-11"])).unwrap().unwrap().since.as_deref(),
        Some("2026-11")
    );
    assert!(parse(&words(&["--since"])).is_err());
    assert!(parse(&words(&["bogus"])).is_err());
}

#[test]
fn only_cloud_usage_is_claimed() {
    let words = |list: &[&str]| list.iter().map(|w| (*w).to_owned()).collect::<Vec<_>>();
    assert_eq!(run_if_requested(&words(&["usage", "insights"])), None);
    assert_eq!(run_if_requested(&words(&["cloud", "pause-all"])), None);
    assert_eq!(run_if_requested(&words(&["cloud", "usage", "--help"])), Some(0));
    assert_eq!(run_if_requested(&words(&["cloud", "usage", "bogus"])), Some(2));
}

#[test]
fn the_raw_op_keeps_the_real_ops_catalog_row() {
    assert_eq!(<Raw<CloudUsageCurrentOp> as Op>::NAME, "cloud.usage.current");
    assert_eq!(<Raw<CloudMachineListOp> as Op>::NAME, "cloud.machine.list");
    assert_eq!(<Raw<CloudUsageCurrentOp> as Op>::CLASS, cmux_cloud_wire::WireClass::Read);
}

#[test]
fn an_app_answer_wrapped_in_value_reads_as_the_op_object() {
    // Production 2026-12-01: the app answered `data: {value: {...}}` and `cmux vm usage` said "missing field `period`".
    let wrapped = json!({"ok": true, "data": {"value": usage_answer()}});
    let view = summarize(&op_data(&wrapped), None).expect("the wrapped answer reads");
    assert_eq!(view.period, "2026-11");
    let list = json!({"ok": true, "data": {"value": {"machines": [machine("running", 2, 4096)], "next_cursor": null}}});
    assert_eq!(op_data(&list)["machines"].as_array().map(Vec::len), Some(1));
    // A bare object (an app before the envelope) still reads, and nothing reads as null.
    assert_eq!(op_data(&json!({"ok": true, "data": usage_answer()}))["period"], "2026-11");
    assert_eq!(op_data(&json!({"ok": true})), Value::Null);
}
