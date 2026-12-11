use super::*;
use serde_json::json;

fn ok(op: &str, request: Value) -> Value {
    call(op, &request).expect("a dev knobs op").expect("the op answers")
}

#[test]
fn catalog_lists_every_section_and_the_named_presets() {
    let catalog = ok("devKnobs.catalog", json!({}));
    let sections: Vec<_> =
        catalog["sections"].as_array().unwrap().iter().map(|s| s["id"].as_str().unwrap()).collect();
    assert_eq!(
        sections,
        ["load", "network", "daemon", "render", "logging", "flags", "time", "data"]
    );
    let presets: Vec<_> =
        catalog["presets"].as_array().unwrap().iter().map(|p| p["id"].as_str().unwrap()).collect();
    assert_eq!(presets, ["off", "high-load", "offline", "flaky-network", "slow-daemon"]);
    let cpu = &catalog["sections"][0]["knobs"][0];
    assert_eq!(cpu["key"], json!("load.cpuThreads"));
    assert_eq!(cpu["kind"], json!("int"));
    assert_eq!(cpu["default"], json!(0));
    assert_eq!(cpu["wired"], json!("live"));
}

#[test]
fn an_empty_file_is_the_plain_app() {
    let read = ok("devKnobs.read", json!({"source": ""}));
    assert_eq!(read["active"], json!(false));
    assert_eq!(read["preset"], json!("off"));
    assert_eq!(read["changed"], json!({}));
    assert_eq!(read["values"]["net.offline"], json!(false));
    let plan = ok("devKnobs.plan", json!({"cmux_bin": "/b/cmux", "app_socket": "/s"}));
    assert_eq!(plan["active"], json!(false));
    assert_eq!(plan["processes"], json!([]));
    assert_eq!(plan["disk"], Value::Null);
    assert_eq!(plan["daemon"], json!({"delay_ms": 0, "fail_pct": 0, "stall": false, "log": null}));
}

#[test]
fn a_preset_replaces_every_value_and_off_clears_them() {
    let high = ok("devKnobs.preset", json!({"preset": "high-load"}));
    assert_eq!(high["preset"], json!("high-load"));
    assert_eq!(high["changed"]["load.cpuThreads"], json!(8));
    // From high load to offline: no load is left over.
    let offline = ok("devKnobs.preset", json!({"source": high["text"], "preset": "offline"}));
    assert_eq!(offline["changed"], json!({"net.offline": true, "log.network": "debug"}));
    let off = ok("devKnobs.preset", json!({"source": offline["text"], "preset": "off"}));
    assert_eq!(off["active"], json!(false));
    assert_eq!(ok("devKnobs.read", json!({"source": off["text"]}))["changed"], json!({}));
}

#[test]
fn set_validates_and_a_hand_edit_leaves_the_preset() {
    let high = ok("devKnobs.preset", json!({"preset": "high-load"}));
    let edited =
        ok("devKnobs.set", json!({"source": high["text"], "key": "load.cpuThreads", "value": 12}));
    assert_eq!(edited["changed"]["load.cpuThreads"], json!(12));
    assert_eq!(edited["preset"], Value::Null);
    // Back to the preset's value: it is the preset again.
    let back =
        ok("devKnobs.set", json!({"source": edited["text"], "key": "load.cpuThreads", "value": 8}));
    assert_eq!(back["preset"], json!("high-load"));
    // Null resets one knob.
    let reset = ok(
        "devKnobs.set",
        json!({"source": back["text"], "key": "render.fpsOverlay", "value": null}),
    );
    assert!(reset["changed"].get("render.fpsOverlay").is_none());

    for (key, value) in [
        ("load.cpuThreads", json!(65)),
        ("load.cpuDuty", json!(42)),
        ("load.ramMb", json!(100)),
        ("load.agents", json!("lots")),
        ("net.offline", json!("yes")),
        ("data.profile", json!("Has Spaces")),
        ("flags.overrides", json!({"a": 1})),
        ("no.such", json!(1)),
    ] {
        let err = call("devKnobs.set", &json!({"key": key, "value": value})).unwrap();
        assert!(matches!(err, Err(OpError::Invalid(_))), "{key} = {value} should be refused");
    }
    assert!(matches!(
        call("devKnobs.preset", &json!({"preset": "nope"})).unwrap(),
        Err(OpError::Invalid(_))
    ));
}

#[test]
fn read_drops_bad_values_with_a_problem_each() {
    let source =
        r#"{"version": 1, "values": {"load.cpuThreads": 4, "load.cpuDuty": 999, "bogus": true}}"#;
    let read = ok("devKnobs.read", json!({"source": source}));
    assert_eq!(read["changed"], json!({"load.cpuThreads": 4}));
    let problems: Vec<_> =
        read["problems"].as_array().unwrap().iter().map(|p| p["key"].as_str().unwrap()).collect();
    assert_eq!(problems, ["bogus", "load.cpuDuty"]);
    let garbage = ok("devKnobs.read", json!({"source": "{not json"}));
    assert_eq!(garbage["changed"], json!({}));
    assert_eq!(garbage["problems"].as_array().unwrap().len(), 1);
}

