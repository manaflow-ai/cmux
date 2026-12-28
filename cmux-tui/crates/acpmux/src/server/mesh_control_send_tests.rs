use super::*;

#[test]
fn mesh_inference_starts_require_v2_for_both_direct_and_placed_requests() {
    let wire = |params: Value| {
        let params = start_params(&params, "off").unwrap();
        let request = ControlRequest::new(
            Recipient::Host { host: "worker".into() },
            Command::Start { params },
            "start-key".into(),
        )?;
        let envelope = serde_json::to_value(request).unwrap();
        Ok::<Value, crate::mesh_control::InvalidControl>(
            serde_json::from_str(envelope["body"].as_str().unwrap()).unwrap(),
        )
    };
    let plain = wire(json!({"_meta": {"acpmux": {"harness": "claude"}}})).unwrap();
    assert_eq!(plain["version"], 1);
    assert!(crate::mesh_control::supports_version("start", &plain));
    for mode in ["free", "free_zdr", "zdr"] {
        let direct = json!({"_meta": {"acpmux": {"harness": "cmux", "inferenceMode": mode}}});
        let mut placed = direct.clone();
        placed["_meta"]["acpmux"]["peer"] = json!("worker");
        placed["_meta"]["acpmux"]["autoPlace"] = json!(true);
        crate::server::peer_forward::strip_new_meta(&mut placed);
        for params in [direct, placed] {
            let body = wire(params).unwrap();
            assert_eq!(body["version"], 2);
            assert_eq!(body["params"]["_meta"]["acpmux"]["inferenceMode"], mode);
            assert!(body.pointer("/params/_meta/acpmux/peer").is_none());
            assert!(crate::mesh_control::supports_version("start", &body));
        }
    }
    for mode in [Value::Null, json!(false), json!("automatic")] {
        assert!(wire(json!({"_meta": {"acpmux": {"inferenceMode": mode}}})).is_err());
    }
}

#[test]
fn mesh_inference_version_refusal_never_retries_or_marks_the_machine_down() {
    let old = receipt("refused", Some("unsupported control body version"));
    assert!(check_inference_support(&old, "lane-17", None).is_ok());
    let meta = json!({"inferenceMode": "free_zdr"});
    let error = check_inference_support(&old, "lane-17", Some(&meta)).unwrap_err();
    assert_eq!(error.data.as_ref().unwrap()["reason"], "peerFeature.unsupported");
    assert_eq!(crate::placement::reach::refused_start(&error), None);
    let as_cli = anyhow::Error::from(crate::client::DaemonError(error));
    assert!(!crate::place::try_next(true, Some("lane-17"), 1, &as_cli));
}

/// A start carries this Mac's answer over whatever its caller put there; its other fields stay.
#[test]
fn a_start_carries_this_macs_answer_not_the_callers() {
    let caller = json!({"cwd": "/w", "_meta": {"acpmux": {"cmuxTools": "on", "harness": "codex"}}});
    let params = start_params(&caller, "off").unwrap();
    assert_eq!(params["_meta"]["acpmux"]["cmuxTools"], "off");
    assert_eq!(params["_meta"]["acpmux"]["harness"], "codex");
    assert_eq!(params["cwd"], "/w");
    assert_eq!(
        start_params(&json!({"cwd": "/w"}), "on").unwrap()["_meta"]["acpmux"]["cmuxTools"],
        "on"
    );
    assert!(start_params(&json!("x"), "on").is_err());
}

fn receipt(state: &str, detail: Option<&str>) -> crate::mesh::Receipt {
    serde_json::from_value(json!({"messageId": "msg_1", "state": state, "detail": detail})).unwrap()
}

/// A start through the hub answers as a peer's start does once the machine there started it,
/// and says why it did not otherwise.
#[test]
fn a_start_through_the_hub_answers_as_a_peers_start() {
    let v = started(receipt("delivered", Some("s-1")), "lane-17", Some("w"), "k").unwrap();
    assert_eq!(v["sessionId"], "s-1");
    assert_eq!(v["peer"], "lane-17");
    assert_eq!(v["via"], "hub");
    assert_eq!(v["_meta"]["acpmux"]["name"], "w");
    assert_eq!(crate::session_identity::routed_id(&v).unwrap(), "lane-17/s-1");
    let refused = started(receipt("refused", Some("no")), "lane-17", None, "k").unwrap_err();
    assert!(refused.message.contains("no"), "{}", refused.message);
    let pending = started(receipt("leased", None), "lane-17", None, "key-1").unwrap_err();
    assert!(pending.message.contains("msg_1"), "{}", pending.message);
}

