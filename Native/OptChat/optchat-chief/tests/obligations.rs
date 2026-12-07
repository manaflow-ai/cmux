//! The obligation ledger (brain/obligations.rs): Leo's goal is to replace
//! the catch-all coordinators with Chief, "so every red and every ask gets
//! exactly one owner with a clock". A red with no owner starts exactly one
//! turn; a spawn on a held topic joins its holder; a dead owner's row comes
//! back; the rows outlive a restart.

mod common;

use common::*;
use optchat_chief::brain::Input;
use optchat_chief::brain::obligations::{OVERDUE_TAG, ObligationCall, RETRY, TopicHolder};
use serde_json::json;

const MIN: u64 = 60_000;

fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}

fn call(args: serde_json::Value) -> ObligationCall {
    ObligationCall::parse(&args).unwrap()
}

fn overdue_prompts(h: &Harness) -> Vec<String> {
    h.agents
        .inner
        .lock()
        .unwrap()
        .prompts
        .iter()
        .map(|p| serde_json::to_string(p).unwrap())
        .filter(|p| p.contains(OVERDUE_TAG))
        .collect()
}

/// `tools/now status --breakage --json` with one red the coordinators hold
/// and one a person owns.
fn feed() -> String {
    json!({"reds": [
        {"key": "ci-main", "what": "main CI is red", "owner": "the coordinators (reason: fallback)"},
        {"key": "ios-build", "what": "iOS build fails", "owner": "lawrence"},
    ]})
    .to_string()
}

#[test]
fn an_unowned_red_starts_exactly_one_turn() {
    let mut h = Harness::new(default_script());
    h.connect();
    let t = now();
    let answer = h
        .brain
        .obligation_at(call(json!({"action": "ingest", "command": feed()})), t)
        .unwrap();
    assert_eq!(answer, "ingested 2 reds: 1 added, 0 closed");
    let rows = h.brain.obligations();
    assert_eq!(rows.len(), 1, "only the group-owned red joins: {rows:?}");
    assert_eq!(rows[0].key, "ci-main");
    assert_eq!(rows[0].source, "now-red");

    h.brain.fire_obligations_at(t);
    h.settle_posts();
    let turns = overdue_prompts(&h);
    assert_eq!(turns.len(), 1, "one turn: {turns:?}");
    assert!(turns[0].contains("[overdue] ci-main"), "{}", turns[0]);

    // The turn did not assign it: no second turn until it is due again.
    h.brain.fire_obligations_at(t + MIN);
    h.settle_posts();
    assert_eq!(overdue_prompts(&h).len(), 1, "no turn loop");
    let due = h.brain.obligations()[0].due_ms;
    assert_eq!(due, t + RETRY.as_millis() as u64, "due again in 30 min");
    h.brain.fire_obligations_at(due);
    h.settle_posts();
    assert_eq!(overdue_prompts(&h).len(), 2, "due again after 30 min");

    // The same feed again adds nothing; a green red leaves the ledger.
    let again = h
        .brain
        .obligation_at(call(json!({"action": "ingest", "command": feed()})), t)
        .unwrap();
    assert_eq!(again, "ingested 2 reds: 0 added, 0 closed");
    let green = h
        .brain
        .obligation_at(
            call(json!({"action": "ingest", "command": "{\"reds\": []}"})),
            t,
        )
        .unwrap();
    assert_eq!(green, "ingested 0 reds: 0 added, 1 closed");
    assert!(h.brain.obligations().is_empty());
}

#[test]
fn a_spawn_on_a_held_topic_joins_its_subagent() {
    let mut h = Harness::new(default_script());
    h.connect();
    assert_eq!(
        h.brain.obligation_topic("ci-main", "fix main CI"),
        TopicHolder::Open
    );
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::SpawnRegister {
        tasks: vec!["fix main CI".into()],
        peer: None,
        place: Some("local".into()),
        harness: None,
        machines: Vec::new(),
        taken: Vec::new(),
        topic: Some("ci-main".into()),
        reply,
    });
    let plan = answer
        .recv_timeout(std::time::Duration::from_secs(2))
        .unwrap()
        .unwrap();
    let first = plan.ids[0].clone();
    let row = &h.brain.obligations()[0];
    assert_eq!(row.key, "ci-main");
    assert_eq!(row.owner.as_deref(), Some(first.as_str()));

    // A second spawn on the topic joins it instead of starting another.
    assert_eq!(
        h.brain.obligation_topic("ci-main", "and check the iOS job"),
        TopicHolder::Joined(first)
    );
    assert_eq!(h.brain.obligations().len(), 1);
    // A held row starts no overdue turn.
    h.brain.fire_obligations_at(now());
    h.settle_posts();
    assert!(overdue_prompts(&h).is_empty());
}

#[test]
fn a_dead_owners_row_is_due_again_when_its_lease_ends() {
    let mut h = Harness::new(default_script());
    h.connect();
    let t = now();
    h.brain
        .obligation_at(
            call(json!({"action": "add", "key": "ask-1", "text": "Leo: ship the ledger", "source": "leo-ask"})),
            t,
        )
        .unwrap();
    let claimed = h
        .brain
        .obligation_at(
            call(
                json!({"action": "claim", "key": "ask-1", "owner": "host-b/lane-x", "minutes": 1}),
            ),
            t,
        )
        .unwrap();
    assert!(
        claimed.starts_with("ask-1 is host-b/lane-x's until"),
        "{claimed}"
    );

    // While the lease runs nothing starts.
    h.brain.fire_obligations_at(t + MIN / 2);
    h.settle_posts();
    assert!(overdue_prompts(&h).is_empty());

    // The lane died: its lease ends, the row is re-queued and starts one turn.
    h.brain.fire_obligations_at(t + 2 * MIN);
    h.settle_posts();
    let row = &h.brain.obligations()[0];
    assert_eq!(row.owner, None, "{row:?}");
    assert_eq!(row.tries, 1);
    let turns = overdue_prompts(&h);
    assert_eq!(turns.len(), 1);
    assert!(turns[0].contains("ask-1"), "{}", turns[0]);
}

#[test]
fn a_restart_keeps_the_rows() {
    let mut h = Harness::new(default_script());
    h.connect();
    let t = now();
    h.brain
        .obligation_at(
            call(json!({"action": "add", "key": "slo-1", "text": "feed SLO breached", "source": "feed-slo"})),
            t,
        )
        .unwrap();
    h.brain
        .obligation_at(
            call(json!({"action": "hold", "key": "slo-1", "minutes": 60, "why": "waits for the deploy"})),
            t,
        )
        .unwrap();
    let before = h.brain.obligations().to_vec();

    let dir = std::mem::replace(&mut h.dir, tempfile::tempdir().unwrap());
    let owner = h.owner.clone();
    drop(h);
    let mut h2 = Harness::in_dir(dir, default_script(), owner);
    assert_eq!(h2.brain.obligations(), before.as_slice());
    let list = h2
        .brain
        .obligation_at(call(json!({"action": "list"})), t)
        .unwrap();
    assert!(
        list.starts_with("slo-1 [feed-slo] held until") && list.contains("waits for the deploy"),
        "{list}"
    );
}
