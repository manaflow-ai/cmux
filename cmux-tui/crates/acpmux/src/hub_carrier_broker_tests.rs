use super::*;

#[test]
fn broker_streams_classify_before_the_circuit_opens() {
    use crate::hub_carrier::{CircuitLane, CircuitService};
    let broker = CircuitService::LaneGhBroker;
    let lane = |first: &[u8]| CircuitLane::of(broker).for_stream(broker, first);
    assert_eq!(lane(b""), CircuitLane::Cheap);
    assert_eq!(lane(b"{\"op\":\"ping\",\"check_push\":false}\n"), CircuitLane::Cheap);
    assert_eq!(lane(b"{\"op\":\"call\",\"tool\":\"now_keys\"}\n"), CircuitLane::Cheap);
    assert_eq!(lane(b"{\"op\":\"fleet_git_pipe\"}\nPACK"), CircuitLane::Bulk);
    assert_eq!(lane(br#"{"op":"call","tool":"fetch"}"#), CircuitLane::Bulk);
    assert_eq!(lane(br#"{"op":"call","tool":"push"}"#), CircuitLane::Bulk);
    assert_eq!(lane(br#"{"op":"unknown"}"#), CircuitLane::Bulk);
    assert_eq!(lane(br#"{"op":"cal"#), CircuitLane::Bulk);
    assert!(!CircuitLane::Bulk.can_borrow_cheap(broker));
    assert!(CircuitLane::Bulk.can_borrow_cheap(CircuitService::TransferSource));
    assert_eq!(
        CircuitLane::Cheap.for_stream(CircuitService::Acpmux, b"opaque"),
        CircuitLane::Cheap
    );
}

#[test]
fn broker_streams_ping_can_open_during_a_stalled_git_dial() {
    use crate::hub_carrier::{CircuitLane, CircuitService, mux::KeptCircuits};
    let circuits = KeptCircuits::default();
    let broker = CircuitService::LaneGhBroker;
    let slot =
        |early: &[u8]| circuits.slot("peer", CircuitLane::of(broker).for_stream(broker, early));
    let git = slot(br#"{"op":"fleet_git_pipe"}"#);
    let _opening = git.try_lock().expect("the git dial owns its circuit");
    assert!(slot(br#"{"op":"call","tool":"fetch"}"#).try_lock().is_err());
    assert!(slot(br#"{"op":"ping"}"#).try_lock().is_ok());
    assert!(slot(b"").try_lock().is_ok());
}

fn book() -> Vec<(String, String)> {
    vec![
        ("a".repeat(44), "gcp-agent-lane-10".to_owned()),
        ("b".repeat(44), "twice".to_owned()),
        ("b".repeat(44), "twice-again".to_owned()),
        ("c".repeat(44), "../etc".to_owned()),
    ]
}

#[test]
fn a_listed_machine_reaches_its_own_socket_beside_the_brokers() {
    let got = admit(Some("/srv/broker/broker.sock"), &book(), &"a".repeat(44)).unwrap();
    assert_eq!(got, PathBuf::from("/srv/broker/client-gcp-agent-lane-10.sock"));
}

#[test]
fn no_configured_broker_is_off() {
    let refused = admit(None, &book(), &"a".repeat(44)).unwrap_err();
    assert_eq!(refused.reason, "service.off");
}

#[test]
fn an_unlisted_twice_listed_or_odd_name_is_refused() {
    for from in ["z".repeat(44), "b".repeat(44), "c".repeat(44)] {
        let refused = admit(Some("/srv/broker.sock"), &book(), &from).unwrap_err();
        assert_eq!(refused.reason, "service.unknown_machine", "{from}");
    }
}

#[test]
fn a_refusal_says_which_key_and_whether_it_is_unlisted_or_listed_twice() {
    let unlisted = admit(Some("/srv/broker.sock"), &book(), &"z".repeat(44)).unwrap_err();
    assert!(unlisted.message.contains("zzzzzzzzzzzz..."), "{unlisted}");
    assert!(unlisted.message.contains("in none of the book's 4 rows"), "{unlisted}");
    let twice = admit(Some("/srv/broker.sock"), &book(), &"b".repeat(44)).unwrap_err();
    assert!(twice.message.contains("listed as twice, twice-again"), "{twice}");
    assert!(
        twice.message.starts_with("the hub's address book does not name the dialing machine once")
    );
}

#[test]
fn a_relative_broker_socket_is_misconfigured() {
    let refused = admit(Some("broker.sock"), &book(), &"a".repeat(44)).unwrap_err();
    assert_eq!(refused.reason, "service.misconfigured");
}

// ---- the per-caller budget ----

fn small() -> Limits {
    Limits {
        ping_slots: 2,
        cheap_slots: 4,
        bulk_slots: 2,
        caller_cheap_inflight: 4,
        caller_bulk_inflight: 2,
        caller_cheap_per_min: 100,
        caller_bulk_per_min: 100,
        create_reserve: 1,
    }
}

/// A queued create jumps ahead of the machine's routine bulk calls: with every bulk slot held by
/// state syncs and fetches, a `pr_create` still takes a reserved slot; a routine call does not,
/// and a second create past the reserve is busy as before.
#[test]
fn a_create_takes_the_reserve_when_routine_calls_hold_every_bulk_slot() {
    let budget = Budget::new(small());
    let now = Instant::now();
    let _s = budget.admit("m", "a", Cost::Bulk, now).unwrap();
    let _f = budget.admit("m", "b", Cost::Bulk, now).unwrap();
    assert_eq!(budget.admit("m", "c", Cost::Bulk, now).unwrap_err().why, Refused::MachineSlots);
    let line = br#"{"op":"call","tool":"pr_create","repo":"a/b","lane":"c","args":{}}"#;
    let got = classify(line);
    assert!(got.create);
    assert!(!classify(br#"{"op":"call","tool":"state_put","lane":"c"}"#).create);
    let _c = budget.admit_call("m", "c", got.cost, None, got.create, now).unwrap();
    assert_eq!(
        budget.admit_call("m", "d", Cost::Bulk, None, true, now).unwrap_err().why,
        Refused::MachineSlots
    );
}

#[test]
fn pings_and_reads_are_cheap_and_everything_else_is_bulk() {
    assert_eq!(classify(br#"{"op":"ping","check_push":false}"#).cost, Cost::Ping);
    assert_eq!(classify(br#"{"op":"ping","lane":"x"}"#).cost, Cost::Ping);
    let cheap = [
        r#"{"op":"call","tool":"get","repo":"a/b","lane":"x","args":{}}"#,
        r#"{"op":"call","tool":"ci_status","lane":"x"}"#,
        r#"{"op":"call","tool":"ci_wait","lane":"x"}"#,
        r#"{"op":"call","tool":"content_pause","lane":"x"}"#,
        // Control reads that gate creates and key lookups never wait behind bulk calls.
        r#"{"op":"call","tool":"content_pause","repo":"a/b","args":{}}"#,
        r#"{"op":"call","tool":"now_keys","repo":"a/b","args":{}}"#,
    ];
    for line in cheap {
        assert_eq!(classify(line.as_bytes()).cost, Cost::Cheap, "{line}");
    }
    let bulk = [
        r#"{"op":"call","tool":"push","lane":"x"}"#,
        r#"{"op":"call","tool":"ci","lane":"x"}"#,
        r#"{"op":"call","tool":"land","lane":"x"}"#,
        r#"{"op":"call","tool":"never_heard_of_it","lane":"x"}"#,
        r#"{"op":"fetch"}"#,
        r#"{"op":"call"}"#,
        "not json",
        "",
    ];
    for line in bulk {
        assert_eq!(classify(line.as_bytes()).cost, Cost::Bulk, "{line}");
    }
}

#[test]
fn the_caller_key_is_the_lane_field_and_empty_when_absent() {
    assert_eq!(classify(br#"{"op":"ping","lane":"lane-7"}"#).lane, "lane-7");
    assert_eq!(classify(br#"{"op":"ping"}"#).lane, "");
    assert_eq!(classify(br#"{"op":"ping","lane":5}"#).lane, "");
}

#[test]
fn one_lane_cannot_take_more_than_its_share_of_a_machines_bulk_slots() {
    let budget = Budget::new(small());
    let now = Instant::now();
    let a1 = budget.admit("m", "a", Cost::Bulk, now).unwrap();
    let _a2 = budget.admit("m", "a", Cost::Bulk, now).unwrap();
    let refused = budget.admit("m", "a", Cost::Bulk, now).unwrap_err();
    assert_eq!(refused.why, Refused::CallerInflight);
    // Lane b still gets a slot of the machine's two... until they are all held.
    let _b = budget.admit("m", "b", Cost::Bulk, now);
    assert_eq!(budget.admit("m", "c", Cost::Bulk, now).unwrap_err().why, Refused::MachineSlots);
    // Another machine has slots of its own.
    assert!(budget.admit("other", "a", Cost::Bulk, now).is_ok());
    drop(a1);
    assert!(budget.admit("m", "a", Cost::Bulk, now).is_ok());
}

#[test]
fn a_caller_over_its_minute_waits_for_its_oldest_call_to_age_out() {
    let budget = Budget::new(Limits { caller_bulk_per_min: 2, ..small() });
    let t0 = Instant::now();
    drop(budget.admit("m", "a", Cost::Bulk, t0).unwrap());
    drop(budget.admit("m", "a", Cost::Bulk, t0 + Duration::from_secs(10)).unwrap());
    let busy = budget.admit("m", "a", Cost::Bulk, t0 + Duration::from_secs(20)).unwrap_err();
    assert_eq!(busy.why, Refused::CallerRate);
    assert_eq!(busy.retry_after_s, 40);
    // Another lane is not spent, and the first call ages out of the window at 60 s.
    assert!(budget.admit("m", "b", Cost::Bulk, t0 + Duration::from_secs(20)).is_ok());
    assert!(budget.admit("m", "a", Cost::Bulk, t0 + Duration::from_secs(61)).is_ok());
}

/// One git fetch through git-remote-lanegh is many upload_pack calls; it counts once toward its
/// lane's minute (2026-12-06: a machine's lazy blob reads spent its 120-a-minute bulk
/// count and its fetches were refused "this lane's bulk calls this minute are spent").
#[test]
fn the_calls_of_one_fetch_count_once_toward_the_lanes_minute() {
    let budget = Budget::new(Limits { caller_bulk_per_min: 2, ..small() });
    let t0 = Instant::now();
    for i in 0..10 {
        let at = t0 + Duration::from_secs(i);
        drop(budget.admit_in("m", "a", Cost::Bulk, Some("fetch-1"), at).unwrap());
    }
    drop(budget.admit_in("m", "a", Cost::Bulk, Some("fetch-2"), t0).unwrap());
    // Two fetches are the minute's two: a third fetch, or a call of none, waits for the window.
    let third =
        budget.admit_in("m", "a", Cost::Bulk, Some("fetch-3"), t0 + Duration::from_secs(10));
    assert_eq!(third.unwrap_err().why, Refused::CallerRate);
    let plain = budget.admit("m", "a", Cost::Bulk, t0 + Duration::from_secs(10));
    assert_eq!(plain.unwrap_err().why, Refused::CallerRate);
    // A charged fetch goes on within its window, still under the in-flight cap.
    let at = t0 + Duration::from_secs(20);
    let _one = budget.admit_in("m", "a", Cost::Bulk, Some("fetch-1"), at).unwrap();
    let _two = budget.admit_in("m", "a", Cost::Bulk, Some("fetch-1"), at).unwrap();
    let over = budget.admit_in("m", "a", Cost::Bulk, Some("fetch-1"), at).unwrap_err();
    assert_eq!(over.why, Refused::CallerInflight);
    // Past the window the fetch is charged again, as one new call.
    drop((_one, _two));
    let later = t0 + Duration::from_secs(61);
    drop(budget.admit_in("m", "a", Cost::Bulk, Some("fetch-1"), later).unwrap());
    let key = ("m".to_owned(), "a".to_owned(), Cost::Bulk);
    assert_eq!(budget.table.lock().unwrap().callers[&key].started.len(), 1);
}

#[test]
fn the_fetch_key_is_the_fetch_id_field() {
    let line = br#"{"op":"call","tool":"upload_pack","lane":"x","fetch_id":"f-1"}"#;
    assert_eq!(classify(line).fetch.as_deref(), Some("f-1"));
    assert_eq!(classify(br#"{"op":"call","tool":"upload_pack"}"#).fetch, None);
    assert_eq!(classify(br#"{"op":"call","fetch_id":""}"#).fetch, None);
    assert_eq!(classify(br#"{"op":"call","fetch_id":7}"#).fetch, None);
}

#[test]
fn cheap_calls_have_slots_bulk_calls_cannot_take() {
    let budget = Budget::new(small());
    let now = Instant::now();
    let _held: Vec<_> =
        (0..2).map(|i| budget.admit("m", &format!("l{i}"), Cost::Bulk, now).unwrap()).collect();
    assert!(budget.admit("m", "l2", Cost::Bulk, now).is_err());
    for _ in 0..4 {
        std::mem::forget(budget.admit("m", "l2", Cost::Cheap, now).unwrap());
    }
}

/// 2026-12-11: every ping the forwards sent got "busy: this lane already has its share
/// of cheap calls running" while the lane's long reads held its cheap share, so the forward read
/// the busy owner as down and failed over. A ping has slots of its own: with the lane's (and the
/// machine's) cheap slots all held, a ping is admitted, and pings in turn never take a read's.
#[test]
fn a_ping_is_admitted_while_the_lanes_cheap_share_is_held() {
    let budget = Budget::new(small());
    let now = Instant::now();
    let read = || budget.admit("m", "", Cost::Cheap, now);
    let reads: Vec<_> = (0..4).map(|_| read().unwrap()).collect();
    assert_eq!(read().unwrap_err().why, Refused::CallerInflight);
    let p1 = budget.admit("m", "", Cost::Ping, now).unwrap();
    let _p2 = budget.admit("m", "other", Cost::Ping, now).unwrap();
    // A flood of pings is bounded by its own slots, and leaves the reads' alone.
    assert_eq!(budget.admit("m", "x", Cost::Ping, now).unwrap_err().why, Refused::MachineSlots);
    drop(reads);
    assert!(read().is_ok());
    drop(p1);
    assert!(budget.admit("m", "x", Cost::Ping, now).is_ok());
}

#[test]
fn the_refusal_is_the_busy_line_lane_gh_asks_again_on() {
    let line = Busy { why: Refused::MachineSlots, retry_after_s: 2 }.line(Cost::Bulk);
    assert!(line.ends_with('\n'));
    let v: serde_json::Value = serde_json::from_str(line.trim_end()).unwrap();
    assert_eq!(v["ok"], false);
    let error = v["error"].as_str().unwrap();
    assert!(error.starts_with("busy:") && error.contains("nothing was started"), "{error}");
    assert!(error.contains("retry after 2s"));
    assert_eq!(v["retry_after"], 2);
}

#[cfg(unix)]
mod stream {
    use super::*;
    use tokio::io::{AsyncBufReadExt, BufReader};
    use tokio::net::UnixListener;
    use tokio::sync::{Semaphore, watch};

    /// A broker stand-in with `workers` threads' worth of capacity, as the real one has: a
    /// connection takes a worker before it reads its line, a `push` holds it until
    /// `release`, and every request is answered `{"ok":true,"echo":<line>}`.
    fn fake_broker(
        dir: &Path,
        workers: usize,
    ) -> (PathBuf, watch::Sender<bool>, tokio::task::JoinHandle<()>) {
        let socket = dir.join("client-m.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let (release, released) = watch::channel(false);
        let pool = Arc::new(Semaphore::new(workers));
        let task = tokio::spawn(async move {
            loop {
                let Ok((conn, _)) = listener.accept().await else { return };
                let pool = pool.clone();
                let mut released = released.clone();
                tokio::spawn(async move {
                    let _worker = pool.acquire_owned().await.unwrap();
                    let (read, mut write) = conn.into_split();
                    let mut line = String::new();
                    if BufReader::new(read).read_line(&mut line).await.unwrap_or(0) == 0 {
                        return;
                    }
                    if line.contains(r#""tool":"push""#) {
                        let _ = released.wait_for(|r| *r).await;
                    }
                    let echo = serde_json::json!({"ok": true, "echo": line.trim_end()});
                    let _ = write.write_all(format!("{echo}\n").as_bytes()).await;
                });
            }
        });
        (socket, release, task)
    }

    /// One request through the budget: the answer line and how long it took.
    async fn ask(socket: &Path, budget: &Arc<Budget>, line: &str) -> (serde_json::Value, Duration) {
        let began = Instant::now();
        let (mut client, server) = tokio::io::duplex(PIPE_BYTES);
        tokio::spawn(serve(server, socket.to_path_buf(), "m".into(), budget.clone()));
        client.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        let mut answer = String::new();
        BufReader::new(client).read_line(&mut answer).await.unwrap();
        (serde_json::from_str(&answer).unwrap(), began.elapsed())
    }

    fn push(lane: &str) -> String {
        format!(r#"{{"op":"call","tool":"push","repo":"a/b","lane":"{lane}","args":{{}}}}"#)
    }

    const PING: &str = r#"{"op":"ping","check_push":false}"#;

    #[tokio::test(flavor = "multi_thread")]
    async fn the_first_line_reaches_the_broker_whole_and_its_answer_comes_back() {
        let dir = tempfile::tempdir().unwrap();
        let (socket, _release, _broker) = fake_broker(dir.path(), 4);
        let budget = Budget::new(small());
        let (answer, _) = ask(&socket, &budget, PING).await;
        assert_eq!(answer["ok"], true);
        assert_eq!(answer["echo"], PING);
    }

    /// Durability 4.6: hold every bulk slot, and a cheap ping still answers; a further bulk
    /// call is answered busy at once instead of waiting behind the held ones.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_ping_answers_while_every_bulk_slot_is_held() {
        let dir = tempfile::tempdir().unwrap();
        let (socket, release, _broker) = fake_broker(dir.path(), 3);
        let budget = Budget::new(Limits { bulk_slots: 2, ..small() });
        let held: Vec<_> = (0..2)
            .map(|i| {
                let (socket, budget) = (socket.clone(), budget.clone());
                tokio::spawn(async move { ask(&socket, &budget, &push(&format!("l{i}"))).await })
            })
            .collect();
        // Both bulk slots are taken once the broker's workers are.
        tokio::time::timeout(Duration::from_secs(5), async {
            while budget.table.lock().unwrap().machines.get("m").map_or(0, |m| m.bulk) < 2 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();

        let (ping, took) = ask(&socket, &budget, PING).await;
        assert_eq!(ping["ok"], true);
        assert!(took < Duration::from_secs(1), "ping took {took:?}");
        let (third, refused_in) = ask(&socket, &budget, &push("l2")).await;
        assert_eq!(third["ok"], false);
        assert!(third["error"].as_str().unwrap().starts_with("busy:"));
        assert!(refused_in < Duration::from_secs(1), "refusal took {refused_in:?}");

        release.send(true).unwrap();
        for held in held {
            assert_eq!(held.await.unwrap().0["ok"], true);
        }
        // The slots came back.
        assert_eq!(ask(&socket, &budget, &push("l2")).await.0["ok"], true);
    }

    /// A caller whose side never ends (its process gone, its circuit dropped without a close)
    /// gives its slot back once the broker has answered and closed: before, the stream and its
    /// slot stayed for the daemon's life, and a machine's bulk slots all filled that way
    /// (2026-12-10: "all of this machine's bulk slots are held" with no call at the broker).
    #[tokio::test(flavor = "multi_thread")]
    async fn a_caller_that_never_closes_gives_its_slot_back_once_the_broker_answered() {
        let dir = tempfile::tempdir().unwrap();
        let (socket, release, _broker) = fake_broker(dir.path(), 2);
        release.send(true).unwrap();
        let budget = Budget::new(small());
        let (mut client, server) = tokio::io::duplex(PIPE_BYTES);
        tokio::spawn(serve(server, socket.to_path_buf(), "m".into(), budget.clone()));
        client.write_all(format!("{}\n", push("l0")).as_bytes()).await.unwrap();
        let mut answer = String::new();
        BufReader::new(&mut client).read_line(&mut answer).await.unwrap();
        assert!(answer.contains(r#""ok":true"#), "{answer}");
        // `client` stays open: no close ever reaches the stream from the caller's side.
        tokio::time::timeout(ANSWERED_GRACE + Duration::from_secs(3), async {
            while budget.table.lock().unwrap().machines.get("m").map_or(0, |m| m.bulk) > 0 {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the bulk slot was still held after the broker answered and closed");
        drop(client);
    }

    /// The number for the PR: a broker with 3 workers and bulk calls that hold them for
    /// 500 ms. Before (no cap on bulk streams) the ping waits behind them; after, bulk is
    /// held to 2 of the 3 workers, so the ping has one. Run with `--nocapture` to see it.
    #[tokio::test(flavor = "multi_thread")]
    async fn ping_latency_with_the_bulk_slots_held_before_and_after() {
        async fn trial(limits: Limits) -> Duration {
            let dir = tempfile::tempdir().unwrap();
            let (socket, release, _broker) = fake_broker(dir.path(), 3);
            let budget = Budget::new(limits);
            for i in 0..8 {
                let (socket, budget) = (socket.clone(), budget.clone());
                tokio::spawn(async move { ask(&socket, &budget, &push(&format!("l{i}"))).await });
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
            let freed = tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(500)).await;
                let _ = release.send(true);
            });
            let (ping, took) = ask(&socket, &budget, PING).await;
            assert_eq!(ping["ok"], true);
            freed.abort();
            took
        }
        let unbudgeted = Limits {
            bulk_slots: usize::MAX,
            caller_bulk_inflight: usize::MAX,
            caller_bulk_per_min: usize::MAX,
            ..small()
        };
        let before = trial(unbudgeted).await;
        let after = trial(Limits { bulk_slots: 2, caller_bulk_inflight: 2, ..small() }).await;
        println!("ping with all bulk held: before {before:?}, after {after:?}");
        assert!(before >= Duration::from_millis(300), "before {before:?}");
        assert!(after < Duration::from_millis(250), "after {after:?}");
    }
}

#[test]
fn default_limits_fit_a_machine_running_dozens_of_lanes() {
    // 2026-12-10: one Mac's lane-less gh calls and 32 lands shared 8 bulk slots and 3 per lane, so
    // the create-pause ask queued behind them for good. The broker's own pools stay the authority.
    let l = Limits::default();
    assert!(l.bulk_slots >= 32 && l.caller_bulk_inflight >= 12 && l.caller_cheap_inflight >= 48);
    let budget = Budget::new(l);
    let now = Instant::now();
    let held: Vec<_> = (0..12).map(|_| budget.admit("m", "", Cost::Bulk, now).unwrap()).collect();
    assert_eq!(held.len(), 12);
    // a pause ask is cheap: full bulk slots never refuse it
    let ask = classify(br#"{"op":"call","tool":"content_pause"}"#);
    assert!(budget.admit("m", &ask.lane, ask.cost, now).is_ok());
}

#[test]
fn a_stream_hold_is_bounded_above_the_longest_call() {
    assert!(STREAM_MAX_HOLD.as_secs() > 1805);
}