/// A hub that fails `fails` reads with a 503 `mesh.unavailable`, then answers `then`.
struct Flaky {
    fails: std::sync::atomic::AtomicUsize,
    then: crate::mesh::Receipt,
}

impl crate::mesh::MeshHub for Flaky {
    fn inbox(
        &self,
        _: Duration,
        _: usize,
    ) -> futures::future::BoxFuture<'_, Result<Vec<crate::mesh::InMessage>, HubError>> {
        unreachable!()
    }
    fn ack<'a>(
        &'a self,
        _: &'a str,
        _: &'a crate::mesh::Ack,
    ) -> futures::future::BoxFuture<'a, Result<(), HubError>> {
        unreachable!()
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a crate::mesh::Heartbeat,
    ) -> futures::future::BoxFuture<'a, Result<crate::mesh::HeartbeatReply, HubError>> {
        unreachable!()
    }
    fn send<'a>(
        &'a self,
        _: &'a crate::mesh::OutMessage,
    ) -> futures::future::BoxFuture<'a, Result<crate::mesh::Receipt, HubError>> {
        unreachable!()
    }
    fn receipt<'a>(
        &'a self,
        _: &'a str,
    ) -> futures::future::BoxFuture<'a, Result<crate::mesh::Receipt, HubError>> {
        let left = self.fails.load(std::sync::atomic::Ordering::SeqCst);
        let then = self.then.clone();
        Box::pin(async move {
            if left > 0 {
                self.fails.store(left - 1, std::sync::atomic::Ordering::SeqCst);
                let mut e = HubError::unavailable("mesh hub answered 503");
                e.refused = true;
                e.status = Some(503);
                e.code = Some("mesh.unavailable".into());
                return Err(e);
            }
            Ok(then)
        })
    }
}

/// A start the machine there started reads as started although the hub failed reads first.
/// Before, the first 503 failed the `new` and a caller's retries started duplicates.
#[tokio::test(start_paused = true)]
async fn a_start_rides_out_a_hub_that_fails_to_answer() {
    let hub = Flaky {
        fails: std::sync::atomic::AtomicUsize::new(3),
        then: receipt("delivered", Some("s-1")),
    };
    let until = tokio::time::Instant::now() + START_WAIT;
    let answer = settled(&hub, receipt("leased", None), until, &named()).await.unwrap();
    assert_eq!(answer.state, "delivered");
    assert_eq!(answer.detail.as_deref(), Some("s-1"));
    // Out of time, it says the start is pending (with its message id), not unavailable.
    let hub = Flaky {
        fails: std::sync::atomic::AtomicUsize::new(usize::MAX),
        then: receipt("delivered", Some("s-1")),
    };
    let until = tokio::time::Instant::now() + Duration::from_secs(10);
    let answer = settled(&hub, receipt("leased", None), until, &named()).await.unwrap();
    let pending = started(answer, "host-a", Some("w"), "k").unwrap_err();
    assert_eq!(pending.data.unwrap()["reason"], "mesh.start_pending");
}

/// A 503 from the hub is retryable, as `mesh_retry::transient` treats it.
#[test]
fn a_hub_503_is_retryable() {
    let mut e = HubError::unavailable("503");
    e.refused = true;
    e.status = Some(503);
    assert_eq!(error(e).data.unwrap()["retryable"], true);
    assert_eq!(error(HubError::refused("no")).data.unwrap()["retryable"], false);
}

/// A named `new` sent again after its start did not settle resends that start's key, so the
/// hub answers with its session; once it settled, the next `new` is a new start.
#[test]
fn a_new_sent_again_resends_its_unsettled_start() {
    let slot = unsettled::Slot::new(Some("caller-a"), "host-a", "worker-unsettled");
    assert_eq!(slot.key(), None);
    let pending = started(receipt("leased", None), "host-a", None, "k").map(|_| json!({}));
    slot.note("new:key-1", &pending);
    assert_eq!(slot.key().as_deref(), Some("new:key-1"));
    let other = unsettled::Slot::new(Some("caller-b"), "host-a", "worker-unsettled");
    assert_eq!(other.key(), None);
    let refused = started(receipt("refused", Some("no")), "host-a", None, "k").map(|_| json!({}));
    slot.note("new:key-1", &refused);
    assert_eq!(slot.key(), None);
    slot.note("new:key-2", &pending);
    slot.note("new:key-2", &Ok(json!({"sessionId": "s-1"})));
    assert_eq!(slot.key(), None);
}

