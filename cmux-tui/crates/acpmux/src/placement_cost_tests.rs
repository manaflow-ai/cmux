use super::*;

fn registry() -> Value {
    json!({
        "lane_place": {"hourly_usd": {"about": "x", "c4d-standard-16": 0.756, "e2-standard-8": 0.268}},
        "machines": {
            "gcp-lane-a": {"gcp": {"machine_type": "c4d-standard-16"}},
            "gcp-lane-b": {"aliases": ["b"], "lanes": {"machine_type": "e2-standard-8"}},
            "studio": {"lanes": {}},
            "fs-lane": {"provider": "freestyle"},
        }
    })
}

#[test]
fn rent_reads_the_machine_type_price_and_owned_machines_are_free() {
    let r = registry();
    assert_eq!(rent(Some(&r), "gcp-lane-a"), Some(0.756));
    assert_eq!(rent(Some(&r), "B.local"), Some(0.268), "by alias, canonical");
    assert_eq!(rent(Some(&r), "studio"), Some(0.0));
    assert_eq!(rent(Some(&r), "fs-lane"), None, "a provider host with no price is unknown");
    assert_eq!(rent(Some(&r), "nowhere"), None);
    assert_eq!(rent(None, "studio"), None);
}

#[test]
fn host_rows_hand_the_program_rent_and_take_its_costs_in_order() {
    let r = registry();
    let seen = std::cell::RefCell::new(Value::Null);
    let program = |req: &Value| {
        *seen.borrow_mut() = req.clone();
        Some(json!({"costs": [{"totalUsd": 1.0}, {"totalUsd": 0.0}]}))
    };
    let costs = host_costs_with(
        Some(&r),
        &[("gcp-lane-a", false), ("studio", true)],
        Work::Agent,
        &program,
    );
    assert_eq!(costs, vec![json!({"totalUsd": 1.0}), json!({"totalUsd": 0.0})]);
    assert_eq!(
        *seen.borrow(),
        json!({"work": "agent", "nodes": [
            {"name": "gcp-lane-a", "rentUsdPerHour": 0.756, "rttMs": null},
            {"name": "studio", "rentUsdPerHour": 0.0, "rttMs": 0.0},
        ]})
    );
}

#[test]
fn without_the_program_or_with_a_short_answer_every_cost_is_null() {
    let r = registry();
    let hosts = [("gcp-lane-a", false), ("studio", true)];
    assert_eq!(
        host_costs_with(Some(&r), &hosts, Work::Build, &|_| None),
        vec![Value::Null, Value::Null]
    );
    let short = |_: &Value| Some(json!({"costs": [{"totalUsd": 1.0}]}));
    assert_eq!(
        host_costs_with(Some(&r), &hosts, Work::Build, &short),
        vec![Value::Null, Value::Null]
    );
    assert!(host_costs_with(Some(&r), &[], Work::Build, &|_| None).is_empty());
}
