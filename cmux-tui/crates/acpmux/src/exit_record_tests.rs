use super::*;
use crate::close_why::{CloseActor, CloseWhy};
use serde_json::{Value, json};

fn meta(tags: Value) -> SessionMeta {
    let mut m: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s1", "name": "lane-a", "harness": "claude",
        "cwd": "/w/lane-a", "createdAt": 1, "updatedAt": 1, "status": "idle",
        "agentSessionId": "t-1",
    }))
    .unwrap();
    m.tags = serde_json::from_value(tags).unwrap();
    m
}

#[test]
fn the_class_follows_the_outcome_and_the_closer() {
    let lane = meta(json!({"lane.reportsTo": {"value": "coord"}}));
    let class = |why: CloseWhy| ExitClass::of(&CloseRecord::new(why, &lane, 5));
    assert_eq!(class(CloseWhy::by("cli", "x").outcome("done")), ExitClass::Done);
    assert_eq!(class(CloseWhy::by("cli", "x").outcome("dropped")), ExitClass::Dropped);
    assert_eq!(class(CloseWhy::by("harness_exit", "exit 1")), ExitClass::Crashed);
    assert_eq!(class(CloseWhy::by("ttl", "idle")), ExitClass::Killed);
    let plain = meta(json!({}));
    assert_eq!(
        ExitClass::of(&CloseRecord::new(CloseWhy::by("ttl", "idle"), &plain, 5)),
        ExitClass::Dropped
    );
}

#[test]
fn the_record_names_owned_work_and_its_checkpoint() {
    let m = meta(json!({"spawnedBy": {"value": "coord"}, "goal": {"value": "ship exit records"}}));
    let close =
        CloseRecord::new(CloseWhy::actor(CloseActor::new("ttl")).outcome("unfinished"), &m, 42);
    let r = ExitRecord::new(&m, close, vec!["https://github.com/o/r/pull/7".into()]);
    assert_eq!(r.prompt_id(), "exit-s1-42");
    assert_eq!(r.class, ExitClass::Killed);
    assert!(r.owned.any());
    let text = r.text(&[]);
    assert_eq!(
        text,
        "[exit] `lane-a`, which you started, ended killed: unrecorded (closed by ttl). It \
owned: PRs https://github.com/o/r/pull/7; goal \"ship exit records\"; that work is yours now. \
Folder: `/w/lane-a`. Checkpoint: claude transcript `t-1`; read it with `acpmux session tail \
lane-a`."
    );
    let up = r.text(&["mid".into(), "coord".into()]);
    assert!(up.contains("which `mid` < `coord` started (closed, so it comes to you)"), "{up}");
    let v = serde_json::to_value(&r).unwrap();
    assert_eq!(v["class"], "killed");
    assert_eq!(v["owned"]["goal"], "ship exit records");
    assert_eq!(v["transcript"], "t-1");
    assert!(v.get("taint").is_none(), "an untainted record has no taint: {v}");
}

#[test]
fn an_auto_taken_goal_is_named_but_not_handed_to_the_parent() {
    let m = meta(json!({
        "lane.reportsTo": {"value": "coord"},
        "goal": {"value": "infinite-chats"},
        "goal.via": {"value": AUTO_TAKE},
    }));
    let close =
        CloseRecord::new(CloseWhy::actor(CloseActor::new("cli")).outcome("unfinished"), &m, 7);
    let r = ExitRecord::new(&m, close, vec![]);
    assert_eq!(r.owned.goal, None);
    assert_eq!(r.owned.auto_goal.as_deref(), Some("infinite-chats"));
    assert!(!r.owned.any(), "an auto-taken goal alone is nothing to pick up");
    let text = r.text(&[]);
    assert!(!text.contains("yours now"), "{text}");
    assert!(text.contains("held goal \"infinite-chats\" only because an automatic take"), "{text}");
    assert_eq!(serde_json::to_value(&r).unwrap()["owned"]["autoGoal"], "infinite-chats");

    // Kept (the goal.via tag dropped) or taken by hand: the goal is the session's, and passes up.
    let own = meta(json!({"goal": {"value": "infinite-chats"}}));
    let close = CloseRecord::new(CloseWhy::by("cli", "x").outcome("unfinished"), &own, 8);
    let r = ExitRecord::new(&own, close, vec![]);
    assert_eq!(r.owned.goal.as_deref(), Some("infinite-chats"));
    assert_eq!(r.owned.auto_goal, None);
    assert!(r.text(&[]).contains("that work is yours now"));
}

