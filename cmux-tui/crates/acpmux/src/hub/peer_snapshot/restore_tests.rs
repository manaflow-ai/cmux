//! The restore gate (`restore.rs` `Gate`): a peer's link whose copies are being given back holds
//! only the prompts of the sessions those copies are of.

use super::*;

const PEER: &str = "far";
const LINK: Link = (1, 1);
/// The chat a copy goes back to (its restore runs for minutes: the machine refuses it while a
/// turn runs there).
const RESTORING: &str = "01a27839-0ee4-76f5-b040-fccd6bd0a654";
/// Another chat of the same peer, with nothing to give back.
const OTHER: &str = "01a27958-5a81-760b-8c5a-699f1833527f";

fn set(sessions: &[&str]) -> HashSet<String> {
    sessions.iter().map(|s| (*s).to_owned()).collect()
}

fn is_held(r: &Result<Option<Link>, RpcError>) -> bool {
    r.as_ref().is_err_and(|e| {
        e.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str)
            == Some("restore_pending")
    })
}

/// The stuck queue: before, a link's decision was made only once every restore on it ended, so
/// a prompt to any chat of the peer waited [`GATE_WITHIN`] and failed `restore_pending` on every
/// retry while one chat's restore went on. A prompt to a chat with nothing to give back goes at
/// once now; one to the chat being restored waits for its own restore only.
#[tokio::test(start_paused = true)]
async fn a_restore_of_one_chat_never_holds_a_prompt_to_another() {
    let gate = Gate::default();
    let link = || Some(LINK);
    // The copies are read: one is ahead, and its restore is under way.
    let pending = set(&[RESTORING]);
    gate.decide(PEER, Decision { link: LINK, held: Some(HashSet::new()), pending });

    let start = tokio::time::Instant::now();
    let other = gate.wait_on(PEER, OTHER, link).await;
    assert_eq!(other.ok(), Some(Some(LINK)), "another chat's prompt goes");
    assert_eq!(tokio::time::Instant::now(), start, "at once, not after the gate's wait");

    // The restoring chat's prompt waits for its restore, and goes once it is taken back whole.
    let waiting = gate.wait_on(PEER, RESTORING, link);
    tokio::pin!(waiting);
    let early = tokio::time::timeout(Duration::from_secs(5), waiting.as_mut()).await;
    assert!(early.is_err(), "it waits for its own restore");
    let done = Decision { link: LINK, held: Some(HashSet::new()), pending: HashSet::new() };
    gate.decide(PEER, done);
    assert_eq!(waiting.await.ok(), Some(Some(LINK)), "it goes once its copy is back");
}

/// A restore that does not finish within [`GATE_WITHIN`] fails its own chat's prompt visibly,
/// and only its own; one that is not taken back holds that chat alone.
#[tokio::test(start_paused = true)]
async fn a_slow_or_failed_restore_holds_its_own_chat_only() {
    let gate = Gate::default();
    let link = || Some(LINK);
    let pending = set(&[RESTORING]);
    gate.decide(PEER, Decision { link: LINK, held: Some(HashSet::new()), pending });
    let start = tokio::time::Instant::now();
    assert!(is_held(&gate.wait_on(PEER, RESTORING, link).await));
    assert!(tokio::time::Instant::now() >= start + GATE_WITHIN, "after the gate's wait");

    let held = Decision { link: LINK, held: Some(set(&[RESTORING])), pending: HashSet::new() };
    gate.decide(PEER, held);
    assert!(is_held(&gate.wait_on(PEER, RESTORING, link).await));
    assert_eq!(gate.wait_on(PEER, OTHER, link).await.ok(), Some(Some(LINK)));
}

/// A link with no decision yet (its copies not read) holds every chat, at most [`GATE_WITHIN`]:
/// a prompt the fresh machine ran first could take the seqs a restore needs. A read that never
/// answers holds every chat (None) until a later read does, on the same link.
#[tokio::test(start_paused = true)]
async fn an_unread_link_holds_every_chat_until_a_read_answers() {
    let gate = Gate::default();
    let link = || Some(LINK);
    assert!(is_held(&gate.wait_on(PEER, OTHER, link).await), "no decision: held");

    gate.decide(PEER, Decision { link: LINK, held: None, pending: HashSet::new() });
    assert!(is_held(&gate.wait_on(PEER, OTHER, link).await), "unread: held");

    // A later read on the same link answers: nothing ahead.
    gate.decide(PEER, Decision { link: LINK, held: Some(HashSet::new()), pending: HashSet::new() });
    assert_eq!(gate.wait_on(PEER, OTHER, link).await.ok(), Some(Some(LINK)));

    // A link that is down waits for nothing: refused as unreachable, as before.
    assert_eq!(gate.wait_on(PEER, OTHER, || None).await.ok(), Some(None));
}