#[test]
fn high_load_plans_a_load_process_and_the_fake_agents() {
    let high = ok("devKnobs.preset", json!({"preset": "high-load"}));
    let plan = ok(
        "devKnobs.plan",
        json!({"source": high["text"], "cmux_bin": "/A/bin/cmux", "app_socket": "/tmp/app.sock"}),
    );
    assert_eq!(plan["active"], json!(true));
    assert_eq!(
        plan["processes"],
        json!([
            {"id": "load", "argv": ["/A/bin/cmux", "dev", "load", "--cpu-threads", "8", "--cpu-duty", "90", "--ram-mb", "4096"]},
            {"id": "agents", "argv": ["/A/bin/cmux", "app", "perf", "sim", "--app-socket", "/tmp/app.sock",
                "--profile", "unreasonable", "--scale", "2", "--seconds", "86400"]},
        ])
    );
    assert_eq!(plan["disk"], json!("slow-fsync 250"));
    assert_eq!(plan["app"]["fps_overlay"], json!(true));
    assert_eq!(plan["app"]["logs"], json!({"render": "debug"}));
    // Without the CLI the processes are off and the plan says why.
    let bare = ok("devKnobs.plan", json!({"source": high["text"]}));
    assert_eq!(bare["processes"], json!([]));
    assert_eq!(bare["notes"].as_array().unwrap().len(), 1);
}

#[test]
fn flaky_network_and_slow_daemon_plan_their_faults() {
    let flaky = ok("devKnobs.preset", json!({"preset": "flaky-network"}));
    let plan = ok("devKnobs.plan", json!({"source": flaky["text"]}));
    assert_eq!(
        plan["network"],
        json!({"offline": false, "latency_ms": 800, "jitter_ms": 400, "loss_pct": 15})
    );
    assert_eq!(
        plan["daemon"],
        json!({"delay_ms": 300, "fail_pct": 10, "stall": false, "log": null})
    );
    let slow = ok("devKnobs.preset", json!({"preset": "slow-daemon"}));
    let plan = ok("devKnobs.plan", json!({"source": slow["text"]}));
    assert_eq!(
        plan["daemon"],
        json!({"delay_ms": 2000, "fail_pct": 25, "stall": false, "log": "debug"})
    );
}

#[test]
fn disk_full_wins_over_slow_disk() {
    let a = ok("devKnobs.set", json!({"key": "disk.writeLatencyMs", "value": 100}));
    let b = ok("devKnobs.set", json!({"source": a["text"], "key": "disk.fail", "value": "enospc"}));
    assert_eq!(ok("devKnobs.plan", json!({"source": b["text"]}))["disk"], json!("enospc"));
}

#[test]
fn a_data_profile_relaunches_under_the_profiles_root() {
    let fresh = ok("devKnobs.fresh_profile", json!({"unix_seconds": 1_765_000_000u64}));
    assert_eq!(fresh["profile"], json!("fresh-1765000000"));
    let set = ok("devKnobs.set", json!({"key": "data.profile", "value": fresh["profile"]}));
    let plan =
        ok("devKnobs.plan", json!({"source": set["text"], "profiles_root": "/S/dev-profiles/"}));
    assert_eq!(
        plan["relaunch"],
        json!({"profile": "fresh-1765000000", "root": "/S/dev-profiles/fresh-1765000000"})
    );
    let plain = ok("devKnobs.plan", json!({}));
    assert_eq!(plain["relaunch"], json!({"profile": "default", "root": null}));
}

#[test]
fn the_file_keeps_only_changed_values() {
    let set = ok("devKnobs.set", json!({"key": "time.offsetMinutes", "value": -120}));
    let text = set["text"].as_str().unwrap();
    let root: Value = serde_json::from_str(text).unwrap();
    assert_eq!(root, json!({"version": 1, "values": {"time.offsetMinutes": -120}}));
    assert!(text.ends_with('\n'));
    // Setting a knob to its default removes it.
    let cleared =
        ok("devKnobs.set", json!({"source": text, "key": "time.offsetMinutes", "value": 0}));
    assert_eq!(cleared["changed"], json!({}));
    assert_eq!(
        ok("devKnobs.plan", json!({"source": set["text"]}))["app"]["clock_offset_s"],
        json!(-7200)
    );
}

#[test]
fn every_preset_is_valid_and_distinct() {
    let presets = crate::dev_knobs::presets();
    for p in &presets {
        let values = Values::from_preset(p);
        assert_eq!(values.preset(), Some(p.id), "{} round-trips", p.id);
        assert_eq!(values.changed().len(), p.values.len(), "{} has no default-valued entry", p.id);
    }
}

#[test]
fn every_knob_default_is_valid() {
    for knob in crate::dev_knobs::KNOBS {
        assert_eq!(knob.validate(&knob.default_value()), Ok(knob.default_value()), "{}", knob.key);
        assert!(
            crate::dev_knobs::SECTIONS.iter().any(|(id, _)| *id == knob.section),
            "{} has a section",
            knob.key
        );
    }
}
