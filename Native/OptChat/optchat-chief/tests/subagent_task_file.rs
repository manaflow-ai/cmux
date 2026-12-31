//! A local subagent's session gets its task as a file (`CMUX_TASK_FILE`), so
//! the tools it runs can place its work by what the task needs before the work
//! starts. 2026-12-14: Chief's subagent a109 got a checkout on a lane host
//! that `wt new` picked, though its task needed a fleet key, working gh and
//! another host's logs, none of which that host reaches; the run was wasted.
//! `wt new` now reads the task (cmux-infra wt_cli.py `task_needs`) and refuses
//! or re-places a host that cannot reach what it names, but only when the
//! session says where its task is.

mod common;

use std::sync::Arc;
use std::time::Duration;

use common::*;
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::Orchestrator;

const PREFIX: &str = "optchat-sub-t4sk";

fn spawner(h: &Harness) -> Arc<Spawner> {
    Arc::new(Spawner::new(
        h.chat.clone(),
        h.agents.clone(),
        SubagentSettings {
            harness: "claude".into(),
            policy: "approve-all".into(),
            model: None,
            effort: None,
            preset: Some(PREFIX.into()),
            cwd: h.dir.path().join("subagent"),
            prefix: PREFIX.into(),
            parent: optchat_chief::brain::PARENT.into(),
            claude_md: None,
        },
        h.tx.clone(),
        Arc::new(|_: &str| {}),
    ))
}

fn spawn(h: &mut Harness, sp: Arc<Spawner>, task: &str) -> String {
    let task = task.to_owned();
    let worker = std::thread::spawn(move || sp.spawn(vec![task], None));
    while !worker.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(input);
        }
    }
    while let Ok(input) = h.rx.recv_timeout(Duration::from_millis(80)) {
        h.brain.step(input);
    }
    worker.join().unwrap().unwrap()
}

#[test]
fn a_local_subagent_session_names_a_file_that_holds_its_task() {
    let mut h = Harness::new(default_script());
    let sp = spawner(&h);
    let task = "Land cmux-infra#8533 pinned: reach cmux16 and read the fleet key home's logs.";
    let started = spawn(&mut h, sp, task);
    assert!(started.contains("Started"), "{started}");
    let spec = h
        .agents
        .inner
        .lock()
        .unwrap()
        .specs
        .iter()
        .rfind(|s| s.name.starts_with(&format!("{PREFIX}-")))
        .cloned()
        .expect("the subagent's session spec");
    let path = spec
        .env
        .get("CMUX_TASK_FILE")
        .unwrap_or_else(|| panic!("no CMUX_TASK_FILE in the session env: {spec:?}"));
    let path = std::path::Path::new(path);
    assert!(path.is_absolute(), "{path:?}");
    assert!(path.as_os_str().len() <= 256, "acpmux takes at most 256 bytes: {path:?}");
    assert!(
        path.starts_with(h.dir.path().join("subagent")),
        "in the host's own subagent folder: {path:?}"
    );
    let body = std::fs::read_to_string(path).expect("the task file");
    assert!(body.contains(task), "{body}");
}