/// cmux#57593: the app's "New Agent Chat on" a machine only the hub reaches starts there through
/// the hub, held to the folder-trust gate there, instead of being refused as no peer. A Web
/// client, a peer's forward and the phone's gated start on the local socket still are refused.
#[test]
fn the_apps_new_chat_on_a_hub_only_machine_starts_through_the_hub() {
    let plain = json!({"cwd": "/tmp"});
    let app = json!({"cwd": "/tmp", "_meta": {"acpmux": {"via": "app"}}});
    let phone = json!({"cwd": "/tmp", "_meta": {"acpmux": {"via": "cloud-mobile"}}});
    assert!(hub_start_admits(Origin::Local, ConnAuth::LocalSocket, &plain));
    assert!(hub_start_admits(Origin::LocalApp, ConnAuth::LocalApp, &plain));
    assert!(hub_start_admits(Origin::LocalApp, ConnAuth::LocalApp, &app));
    assert!(!hub_start_admits(Origin::Local, ConnAuth::LocalSocket, &phone));
    assert!(!hub_start_admits(Origin::Local, ConnAuth::LocalSocket, &app));
    assert!(!hub_start_admits(Origin::Web, ConnAuth::ListenerToken, &plain));
    assert!(!hub_start_admits(Origin::Peer, ConnAuth::PeerToken, &plain));
    // The app's origin without the app's proof is not the app.
    assert!(!hub_start_admits(Origin::LocalApp, ConnAuth::ListenerToken, &plain));
    // What goes to the hub for the app is marked as the app's, so the daemon there gates it.
    let mut forwarded = plain.clone();
    crate::server::remote_guard::mark_forwarded(
        Origin::LocalApp,
        ConnAuth::LocalApp,
        &plain,
        &mut forwarded,
    );
    assert_eq!(forwarded.pointer("/_meta/acpmux/via"), Some(&json!("app")));
    assert!(crate::server::trust_gate::gated(Origin::Peer, &forwarded));
}

/// While a named start through the hub runs, a send to its name (bare or `HOST/NAME`) is kept
/// for it, not refused as no session; once it answers, it is not.
#[test]
fn a_running_start_keeps_sends_to_its_name() {
    let name = format!("starting-{}", uuid::Uuid::now_v7());
    assert!(!starting::pending(&name));
    let start = starting::Start::new("lane-b", &name);
    let again = starting::Start::new("lane-b", &name);
    assert!(starting::pending(&name));
    assert!(starting::pending(&format!("lane-b/{name}")));
    assert!(!starting::pending(&format!("lane-c/{name}")));
    drop(start);
    assert!(starting::pending(&name), "the second start still runs");
    drop(again);
    assert!(!starting::pending(&name));
}

fn named() -> Asked {
    Asked { host: "cmux23".into(), auto: false }
}

/// The hub's answer to every start on 2026-11-29 05:4x..06:40Z: `503 mesh.unavailable`.
fn hub_503() -> HubError {
    let mut e = HubError::refused("the hub answered 503 mesh.unavailable");
    e.code = Some("mesh.unavailable".into());
    e.status = Some(503);
    e
}

/// The four refusals a coordinator saw on 2026-11-29, replayed. Before, each one read
/// `{"reason":"mesh.unavailable","retryable":true,"candidates":null}` and named nothing: not the
/// machine, not that the hub (and not the machine) failed, not what would take the start. Now
/// each names what was asked, what it matched on, why, and what would take it; a team-wide hub
/// failure never puts the machine into the pick's cooldown (`placement/reach.rs`).
#[test]
fn the_four_refusals_of_2026_11_29_name_what_would_take_the_start() {
    let before = error(hub_503()).data.unwrap();
    assert_eq!(before, json!({"reason": "mesh.unavailable", "retryable": true}));
    // 05:4xZ and 06:1xZ: `machine: auto`, the pick chose a machine reached only through the hub.
    for picked in ["fs-agent-lane-9", "fs-agent-lane-25"] {
        let params = json!({"_meta": {"acpmux": {"autoPlace": true, "peer": picked}}});
        let refusal = start_error(hub_503(), &Asked::of(&params, picked));
        let data = refusal.data.clone().unwrap();
        assert_eq!(data["asked"], json!({"machine": "auto", "picked": picked}));
        assert_eq!(data["askedAs"], format!("machine `auto` (the pick chose `{picked}`)"));
        assert_eq!(data["route"], "hub");
        assert_eq!(data["peer"], picked);
        assert_eq!(data["teamWide"], true);
        assert_eq!(data["retryable"], true);
        assert_eq!(data["hubStatus"], 503);
        assert!(data.get("candidates").is_none(), "no null candidates: {data}");
        assert!(data["wouldTake"][0].as_str().unwrap().contains("--machine local"), "{data}");
        assert!(refusal.message.contains("this is the team's hub, not"), "{}", refusal.message);
        assert_eq!(crate::placement::reach::refused_start(&refusal), None, "{picked}");
    }
    // 06:3xZ and 06:40Z: `machine: cmux23`, listed connected moments before.
    for _ in 0..2 {
        let refusal = start_error(hub_503(), &named());
        let data = refusal.data.clone().unwrap();
        assert_eq!(data["asked"], json!({"machine": "cmux23"}));
        assert_eq!(data["askedAs"], "machine `cmux23`");
        assert!(data["matched"].as_str().unwrap().contains("`via: hub`"), "{data}");
        // True: the machine was never asked, and the same start passes once the hub answers.
        assert_eq!(data["retryable"], true);
        assert!(refusal.message.starts_with("not started on cmux23: the mesh hub failed"));
        assert_eq!(crate::placement::reach::refused_start(&refusal), None);
    }
}

