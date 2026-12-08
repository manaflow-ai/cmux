use super::*;
use serde_json::json;

fn facts(v: serde_json::Value) -> Facts {
    serde_json::from_value(v).unwrap()
}

#[test]
fn unset_keeps_half_free_and_snaps_to_the_nearest_stop() {
    assert_eq!(snap(None), 50);
    assert_eq!(snap(Some(f64::NAN)), 50);
    assert_eq!(snap(Some(10.0)), 0);
    assert_eq!(snap(Some(12.5)), 25, "a tie goes to the larger reserve");
    assert_eq!(snap(Some(90.0)), 75);
    assert_eq!(snap(Some(-5.0)), 0);
    let r = row(&facts(json!({"session": "s"})));
    assert_eq!((r.keep, r.index, r.limit, r.used, r.over), (50, 2, 50, None, false));
    assert_eq!(r.stops, vec![0, 25, 50, 75]);
}

#[test]
fn the_reading_is_a_share_of_this_computer_and_the_larger_of_cpu_and_ram() {
    // Reserve 50: the budget is half the computer. 2 of 4 budget cores is a quarter of it;
    // 6 of 8 GB of budget RAM is 37.5%, the larger.
    let reading = json!({
        "reservePercent": 50, "budget": {"cores": 4.0, "rssBytes": 8_000_000_000_u64},
        "agentsCpuCores": 2.0, "agentsRssBytes": 6_000_000_000_u64, "out": []
    });
    let r = row(&facts(json!({"session": "s", "keep": 75, "reading": reading})));
    assert_eq!(r.used, Some(38));
    assert_eq!((r.keep, r.index, r.limit), (75, 3, 25));
    assert!(r.over, "38% used is past the 25% a 75% reserve leaves");
    let r = row(&facts(json!({"session": "s", "keep": 50, "reading": reading})));
    assert!(!r.over);
}

#[test]
fn a_chat_the_rule_holds_out_says_why_and_an_old_daemon_reads_as_unmeasured() {
    let reading = json!({"out": [{"session": "a", "reason": "cpu", "atMs": 1}]});
    let r = row(&facts(json!({"session": "a", "reading": reading})));
    assert_eq!((r.used, r.out.as_deref()), (None, Some("cpu")));
    assert_eq!(row(&facts(json!({"session": "b", "reading": reading}))).out, None);
    let empty = json!({"reservePercent": 50, "budget": {"cores": 0.0, "rssBytes": 0}, "agentsCpuCores": 1.0});
    assert_eq!(row(&facts(json!({"session": "a", "reading": empty}))).used, None);
}

#[test]
fn the_whole_host_pressure_reads_as_its_reserve() {
    let verdict = json!({"ok": true, "reserve": {"out": [{"session": "a", "reason": "memory"}]}});
    assert_eq!(
        row(&facts(json!({"session": "a", "verdict": verdict}))).out.as_deref(),
        Some("memory")
    );
}
