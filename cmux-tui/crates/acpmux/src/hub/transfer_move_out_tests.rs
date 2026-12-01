//! The return move's `moveOut` over the pair's circuit (`hub/transfer_move_out.rs`): a row the
//! holder answers ends the ask, a refusal goes to the hub, and a request sent and never answered
//! is never asked again over the hub.

use super::*;
use crate::config::{Config, StoreMode};
use crate::hub::transfer_pull::{PageSource, TransferDial};
use futures::future::BoxFuture;
use std::sync::Mutex as StdMutex;
use std::time::Duration;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const HOLDER: &str = "holder-daemon";

fn hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", FAKE]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

fn ask_params() -> Value {
    json!({"moveOut": HOLDER, "sessionId": "chat-1", "to": "local"})
}

/// A circuit whose one answer is `answer`, recording what it was asked.
struct Scripted {
    answer: StdMutex<Option<Result<Value, RpcError>>>,
    asked: Arc<StdMutex<Vec<(String, Value)>>>,
}

struct ScriptedPages {
    answer: Option<Result<Value, RpcError>>,
    asked: Arc<StdMutex<Vec<(String, Value)>>>,
}

impl PageSource for ScriptedPages {
    fn call<'a>(
        &'a mut self,
        method: &'a str,
        params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        self.asked.lock().unwrap().push((method.to_owned(), params));
        let answer = self.answer.take().unwrap_or_else(|| Ok(Value::Null));
        Box::pin(async move { answer })
    }
}

impl TransferDial for Scripted {
    fn open<'a>(&'a self, daemon: &'a str) -> BoxFuture<'a, Result<Box<dyn PageSource>, String>> {
        assert_eq!(daemon, HOLDER);
        let answer = self.answer.lock().unwrap().take();
        let asked = self.asked.clone();
        Box::pin(
            async move { Ok(Box::new(ScriptedPages { answer, asked }) as Box<dyn PageSource>) },
        )
    }
}

fn scripted(
    answer: Result<Value, RpcError>,
) -> (Arc<Scripted>, Arc<StdMutex<Vec<(String, Value)>>>) {
    let asked = Arc::new(StdMutex::new(Vec::new()));
    (Arc::new(Scripted { answer: StdMutex::new(Some(answer)), asked: asked.clone() }), asked)
}

/// A dial that never opens: the hub is asked once [`DIAL_WAIT`] passes.
struct Never;

impl TransferDial for Never {
    fn open<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<Box<dyn PageSource>, String>> {
        Box::pin(futures::future::pending())
    }
}

#[tokio::test]
async fn the_holders_row_over_the_circuit_answers_with_no_hub() {
    let hub = hub();
    let row = json!({"key": "chat-1", "host": "here", "moved": true});
    let (dial, asked) = scripted(Ok(row.clone()));
    hub.set_transfer_dial(dial);
    // This hub has no mesh: an ask that reached the hub path would fail `transfer.no_hub`.
    assert_eq!(hub.transfer_hub(&ask_params()).await.unwrap(), row);
    let asked = asked.lock().unwrap();
    assert_eq!(asked.len(), 1);
    assert_eq!(asked[0].0, MOVE_OUT_METHOD);
    assert_eq!(asked[0].1["version"], 1);
    assert_eq!(asked[0].1["sessionId"], "chat-1");
    assert_eq!(asked[0].1["to"], "local");
    assert!(asked[0].1.get("moveOut").is_none(), "the envelope's holder stays here");
}