/// A refusal the hub itself gives (not one that passes) is not retryable and not team-wide.
#[test]
fn a_hub_refusal_is_neither_retryable_nor_team_wide() {
    let mut e = HubError::refused("the hub answered 403 mesh.forbidden");
    e.code = Some("mesh.forbidden".into());
    e.status = Some(403);
    let refusal = start_error(e, &named());
    let data = refusal.data.unwrap();
    assert_eq!(data["retryable"], false);
    assert_eq!(data["teamWide"], false);
    assert_eq!(data["reason"], "mesh.forbidden");
    assert_eq!(data["wouldTake"].as_array().unwrap().len(), 2, "no retry offered: {data}");
}

/// The fifth refusal of 2026-11-29, replayed: at 10:14Z `machine: auto` picked fs-agent-lane-59,
/// listed connected, and the hub answered `404 mesh.unknown_recipient` (its address book did not
/// list the machine then). Before, it read `{"reason":"mesh.unknown_recipient","retryable":false,
/// "candidates":null}`: a routing error, not retryable, and a caller stopped while three listed
/// machines had no sessions. Now it says the hub did not list the machine, that the machine did
/// not refuse, that it is retryable, and what takes it; the pick moves on (`place::try_next`).
#[test]
fn an_auto_pick_the_hub_does_not_list_is_retryable_and_names_another_machine() {
    let hub_404 = || {
        let mut e = HubError::refused("the hub answered 404 mesh.unknown_recipient");
        e.code = Some("mesh.unknown_recipient".into());
        e.status = Some(404);
        e
    };
    let before = error(hub_404()).data.unwrap();
    assert_eq!(before, json!({"reason": "mesh.unknown_recipient", "retryable": false}));
    let picked = "fs-agent-lane-59";
    let params = json!({"_meta": {"acpmux": {"autoPlace": true, "peer": picked}}});
    let refusal = start_error(hub_404(), &Asked::of(&params, picked));
    let data = refusal.data.clone().unwrap();
    assert_eq!(data["asked"], json!({"machine": "auto", "picked": picked}));
    assert_eq!(data["retryable"], true, "{data}");
    assert_eq!(data["teamWide"], false, "one machine, not the team's hub: {data}");
    assert_eq!(data["hubListed"], false);
    assert_eq!(data["hubStatus"], 404);
    assert!(data.get("candidates").is_none(), "no null candidates: {data}");
    assert!(refusal.message.contains("lists no machine `fs-agent-lane-59`"), "{}", refusal.message);
    assert!(refusal.message.contains("did not refuse it"), "{}", refusal.message);
    let take = data["wouldTake"].to_string();
    assert!(take.contains("another connected machine by name"), "{take}");
    // The hub cannot reach it now: the pick leaves it out for a while, so the same `new` goes
    // elsewhere, and `machine ls` says why (`listed_unplaceable`).
    assert!(crate::placement::reach::refused_start(&refusal).is_some());
    // The CLI's automatic start moves on to the next candidate for it.
    let as_cli = anyhow::Error::from(crate::client::DaemonError(refusal));
    assert!(crate::place::try_next(true, Some(picked), 1, &as_cli));
    assert!(!crate::place::try_next(false, Some(picked), 1, &as_cli), "named stays");
    assert!(crate::place::next_line(picked, &as_cli).contains("lists no machine"));
}
