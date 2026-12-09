use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use super::*;

/// Each run the driver made: its request and the environment it handed the program.
type Runs = Arc<Mutex<Vec<(Value, Vec<(String, String)>)>>>;

/// A stand-in for the program: keeps slot states the way it reports them.
fn fake(runs: Runs) -> Program {
    let slots: Mutex<BTreeMap<String, &'static str>> = Mutex::default();
    Box::new(move |request: &Value, env: &[(&str, &str)]| {
        runs.lock().unwrap().push((
            request.clone(),
            env.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect(),
        ));
        let mut slots = slots.lock().unwrap();
        let slot = request["slot"].as_str().unwrap_or_default().to_owned();
        let state = |s: &str| Ok(json!({ "state": s }));
        match request["verb"].as_str().unwrap() {
            "create" => state(slots.entry(slot).or_insert("running")),
            "pause" => {
                let to = if request["mode"] == "disk" { "stopped" } else { "paused" };
                let Some(s) = slots.get_mut(&slot) else {
                    return Ok(json!({ "error": "no slot" }));
                };
                if *s != "stopped" {
                    *s = to;
                }
                state(s)
            }
            "resume" => {
                slots.insert(slot, "running");
                state("running")
            }
            "destroy" => {
                slots.remove(&slot);
                Ok(json!({}))
            }
            "list" => Ok(json!({
                "slots": slots
                    .iter()
                    .map(|(n, s)| json!({ "name": n, "state": s }))
                    .chain([json!({ "name": "-not-a-slot", "state": "running" })])
                    .collect::<Vec<_>>(),
            })),
            other => panic!("unexpected verb {other}"),
        }
    })
}

fn driver(runs: &Runs) -> PodsDriver {
    let config = PodsConfig {
        dir: "/srv/pods/".to_owned(),
        init: Some(("acpmux".to_owned(), vec!["daemon".to_owned()])),
        pass_env: vec!["ANTHROPIC_API_KEY".to_owned()],
        binds: vec!["/opt/harness".to_owned()],
        ..PodsConfig::default()
    };
    PodsDriver::with_program(config, fake(runs.clone()))
}

#[test]
fn host_agent_verbs_drive_pods_and_list_reads_them_back() {
    let runs = Runs::default();
    let d = driver(&runs);
    let a = SlotName::parse("lane-a").unwrap();
    let spec = SlotSpec { vcpus: 1, memory_mib: 512, disk_gib: 40, join: None };
    assert_eq!(d.create(&a, &spec).unwrap(), SlotState::Running);
    // Idempotent, as the host agent expects of every verb.
    assert_eq!(d.create(&a, &spec).unwrap(), SlotState::Running);
    assert_eq!(d.pause(&a, PauseMode::Memory).unwrap(), SlotState::Paused);
    assert_eq!(d.resume(&a).unwrap(), SlotState::Running);
    // No RAM image: a disk pause keeps the root and reports Stopped, never Saved.
    assert_eq!(d.pause(&a, PauseMode::Disk).unwrap(), SlotState::Stopped);
    // A name the host agent cannot address is not one of its slots.
    let listed = d.list().unwrap();
    assert_eq!(listed.len(), 1);
    assert_eq!((listed[0].name.as_str(), listed[0].state), ("lane-a", SlotState::Stopped));
    assert_eq!(d.resume(&a).unwrap(), SlotState::Running);
    d.destroy(&a).unwrap();
    d.destroy(&a).unwrap();
    assert!(d.list().unwrap().is_empty());

    let runs = runs.lock().unwrap();
    let create = &runs[0].0;
    assert_eq!(
        create,
        &json!({
            "dir": "/srv/pods",
            "init": { "program": "acpmux", "args": ["daemon"] },
            "passEnv": ["ANTHROPIC_API_KEY"],
            "binds": ["/opt/harness"],
            "verb": "create",
            "slot": "lane-a",
            "vcpus": 1,
            "memoryMib": 512,
            "env": [],
        })
    );
    assert_eq!(runs[2].0["mode"], "memory");
    assert_eq!(runs[4].0["mode"], "disk");
}

#[test]
fn a_program_error_is_the_verbs_error() {
    let runs = Runs::default();
    let d = driver(&runs);
    let err = d.pause(&SlotName::parse("lane-x").unwrap(), PauseMode::Memory).unwrap_err();
    assert_eq!(err.to_string(), "no slot");
}

#[test]
fn without_the_program_a_verb_fails_and_names_it() {
    let d = PodsDriver::with_program(
        PodsConfig { dir: "/srv/pods".to_owned(), ..PodsConfig::default() },
        Box::new(|_, _| run_program_at("/nonexistent/cmux-pool-pod", &json!({}), &[])),
    );
    let err = d.list().unwrap_err();
    assert!(format!("{err:#}").contains("cmux-pool-pod"), "{err:#}");
}

#[test]
fn a_hub_minted_join_token_reaches_the_program_by_name_only() {
    let runs = Runs::default();
    let d = driver(&runs);
    let a = SlotName::parse("lane-j").unwrap();
    let join = crate::hypervisor::ChildJoin::new(
        "https://hub.example",
        zeroize::Zeroizing::new("cmj_child_secret".to_owned()),
    );
    let spec = SlotSpec { join: Some(join), ..SlotSpec::default() };
    assert_eq!(d.create(&a, &spec).unwrap(), SlotState::Running);
    let runs = runs.lock().unwrap();
    assert_eq!(runs.len(), 1);
    let (request, env) = &runs[0];
    assert_eq!(request["env"], json!(["CMUX_JOIN_TOKEN", "CMUX_JOIN_HUB"]));
    assert!(!request.to_string().contains("cmj_child_secret"), "{request}");
    assert_eq!(
        env,
        &vec![
            ("CMUX_JOIN_TOKEN".to_owned(), "cmj_child_secret".to_owned()),
            ("CMUX_JOIN_HUB".to_owned(), "https://hub.example".to_owned()),
        ]
    );
    // The spec's Debug (a log line, a panic) never shows it.
    assert!(!format!("{spec:?}").contains("cmj_child_secret"));
}
