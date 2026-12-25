//! One Chief home, two acpmux daemons (Lawrence's laptop, 2026-12-01 18:30-18:58 PT). The app's
//! host ran the Chief's subagents on the app's `~/.acpmux`; while the app updated, `cmux chief`
//! started a host on the home's own `acpmux/` (cmux-tui `cli/chief/launch.rs`), which listed none
//! of the six busy subagents (a1362, a1378, a1379, a1381-a1383) and called each "gone: its session
//! no longer exists"; `zoom` said "no session matches". The Chief started seven replacements
//! (a1384-a1390) on that daemon; the app's next host, back on `~/.acpmux`, called those gone too.
//! All thirteen ran on the whole time. A host keeps every subagent it did not see end, reads each
//! chat on the daemon it was made on, and never tells the Chief one is gone because another
//! daemon of the home holds it.

use crate::common;

use std::sync::Arc;
use std::time::Duration;

use common::*;
use optchat_chief::acpmux::AgentEvent;
use optchat_chief::brain::Input;
use optchat_chief::state::SubStatus;
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::Orchestrator;
use serde_json::json;

/// The app's daemon (`~/.acpmux`) and the Chief home's own.
const APP: &str = "/Users/p/.acpmux/acpmux.sock";
const OWN: &str = "/Users/p/.cmux/chief/default/acpmux/acpmux.sock";

fn spawner(h: &Harness) -> Arc<Spawner> {
    Arc::new(Spawner::new(
        h.chat.clone(),
        h.agents.clone(),
        SubagentSettings {
            harness: "claude".into(),
            policy: "approve-all".into(),
            model: None,
            effort: None,
            preset: Some("optchat-sub-h0me".into()),
            cwd: h.dir.path().join("subagent"),
            prefix: "optchat-sub-h0me".into(),
            parent: optchat_chief::brain::PARENT.into(),
            claude_md: None,
        },
        h.tx.clone(),
        Arc::new(|_: &str| {}),
    ))
}

fn drain(h: &mut Harness) {
    while let Ok(input) = h.rx.recv_timeout(Duration::from_millis(150)) {
        h.brain.step(input);
    }
}

/// Runs `work` on its own thread while the brain answers what it asks.
fn with_brain<T: Send + 'static>(h: &mut Harness, work: impl FnOnce() -> T + Send + 'static) -> T {
    let worker = std::thread::spawn(work);
    while !worker.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(input);
        }
    }
    drain(h);
    worker.join().unwrap()
}

/// Spawns one subagent on the daemon the port talks to now; its session id.
fn spawn(h: &mut Harness, task: &str) -> String {
    let sp = spawner(h);
    let task = task.to_owned();
    with_brain(h, move || sp.spawn(vec![task], None)).unwrap();
    format!("s{}", h.agents.inner.lock().unwrap().specs.len())
}

fn busy(id: &str, name: &str) -> cmux_chief::acp::SessionSummary {
    serde_json::from_value(json!({
        "sessionId": id, "name": name, "status": "running", "harness": "claude",
    }))
    .unwrap()
}

/// The link drops and comes back on `daemon`, which lists `sessions`.
fn relink(h: &mut Harness, daemon: &str, sessions: Vec<cmux_chief::acp::SessionSummary>) {
    h.brain.step(Input::from(AgentEvent::Down));
    h.agents.inner.lock().unwrap().daemon = Some(daemon.to_owned());
    h.brain.step(Input::from(AgentEvent::Up(sessions)));
    drain(h);
}

fn status(h: &Harness, id: &str) -> Option<SubStatus> {
    h.brain.state().sub(id).map(|(_, s)| s.status)
}

fn gone_notices(h: &Harness) -> Vec<String> {
    h.log()
        .into_iter()
        .map(|(_, t)| t)
        .chain(
            h.brain
                .state()
                .spawns
                .values()
                .flat_map(|r| r.subs.iter())
                .filter_map(|s| s.report.clone()),
        )
        .filter(|t| t.contains("gone: its session no longer exists"))
        .collect()
}

