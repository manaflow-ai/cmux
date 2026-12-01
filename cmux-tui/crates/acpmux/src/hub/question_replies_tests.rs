//! A reply that goes back belongs to the turn that answered the question (review B2 of #39055):
//! a question whose turn never started (a Stop kept it from the agent) gets no reply, and the
//! next turn's reply never goes to its asker.

use super::*;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

/// A hub on the stand-in agent, with sessions `alpha` (the asker) and `beta` (asked).
async fn two_chats() -> (Arc<Hub>, Arc<Session>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let argv = ["/usr/bin/env", "FAKE_RESET_CANCEL_ON_PROMPT=1", "python3", fake];
    let cfg = json!({"harnesses": {"fake": {"argv": argv}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let chat = async |name: &str| {
        let mut req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
        req.name = Some(name.to_owned());
        hub.new_session(req).await.unwrap()
    };
    let (alpha, beta) = (chat("w5s-asker").await, chat("w5s-answers").await);
    (hub, alpha, beta)
}

/// `asker`'s `--no-wait --class question` to `to`, as the daemon binds it to the asker's proven
/// session (`server/requests.rs`): a `session_message` with `fromSessionId`.
fn asks(asker: &Session, to: &Session) -> PromptOptions {
    let provenance =
        crate::prompt_provenance::session_message(&asker.id, &asker.meta().name, &to.id);
    let bound = crate::prompt_provenance::BoundSender::of_session(&asker.id, &asker.meta());
    PromptOptions {
        provenance: Some(crate::prompt_provenance::stamp_sender(provenance, Some(&bound))),
        class: Some(crate::prompt_class::PromptClass::Question),
        ..PromptOptions::default()
    }
}

fn text(t: &str) -> Vec<Value> {
    vec![json!({"type": "text", "text": t})]
}

/// Whether any record of session `id` holds `needle`.
fn holds(hub: &Hub, id: &str, needle: &str) -> bool {
    let records = hub.events(id, 0, 100_000).unwrap();
    records.iter().any(|r| r.msg.to_string().contains(needle))
}

/// Waits until `session` runs no turn and queues nothing: every report it was sent is in.
async fn settled(session: &Session) {
    let idle = async {
        loop {
            let queued = !session.queue.lock().unwrap_or_else(|e| e.into_inner()).is_empty();
            if session.turn().is_none() && !queued {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    };
    tokio::time::timeout(WAIT, idle).await.expect("the chat settles");
}

/// Runs the person's prompt `t` in `session` to its end.
async fn persons_turn(hub: &Arc<Hub>, session: &Arc<Session>, t: &str) {
    let answer = tokio::time::timeout(WAIT, hub.prompt(session, text(t), "test", false));
    let answer = answer.await.unwrap().unwrap();
    assert_eq!(answer["stopReason"], "end_turn", "{answer}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn w5s_a_question_a_stop_kept_from_its_turn_never_gets_the_next_turns_reply() {
    let (hub, alpha, beta) = two_chats().await;
    // Both agents run already, so a report is in alpha's records as soon as it is sent; beta has
    // a turn of its own before the question (an unstarted turn's capture read that one).
    persons_turn(&hub, &alpha, "ALPHA-WARM").await;
    persons_turn(&hub, &beta, "PERSONS-EARLIER-TURN").await;

    // alpha's question to beta takes beta's turn; a Stop comes before the turn starts.
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.prompt_start_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let asked = {
        let (hub, alpha, beta) = (hub.clone(), alpha.clone(), beta.clone());
        tokio::spawn(async move {
            let q = text("QUESTION-STOPPED What is 8*8?");
            hub.prompt_with(&beta, q, "test", false, asks(&alpha, &beta)).await
        })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    hub.cancel(&beta, crate::hub::stop_origin::StopOrigin::Person).await.unwrap();
    release.send(()).unwrap();
    let stopped = tokio::time::timeout(WAIT, asked).await.unwrap().unwrap();
    assert!(stopped.is_err(), "the Stop kept the question from beta's agent: {stopped:?}");

    // The person's next prompt to beta runs a turn of its own.
    persons_turn(&hub, &beta, "PERSONS-OWN-TURN").await;

    // Then alpha asks again, and that reply does reach alpha: any report sent before it is in
    // alpha's records by then.
    let again =
        hub.prompt_with(&beta, text("QUESTION-ANSWERED"), "test", false, asks(&alpha, &beta));
    tokio::time::timeout(WAIT, again).await.unwrap().unwrap();
    let reached = async {
        while !holds(&hub, &alpha.id, "QUESTION-ANSWERED") {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    };
    tokio::time::timeout(WAIT, reached).await.expect("alpha got beta's reply to its question");
    settled(&alpha).await;
    for other in ["PERSONS-OWN-TURN", "PERSONS-EARLIER-TURN"] {
        assert!(
            !holds(&hub, &alpha.id, other),
            "{other}: a turn that did not answer alpha's question reported to alpha"
        );
    }
}

/// A question steered into a turn its agent ended before reading it is answered in the turn
/// Claude Code carries it into (`carried_turn.rs`): that turn's end sends the reply, not the
/// end of the turn it was steered into, whose words (often none: "(no reply)") answer nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_question_its_agent_reads_in_the_carried_turn_is_answered_by_that_turn() {
    let (hub, alpha, beta) = two_chats().await;
    let due = |prompt: &str| {
        let mut d = ReplyDue::pending(prompt, alpha.id.clone(), None);
        d.turn = Some("turn-a".into());
        d
    };
    {
        let mut inbox = beta.inbox();
        keep_due(&mut inbox, due("steer-read-in-a"));
        keep_due(&mut inbox, due("steer-carried"));
    }
    // Turn A ends carrying the steer it never read into turn B.
    hub.question_replies_carried(&beta, "turn-a", &["steer-carried".to_owned()], "turn-b");
    hub.question_replies_turn_ended(&beta, "turn-a", 1, true);
    let left: Vec<(String, Option<String>)> =
        beta.inbox().replies_due.iter().map(|d| (d.prompt_id.clone(), d.turn.clone())).collect();
    assert_eq!(left, vec![("steer-carried".to_owned(), Some("turn-b".to_owned()))]);
    // Turn B's end sends it.
    hub.question_replies_turn_ended(&beta, "turn-b", 2, true);
    assert!(beta.inbox().replies_due.is_empty());
    for s in [alpha, beta] {
        hub.kill(&s, true).await.unwrap();
    }
}

/// The chain one chat ran on 2026-11-29: a compact-only turn ends carrying asker one's notice
/// into the next turn, which reads it while asker two's notice is steered in, and ends carrying
/// that one on. Each reply goes at the end of the turn that reads its question: asker one's at
/// the second turn's end (not "(no reply)" at the compact's), asker two's at the third's (not
/// the second turn's answer to asker one).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn replies_carried_across_a_compact_turn_and_a_steered_notice_go_to_their_own_turns() {
    let (hub, alpha, beta) = two_chats().await;
    let due_of = |prompt: &str| -> Vec<(String, Option<String>)> {
        let inbox = beta.inbox();
        let due = inbox.replies_due.iter().filter(|d| d.prompt_id == prompt);
        due.map(|d| (d.asker.clone(), d.turn.clone())).collect()
    };
    let one = alpha.id.clone();
    let two = "asker-two-session".to_owned();
    // Asker one's notice is steered into the compact turn.
    {
        let mut inbox = beta.inbox();
        let mut d = ReplyDue::pending("notice-one", one.clone(), None);
        d.turn = Some("turn-compact".into());
        keep_due(&mut inbox, d);
    }
    // The compact turn ends without reading it: it is carried into turn-reads-one.
    hub.question_replies_carried(
        &beta,
        "turn-compact",
        &["notice-one".to_owned()],
        "turn-reads-one",
    );
    hub.question_replies_turn_ended(&beta, "turn-compact", 1, true);
    assert_eq!(due_of("notice-one"), vec![(one.clone(), Some("turn-reads-one".to_owned()))]);
    // Asker two's notice is steered into turn-reads-one, which ends before reading it.
    keep_due(&mut beta.inbox(), ReplyDue::pending("notice-two", two.clone(), None));
    hub.question_reply_in_turn(&beta, "notice-two", "turn-reads-one");
    hub.question_replies_carried(
        &beta,
        "turn-reads-one",
        &["notice-two".to_owned()],
        "turn-reads-two",
    );
    hub.question_replies_turn_ended(&beta, "turn-reads-one", 2, true);
    assert!(
        due_of("notice-one").is_empty(),
        "asker one's reply went at the end of the turn that read it"
    );
    assert_eq!(due_of("notice-two"), vec![(two, Some("turn-reads-two".to_owned()))]);
    hub.question_replies_turn_ended(&beta, "turn-reads-two", 3, true);
    assert!(beta.inbox().replies_due.is_empty());
    for s in [alpha, beta] {
        hub.kill(&s, true).await.unwrap();
    }
}
