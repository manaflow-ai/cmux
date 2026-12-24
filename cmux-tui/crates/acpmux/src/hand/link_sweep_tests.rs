use super::*;

/// #54378: an idle sweep that panicked ended the hand's sweeper for good. Supervised, the
/// sweeper starts again and its next sweep runs while sessions exist.
#[tokio::test]
async fn an_idle_sweep_that_panics_starts_the_sweeper_again() {
    crate::supervise::arm_panic("hand idle sweep", "");
    let fatal = crate::supervise::Fatal::default();
    let agents = Agents::default();
    agents.set_active_for_test(true);
    let sweeper = idle_sweeper(agents, Duration::from_millis(20), &fatal);
    let within = Duration::from_secs(10);
    let again = crate::supervise::passed("hand idle sweep", "", 3, within).await;
    sweeper.abort();
    assert!(again, "the sweeper never swept again after a sweep panicked");
}

/// With zero hand sessions, the idle sweep loop parks on `session_wake` with zero sweeps, wakes
/// when a session becomes active, and re-parks once all sessions end.
#[tokio::test(start_paused = true)]
async fn idle_sweeper_parks_with_zero_sweeps_when_empty_and_wakes_on_session() {
    let agents = Agents::default();
    let sweeper = tokio::spawn(run_idle_sweep_loop(agents.clone(), Duration::from_secs(60), false));

    // 10 sweep periods pass with 0 sessions: zero sweeps run.
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(agents.sweeps_for_test(), 0, "empty hand must park idle_sweeper with zero sweeps");

    // Starting a session wakes the sweeper and resumes periodic sweeps.
    agents.set_active_for_test(true);
    tokio::time::sleep(Duration::from_secs(125)).await;
    assert!(agents.sweeps_for_test() >= 2, "adding a session must wake the parked idle_sweeper");

    // Clearing all sessions parks the sweeper back to zero sweeps.
    agents.set_active_for_test(false);
    tokio::time::sleep(Duration::from_secs(120)).await;
    let settled = agents.sweeps_for_test();
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(
        agents.sweeps_for_test(),
        settled,
        "idle_sweeper must re-park once no sessions remain"
    );

    sweeper.abort();
}

/// `SleepWatch` (used in `serve` in place of the 2 s suspend-polling interval) ignores normal
/// 30 s keepalive intervals and backward clock steps while detecting >= 10 s suspend gaps.
#[test]
fn sleep_watch_ignores_keepalive_cadence_and_detects_suspend_gap() {
    let t0 = tokio::time::Instant::now();
    let wall0 = 1_700_000_000_000_u64;
    let mut watch = crate::peer_link::SleepWatch::new(wall0, t0);

    // Normal 30 s keepalive tick: wall and monotonic clocks advance together.
    let t1 = t0.checked_add(KEEPALIVE).unwrap_or(t0);
    let wall1 = wall0.saturating_add(30_000);
    assert!(watch.check_at(wall1, t1).is_none(), "30 s keepalive must not read as suspend");

    // Backward wall-clock adjustment: never reads as suspend.
    let t2 = t1.checked_add(KEEPALIVE).unwrap_or(t1);
    let wall2 = wall1.saturating_sub(60_000);
    assert!(watch.check_at(wall2, t2).is_none());

    // Machine/VM paused 25 s between keepalives: wall jumps 55 s while monotonic moves 30 s.
    let t3 = t2.checked_add(KEEPALIVE).unwrap_or(t2);
    let resumed = watch.check_at(wall2.saturating_add(55_000), t3);
    assert!(resumed.is_some(), "wall-ahead-of-monotonic gap >= 10 s must trigger resume");
}

fn test_hand_config() -> Arc<HandConfig> {
    Arc::new(HandConfig {
        api: "https://example.invalid".into(),
        hand: "hand_test".into(),
        key: "secret".into(),
        profile: super::super::config::Profile::Mac,
        roots: Vec::new(),
        allow: Vec::new(),
        agent_policy: "ask".into(),
    })
}

/// Unsent `res` and `approve` replies are stashed in `pending_out` outside the bounded channel
/// so a full outbound event queue can never drop them across a wake/reconnect.
#[test]
fn stash_reply_preserves_res_and_approve_and_ignores_events() {
    let mut pending = None;
    stash_reply(&mut pending, json!({ "t": "event", "session": "s1", "seq": 1 }));
    assert!(pending.is_none(), "event frames should not be stashed in pending_out");

    let res = json!({ "t": "res", "id": "r1", "ok": true, "value": {} });
    stash_reply(&mut pending, res.clone());
    assert_eq!(pending, Some(res));

    pending = None;
    let approve = json!({ "t": "approve", "id": "a1", "req": "r2", "summary": {} });
    stash_reply(&mut pending, approve.clone());
    assert_eq!(pending, Some(approve));
}

/// Draining ready incoming frames on wake delivers a buffered `approval` even when preceded by
/// a `pong` (or when another `select!` branch detected the suspend jump), then returns `Resumed`.
#[test]
fn drain_ready_incoming_dispatches_approval_behind_pong_before_resume() {
    let cfg = test_hand_config();
    let agents = Agents::default();
    let (out_tx, _out_rx) = mpsc::channel(1);
    let approvals: Approvals = Arc::default();
    let (tx, mut rx) = oneshot::channel();
    approvals.lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert("a1".into(), tx);
    let mut last_pong = tokio::time::Instant::now();

    let approval =
        Ws::Text(json!({ "t": "approval", "id": "a1", "allow": true }).to_string().into());
    let mut source = futures_util::stream::iter([Ok(Ws::Text("pong".into())), Ok(approval)])
        .chain(futures_util::stream::pending());
    let incoming =
        IncomingCtx { cfg: &cfg, agents: &agents, out_tx: &out_tx, approvals: &approvals };
    let ended = incoming.drain_ready(&mut source, &mut last_pong);
    assert!(matches!(ended, Ended::Resumed));
    assert_eq!(rx.try_recv(), Ok(true), "buffered approval must reach waiter before reconnect");
}

/// Draining ready incoming frames on wake preserves a buffered `CLOSE_REVOKED` (`4401`/`4403`)
/// behind an earlier frame rather than masking it as `Ended::Resumed`.
#[test]
fn drain_ready_incoming_honors_revoked_close_behind_pong() {
    use tokio_tungstenite::tungstenite::protocol::CloseFrame;

    let cfg = test_hand_config();
    let agents = Agents::default();
    let (out_tx, _out_rx) = mpsc::channel(1);
    let approvals: Approvals = Arc::default();
    let mut last_pong = tokio::time::Instant::now();

    let close = Ws::Close(Some(CloseFrame { code: 4401.into(), reason: "revoked".into() }));
    let mut source = futures_util::stream::iter([Ok(Ws::Text("pong".into())), Ok(close)]);
    let incoming =
        IncomingCtx { cfg: &cfg, agents: &agents, out_tx: &out_tx, approvals: &approvals };
    let ended = incoming.drain_ready(&mut source, &mut last_pong);
    assert!(matches!(ended, Ended::Revoked(4401)));
}