/// Three busy subagents on the app's daemon, a host on the home's own daemon that lists none of
/// them, one subagent started there meanwhile, then a host back on the app's daemon: all four
/// stay at work, no "gone" notice is ever made, and each one's chat reads (zoom) from the daemon
/// it runs on.
#[test]
fn subagents_on_another_daemon_of_the_home_stay_tracked_and_readable() {
    let mut h = Harness::new(default_script());
    h.agents.inner.lock().unwrap().daemon = Some(APP.to_owned());
    h.connect();
    // Their turns run on: no answer comes while the daemons change.
    h.agents.hold(true);
    let first: Vec<String> = [
        "Fix the tab bar.",
        "Fix the pin animation.",
        "Fix the crash.",
    ]
    .iter()
    .map(|task| spawn(&mut h, task))
    .collect();
    for id in ["a1", "a2", "a3"] {
        assert_eq!(status(&h, id), Some(SubStatus::Running), "{id} runs");
    }

    // A host on the home's own daemon: it lists none of them.
    relink(&mut h, OWN, Vec::new());
    for id in ["a1", "a2", "a3"] {
        assert_eq!(
            status(&h, id),
            Some(SubStatus::Running),
            "{id} runs on the app's daemon: absent from this one is not gone"
        );
    }
    // The Chief starts one more there, while the others run on the app's.
    let fourth = spawn(&mut h, "Find why the sessions were lost.");
    assert_eq!(status(&h, "a4"), Some(SubStatus::Running));

    // Back on the app's daemon: the first three are listed again, the fourth is not.
    let listed = first
        .iter()
        .zip(["a1", "a2", "a3"])
        .map(|(sid, id)| busy(sid, id))
        .collect();
    relink(&mut h, APP, listed);
    for id in ["a1", "a2", "a3", "a4"] {
        assert_eq!(
            status(&h, id),
            Some(SubStatus::Running),
            "{id} stays at work"
        );
    }
    assert_eq!(
        gone_notices(&h),
        Vec::<String>::new(),
        "no subagent was ever called gone"
    );

    // zoom reads each chat where it runs: a1 here, a4 on the home's own daemon.
    let sp = spawner(&h);
    let a1 = with_brain(&mut h, move || sp.agent_chat_page("a1", 0, 100_000));
    assert!(a1.is_ok(), "zoom a1 on this daemon: {a1:?}");
    let sp = spawner(&h);
    let a4 = with_brain(&mut h, move || sp.agent_chat_page("a4", 0, 100_000));
    assert!(a4.is_ok(), "zoom a4 on the daemon it was made on: {a4:?}");
    assert_eq!(
        h.agents
            .inner
            .lock()
            .unwrap()
            .session_daemons
            .get(&fourth)
            .map(String::as_str),
        Some(OWN)
    );
    h.agents.hold(false);
}

/// A subagent that finished on another daemon while this host was away reports what it said
/// there, read from that daemon: never "gone", never left at work.
#[test]
fn a_subagent_that_finished_on_another_daemon_reports_from_there() {
    let mut h = Harness::new(default_script());
    h.agents.inner.lock().unwrap().daemon = Some(OWN.to_owned());
    h.connect();
    h.agents.hold(true);
    let sid = spawn(&mut h, "Fix the tab bar.");
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(sid.clone(), "idle".into());
    relink(&mut h, APP, Vec::new());
    let sub = h.brain.state().sub("a1").map(|(_, s)| s.clone()).unwrap();
    assert!(
        matches!(sub.status, SubStatus::Done | SubStatus::Reported),
        "{:?}",
        sub.status
    );
    assert_eq!(gone_notices(&h), Vec::<String>::new());
    let report = sub.report.clone().unwrap_or_default();
    let said: Vec<String> = h.log().into_iter().map(|(_, t)| t).collect();
    assert!(
        report.contains("answer")
            || said
                .iter()
                .any(|t| t.starts_with("[a1]") && t.contains("answer")),
        "its report came from the daemon it ran on: {report:?} {said:?}"
    );
    h.agents.hold(false);
}

/// A subagent made on another daemon that no longer answers is gone with that daemon.
#[test]
fn a_subagent_of_a_daemon_that_is_gone_is_gone() {
    let mut h = Harness::new(default_script());
    h.agents.inner.lock().unwrap().daemon = Some(OWN.to_owned());
    h.connect();
    h.agents.hold(true);
    spawn(&mut h, "Fix the tab bar.");
    h.agents
        .inner
        .lock()
        .unwrap()
        .daemons_down
        .insert(OWN.to_owned());
    relink(&mut h, APP, Vec::new());
    assert!(
        matches!(
            status(&h, "a1"),
            Some(SubStatus::Done | SubStatus::Reported)
        ),
        "{:?}",
        status(&h, "a1")
    );
    assert_eq!(gone_notices(&h).len(), 1, "{:?}", gone_notices(&h));
    h.agents.hold(false);
}

/// A subagent whose daemon is this host's own and that this daemon no longer holds is still
/// gone, as before: only another daemon of the home keeps one at work.
#[test]
fn a_subagent_missing_from_its_own_daemon_is_still_gone() {
    let mut h = Harness::new(default_script());
    h.agents.inner.lock().unwrap().daemon = Some(APP.to_owned());
    h.connect();
    h.agents.hold(true);
    spawn(&mut h, "Fix the tab bar.");
    relink(&mut h, APP, Vec::new());
    assert!(
        matches!(
            status(&h, "a1"),
            Some(SubStatus::Done | SubStatus::Reported)
        ),
        "{:?}",
        status(&h, "a1")
    );
    assert_eq!(gone_notices(&h).len(), 1, "{:?}", gone_notices(&h));
    h.agents.hold(false);
}
