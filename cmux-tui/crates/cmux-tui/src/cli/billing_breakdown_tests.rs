use serde_json::json;

use super::*;

const HOUR: i64 = 3_600_000;
/// 2026-12-01T00:00Z.
const DEC_1: i64 = 1_796_083_200_000;

/// Fixture rates (round numbers, not the list prices).
fn usage() -> Value {
    json!({
        "period": "2026-12", "as_of": DEC_1,
        "vcpu_seconds": 4 * 3600 * 10, "memory_gib_seconds": 16 * 3600 * 10,
        "stored_gib_seconds": 730 * 3600 * 20,
        "usd": {"vcpu": 1, "memory": 1, "stored": 1, "total": 3},
        "rates": {"vcpu_hour_usd": 0.5, "memory_gib_hour_usd": 0.25, "stored_gib_month_usd": 2},
        "plan": {"included_minutes": 24_000, "released_minutes": 6_000, "next_release_at": DEC_1 / 1000,
                 "overage_vcpu_hour_usd": 0.5}
    })
}

#[test]
fn rates_count_in_the_standard_machine() {
    let rates = rates(Some(&usage()), 4.0).unwrap();
    assert_eq!((rates.standard_vcpus, rates.standard_memory_gib), (4.0, 16.0));
    assert_eq!((rates.included_hours, rates.released_hours), (Some(100.0), Some(25.0)));
    assert_eq!(rates.next_release_ms, Some(DEC_1));
    assert_eq!(rates.overage_hour_usd, Some(2.0));
    assert_eq!(rates.stored_gib_month_usd, Some(2.0));
    assert_eq!(rates(None, 4.0), None);
    assert_eq!(rates(Some(&json!({"period": "2026-12"})), 4.0), None);
}

#[test]
fn the_period_reads_in_hours_and_gib_months() {
    let period = period(Some(&usage()), 4.0).unwrap();
    assert_eq!(period.name, "2026-12");
    assert_eq!((period.vcpu_hours, period.standard_hours), (40.0, 10.0));
    assert_eq!((period.memory_gib_hours, period.stored_gib_months), (160.0, 20.0));
    assert_eq!(period.usd, Some(3.0));
}

#[test]
fn stretches_split_at_utc_midnight_and_an_open_one_runs_to_until() {
    let board = json!({"usage": {
        "since": DEC_1 - 2 * 24 * HOUR, "until": DEC_1 + 6 * HOUR,
        "intervals": [
            // 22:00 to 02:00 across midnight: 2 h each side.
            {"machineId": "a", "startedAt": DEC_1 - 2 * HOUR, "endedAt": DEC_1 + 2 * HOUR, "hourlyUsd": 1.0},
            // Still running since 03:00: 3 h to until.
            {"machineId": "b", "startedAt": DEC_1 + 3 * HOUR, "hourlyUsd": 2.0}
        ],
        "coverage": {"scope": "team", "recordedHistory": "all"}
    }});
    let by_day = by_day(&board).unwrap();
    let hours: Vec<f64> = by_day.days.iter().map(|day| day.machine_hours).collect();
    assert_eq!(hours, [0.0, 2.0, 5.0]);
    assert_eq!(by_day.days[2].day_ms, DEC_1);
    assert_eq!(by_day.days[2].usd, 2.0 + 6.0);
    assert!(by_day.complete);
}

#[test]
fn hidden_machines_or_cut_history_mark_the_days_incomplete() {
    let board = json!({"usage": {
        "since": DEC_1, "until": DEC_1 + HOUR, "intervals": [],
        "coverage": {"scope": "visible", "recordedHistory": "all"}
    }});
    assert!(!by_day(&board).unwrap().complete);
    assert_eq!(by_day(&json!({"machines": []})), None);
}