#[test]
fn a_tainted_session_s_record_says_so() {
    let mut m = meta(json!({}));
    m.taint = [("O".to_owned(), 3), ("R".to_owned(), 4)].into();
    let close = CloseRecord::new(CloseWhy::by("cli", "x").outcome("done"), &m, 9);
    let r = ExitRecord::new(&m, close, vec![]);
    assert_eq!(r.taint, "OR");
    let text = r.text(&[]);
    assert!(
        text.contains(" Tainted `OR`: it overrode a guard, it forced a rerun. Folder:"),
        "{text}"
    );
    assert_eq!(serde_json::to_value(&r).unwrap()["taint"], "OR");
}

#[test]
fn the_death_record_names_what_it_slept_on_and_the_host_s_pressure() {
    let m = meta(json!({}));
    let close = CloseRecord::new(CloseWhy::by("ttl", "idle"), &m, 13 * 60_000);
    let wchan = Wchan {
        tool_call_id: "t9".into(),
        title: Some("cargo test".into()),
        started_at: 60_000,
        bound_ms: Some(10 * 60_000),
    };
    let pressure = Pressure {
        level: "warn".into(),
        load1: Some(12.44),
        cores: 8,
        available_ram_fraction: Some(0.061),
        cpu_busy_pct: None,
        over: vec!["load over 8".into()],
    };
    let r = ExitRecord::new(&m, close, vec![]).with_death(Some(wchan), Some(pressure));
    let text = r.text(&[]);
    assert!(
        text.contains(
            " It slept on `cargo test` for 12m (bound 10m, past it). Host pressure: warn: load \
12.4 on 8 cores, 6% RAM free (load over 8). Folder:"
        ),
        "{text}"
    );
    let v = serde_json::to_value(&r).unwrap();
    assert_eq!(v["wchan"]["toolCallId"], "t9");
    assert_eq!(v["wchan"]["boundMs"], 600_000);
    assert_eq!(v["pressure"]["level"], "warn");
    assert_eq!(v["pressure"]["over"][0], "load over 8");
    // Within its bound, untitled, and no meter sample yet: no "past it", the id, no pressure.
    let close = CloseRecord::new(CloseWhy::by("ttl", "idle"), &m, 90_000);
    let wchan =
        Wchan { tool_call_id: "t2".into(), title: None, started_at: 45_000, bound_ms: None };
    let text = ExitRecord::new(&m, close, vec![]).with_death(Some(wchan), None).text(&[]);
    assert!(text.contains(" It slept on `t2` for 45s. Folder:"), "{text}");
    assert!(!text.contains("Host pressure"), "{text}");
}

#[test]
fn spans_read_as_people_say_them() {
    assert_eq!(span(999), "0s");
    assert_eq!(span(59_000), "59s");
    assert_eq!(span(60_000), "1m");
    assert_eq!(span(3_600_000), "1h");
    assert_eq!(span(7_500_000), "2h 5m");
}

#[test]
fn the_parent_tag_reads_in_order() {
    assert_eq!(parent_tag(&meta(json!({}))), None);
    let m = meta(json!({"lane.reportsTo": {"value": "lead"}, "spawnedBy": {"value": " "}}));
    assert_eq!(parent_tag(&m).as_deref(), Some("lead"));
    let m = meta(json!({"lane.reportsTo": {"value": "lead"}, "mux.parent": {"value": "chief"}}));
    assert_eq!(parent_tag(&m).as_deref(), Some("chief"));
}
