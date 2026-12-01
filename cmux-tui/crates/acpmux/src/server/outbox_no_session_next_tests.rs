use super::*;

/// "No such session" from the target's machine is final; a peer that is down is not.
#[test]
fn a_no_session_answer_is_final_and_an_unreachable_peer_is_not() {
    let e = RpcError::not_found("no session matches \"host/proc-title\"");
    assert_eq!(next(&e), Next::NoSession);
    let flagged =
        RpcError::invalid_params("no session: x").with_data(json!({"reason": "no_session"}));
    assert_eq!(next(&flagged), Next::NoSession);
    let down = RpcError::internal("down").with_data(json!({"reason": "peer_unreachable"}));
    assert_eq!(next(&down), Next::Unsent);
    assert_eq!(next(&RpcError::internal("connection reset")), Next::Retry);
}

/// A session whose folder is gone keeps the delivery: the folder may come back, so it is
/// tried again, and the refusal names the folder.
#[test]
fn a_missing_folder_is_tried_again_and_named() {
    use crate::hub::worktree_care::folder_missing;
    let gone = folder_missing("probe", std::path::Path::new("/tmp/probe-gone"), "is gone");
    assert_eq!(next(&gone), Next::Retry);
    assert!(gone.message.starts_with("session.folder_missing"), "{}", gone.message);
    assert!(gone.message.contains("/tmp/probe-gone"), "{}", gone.message);
}

/// How many attempts one message to a session whose folder stays gone makes in two hours on
/// the outbox's own schedule, with no peer's reconnect ending a wait (`deliver`'s
/// `wake_on_ready`): the schedule, then a doubling tail capped at half an hour.
#[test]
fn a_missing_folder_is_tried_twelve_times_in_two_hours() {
    use crate::hub::worktree_care::folder_missing;
    let d = super::retry_delay_tests::delivery(0, false);
    let refusal = folder_missing("probe", std::path::Path::new("/tmp/x"), "is gone");
    let (mut delays, mut tail, mut now, mut attempts) = (RETRY_DELAYS_SECS.iter(), 0, 0, 0);
    let two_hours = 2 * 60 * 60 * 1000;
    while now <= two_hours && !expired(&d, now) {
        attempts += 1;
        assert_eq!(next(&refusal), Next::Retry);
        let Some(secs) = retry_delay(&mut delays, &mut tail, &d, now) else { break };
        now += retry_sleep(&d, secs, now).as_millis() as u64;
    }
    assert_eq!(attempts, 12);
}

/// An unlinked bridge inbox socket on a live process (`bridge.socket_gone`, `retryable: false`)
/// fails immediately in the outbox instead of retrying for a day.
#[test]
fn a_gone_bridge_socket_is_final() {
    let gone = RpcError::new(-32000, "bridge.socket_gone: inbox socket gone")
        .with_data(json!({"reason": "bridge.socket_gone", "retryable": false}));
    assert_eq!(next(&gone), Next::Fail);
}

/// `_acpmux/send_cancel` cancels one delivery or expires those past a threshold on the local
/// socket only, refusing remote origins.
#[tokio::test]
async fn send_cancel_rpc_expires_local_and_refuses_remote() {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let now = crate::store::now_ms();
    let mut old = super::retry_delay_tests::delivery(now.saturating_sub(3_600_000), false);
    old.id = "old-1".into();
    let mut fresh = super::retry_delay_tests::delivery(now, false);
    fresh.id = "fresh-1".into();
    fresh.request["_meta"]["acpmux"]["promptId"] = json!("p-fresh");
    hub.outbox.add(old).unwrap();
    hub.outbox.add(fresh).unwrap();

    async fn rpc_call(hub: &Arc<Hub>, origin: Origin, params: Value) -> Result<Value, Value> {
        let (input, incoming) = mpsc::channel(8);
        let (output, mut outgoing) = mpsc::channel(64);
        tokio::spawn(serve_connection_with(hub.clone(), incoming, output, origin));
        let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
        for line in [
            Message::request(1, method::INITIALIZE, hello),
            Message::request(2, crate::hub::outbox::fail::MUX_SEND_CANCEL, params),
        ] {
            input.send(line.to_line()).await.unwrap();
        }
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), outgoing.recv())
                .await
                .unwrap()
                .unwrap();
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply.get("id") == Some(&json!(2)) {
                return match reply.get("error") {
                    Some(e) => Err(e.clone()),
                    None => Ok(reply["result"].clone()),
                };
            }
        }
    }

    let refused = rpc_call(&hub, Origin::Peer, json!({"deliveryId": "old-1"})).await.unwrap_err();
    assert_eq!(refused["data"]["reason"], "outbox.local_only", "{refused}");

    let expired = rpc_call(&hub, Origin::Local, json!({"olderThanMs": 1_800_000})).await.unwrap();
    assert_eq!(expired["count"], 1);
    assert_eq!(hub.outbox.get("old-1").unwrap().state, State::Failed);
    assert_eq!(hub.outbox.get("fresh-1").unwrap().state, State::Queued);

    let cancelled =
        rpc_call(&hub, Origin::Local, json!({"deliveryId": "fresh-1", "reason": "manual drop"}))
            .await
            .unwrap();
    assert_eq!(cancelled["cancelled"], true);
    assert_eq!(hub.outbox.get("fresh-1").unwrap().state, State::Failed);
}