#[tokio::test]
async fn an_older_holders_refusal_goes_to_the_hub() {
    for refusal in [
        RpcError::method_not_found(MOVE_OUT_METHOD),
        super::super::transfer_pull::pull_error(
            "not_yours",
            "this move does not go to the machine that asks",
        ),
        RpcError::new(-32001, "mesh.control_not_allowed"),
    ] {
        let hub = hub();
        let (dial, asked) = scripted(Err(refusal));
        hub.set_transfer_dial(dial);
        let error = hub.transfer_hub(&ask_params()).await.unwrap_err();
        assert!(error.message.contains("transfer.no_hub"), "went to the hub: {}", error.message);
        assert_eq!(asked.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn a_request_sent_and_not_answered_is_unknown_never_the_hub() {
    for lost in [
        RpcError::new(-32000, "transfer.unreachable: the source's circuit closed"),
        RpcError::new(-32000, "transfer.unreachable: the source did not answer in time"),
        RpcError::new(-32000, "transfer.read: the source answered out of order"),
    ] {
        let hub = hub();
        let (dial, _) = scripted(Err(lost));
        hub.set_transfer_dial(dial);
        let error = hub.transfer_hub(&ask_params()).await.unwrap_err();
        assert!(error.message.starts_with("transfer.unknown"), "{}", error.message);
        assert_eq!(error.data.as_ref().unwrap()["unknown"], true);
    }
}

#[tokio::test(start_paused = true)]
async fn a_circuit_that_does_not_open_in_time_goes_to_the_hub() {
    let asked = ask(&Never, HOLDER, &json!({"version": 1}), Duration::from_secs(60)).await;
    assert!(matches!(asked, Asked::ToHub(ref why) if why.contains("no circuit")), "{asked:?}");
}

#[test]
fn the_grant_is_the_relay_hooks_for_the_persons_own_machines() {
    use crate::mesh_relay_config::MeshControlFrom;
    let entry = |json: Value| -> MeshControlFrom { serde_json::from_value(json).unwrap() };
    let own = "person-1";
    // An entry listing `move` for the person's own machines grants it, as on the relay path.
    assert!(granted_by(&[entry(json!({"sameUser": true, "ops": ["move"]}))], HOLDER, own));
    // Lifecycle ops alone never grant a move (`host join`'s entry), nor does one daemon's entry.
    assert!(!granted_by(&[MeshControlFrom::same_user()], HOLDER, own));
    assert!(!granted_by(&[entry(json!({"sameUser": true}))], HOLDER, own));
    assert!(!granted_by(&[entry(json!({"daemonId": HOLDER, "ops": ["move"]}))], HOLDER, own));
    assert!(!granted_by(&[], HOLDER, own));
}

#[tokio::test]
async fn the_holder_answers_a_chat_it_does_not_hold_with_a_failed_row() {
    let hub = hub();
    let body = json!({"version": 1, "sessionId": "no-such-chat", "to": "local"});
    let row = answer_granted(&hub, "asker-daemon", Some("asker"), body).await.unwrap();
    assert_eq!(row["sessionId"], "no-such-chat", "{row}");
    assert!(row.get("error").is_some(), "{row}");
    // A body of another version is refused before any move.
    let old = json!({"version": 2, "sessionId": "c", "to": "local"});
    assert!(answer_granted(&hub, "asker-daemon", None, old).await.is_err());
}

/// The real circuit: the asker's [`CircuitPages`] against the holder's `serve_pages`. A holder
/// whose relay grants no move refuses `moveOut`, and the asker goes to the hub.
#[cfg(feature = "hub-carrier")]
#[tokio::test]
async fn over_a_real_circuit_an_ungranted_holder_sends_the_ask_to_the_hub() {
    use crate::transfer_service::{CircuitPages, serve_pages};
    struct Duplexed(Arc<Hub>);
    impl TransferDial for Duplexed {
        fn open<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<Box<dyn PageSource>, String>> {
            let (near, far) = tokio::io::duplex(1 << 16);
            let holder = self.0.clone();
            tokio::spawn(async move { serve_pages(&holder, "asker-daemon", far).await });
            Box::pin(async move { Ok(Box::new(CircuitPages::new(near)) as Box<dyn PageSource>) })
        }
    }
    let holder = hub();
    let body = json!({"version": 1, "sessionId": "chat-1", "to": "local"});
    let asked = ask(&Duplexed(holder), HOLDER, &body, Duration::from_secs(10)).await;
    assert!(
        matches!(asked, Asked::ToHub(ref why) if why.contains("mesh.control_not_allowed")),
        "{asked:?}"
    );
}
