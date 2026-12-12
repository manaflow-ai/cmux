use super::*;
use crate::server::MuxClientRegistryExt as _;

/// The prelaunched host runs the program the create commits, so it
/// resolves `terminal-frontend-shell-integration-v1` the same way.
#[test]
fn prelaunch_follows_the_frontend_shell_flag() {
    let command: Command = serde_json::from_value(json!({
        "cmd": "new-tab", "env": {"SHELL": "/opt/frontend/bin/zsh"},
    }))
    .unwrap();
    let frontend = PrelaunchRequest::of(&command, true).unwrap();
    assert_eq!(frontend.argv, Some(vec!["/opt/frontend/bin/zsh".to_string()]));
    assert_eq!(PrelaunchRequest::of(&command, false).unwrap().argv, None);
}

#[test]
fn split_ordering_barrier_holds_inline_layout_mutations_until_split_finishes() {
    let scheduler = ConnectionSurfaceScheduler::default();
    let parse = |value: Value| -> Request { serde_json::from_value(value).unwrap() };
    let push = |state: &mut ConnectionSurfaceState, req: Request| {
        let permit = scheduler.admission.try_reserve_bytes(1).unwrap();
        state.requests.push_back(PendingSurfaceRequest {
            request: req,
            retained_bytes: 1,
            _bytes_permit: permit,
            slow_log: None,
        });
    };

    let swap = parse(json!({"cmd": "swap-pane", "pane": 1, "target": 2}));
    let zoom = parse(json!({"cmd": "zoom-pane", "pane": 1}));
    let close = parse(json!({"cmd": "close-pane", "pane": 2}));
    let set_ratio = parse(json!({"cmd": "set-split-ratio", "split": 3, "ratio": 0.4}));
    let set_sizes = parse(json!({
        "cmd": "set-layout-sizes",
        "values": [{"split": 3, "ratio": 0.4}],
        "transaction": 1,
    }));
    let split = parse(json!({"cmd": "split", "pane": 1, "dir": "right", "sizing": "even"}));
    let send = parse(json!({"cmd": "send", "surface": 1, "text": "a"}));

    assert!(swap.cmd.requires_split_barrier());
    assert!(zoom.cmd.requires_split_barrier());
    assert!(close.cmd.requires_split_barrier());
    assert!(set_ratio.cmd.requires_split_barrier());
    assert!(set_sizes.cmd.requires_split_barrier());
    assert!(!split.cmd.requires_split_barrier(), "splits keep burst grouping");
    assert!(split.cmd.creates_layout_pane());
    assert!(!send.cmd.requires_split_barrier(), "terminal input stays non-blocking");

    // Simulate an in-flight split on this connection.
    scheduler.begin_creation(true);
    {
        let mut state = scheduler.state.lock().unwrap();
        push(&mut state, split);
        assert_eq!(
            ConnectionSurfaceScheduler::next_runnable_index(&state),
            Some(0),
            "second split in a burst must not be blocked by earlier split"
        );
        state.requests.clear();
        push(&mut state, swap);
        assert_eq!(
            ConnectionSurfaceScheduler::next_runnable_index(&state),
            None,
            "swap-pane must wait while a split on the same connection is in flight"
        );
    }

    // Once the split finishes committing, swap-pane becomes runnable immediately.
    scheduler.finish_creation(true);
    {
        let state = scheduler.state.lock().unwrap();
        assert_eq!(
            ConnectionSurfaceScheduler::next_runnable_index(&state),
            Some(0),
            "swap-pane must run immediately after in-flight split finishes"
        );
    }
}

#[test]
fn prelaunch_panic_drains_queued_creation_and_unblocks_layout_barrier() {
    use std::sync::mpsc;

    use crate::server::tests::{captured_writer, test_mux};

    let mux = test_mux();
    let first = mux.new_workspace(None, Some((80, 24))).unwrap();
    let pane = mux.with_state(|state| state.pane_of(first.id).unwrap());
    let (writer, outbound) = captured_writer();
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());

    // Hold seq=0 inside its prelaunch hook until seq=1 has already stored its
    // `CreationPermit` + `launched` result and exited its pool worker, then panic
    // seq=0 so `Unlaunched::drop` must release seq=0's permit, drain seq=1, and
    // unblock the barriered layout mutation queued behind them.
    let (seq0_entered_tx, seq0_entered_rx) = mpsc::channel::<()>();
    let (seq1_exited_tx, seq1_exited_rx) = mpsc::channel::<()>();
    let seq1_exited_rx = Mutex::new(seq1_exited_rx);
    mux.set_creation_launch_hook_for_test(move |seq, job_ended| {
        if seq == 0 && !job_ended {
            let _ = seq0_entered_tx.send(());
            let _ = seq1_exited_rx.lock().unwrap().recv_timeout(Duration::from_secs(10));
            panic!("simulated prelaunch panic on seq=0");
        }
        if seq == 1 && job_ended {
            let _ = seq1_exited_tx.send(());
        }
    });

    for (id, request) in [
        (10_u64, json!({"id": 10, "cmd": "split", "pane": pane, "dir": "right", "sizing": "even"})),
        (11_u64, json!({"id": 11, "cmd": "split", "pane": pane, "dir": "right", "sizing": "even"})),
        (12_u64, json!({"id": 12, "cmd": "zoom-pane", "pane": pane, "mode": "on"})),
    ] {
        assert!(
            handle_connection_frame(
                &mux,
                client,
                ClientTransport::Unix,
                &request.to_string(),
                &writer,
                &scheduler,
            ),
            "failed dispatching frame {id}"
        );
    }

    seq0_entered_rx.recv_timeout(Duration::from_secs(10)).expect("seq=0 did not enter prelaunch");
    // Wait with a bounded watchdog so a regression deadlocking the barrier fails fast.
    let wait_scheduler = scheduler.clone();
    let (done_tx, done_rx) = mpsc::channel();
    std::thread::spawn(move || {
        wait_scheduler.finish_and_wait();
        let _ = done_tx.send(());
    });
    done_rx
        .recv_timeout(Duration::from_secs(15))
        .expect("scheduler deadlocked after seq=0 prelaunch panic");

    assert_eq!(
        scheduler.state.lock().unwrap().active_layout_creations,
        0,
        "active_layout_creations must return to 0 after prelaunch panic drain"
    );

    let replies: Vec<Value> = std::iter::from_fn(|| outbound.try_pop())
        .filter_map(|line| serde_json::from_str::<Value>(&line).ok())
        .filter(|reply| reply.get("id").is_some())
        .collect();
    let reply_ids: Vec<u64> =
        replies.iter().filter_map(|reply| reply.get("id").and_then(Value::as_u64)).collect();
    assert!(reply_ids.contains(&11), "seq=1 split must commit and reply: {replies:?}");
    assert!(reply_ids.contains(&12), "barriered zoom-pane must unblock and reply: {replies:?}");
    for reply in &replies {
        assert_eq!(reply["ok"], true, "unexpected error reply: {reply:?}");
    }
    mux.with_state(|state| {
        let screen = &state.workspaces[0].screens[0];
        let mut panes = Vec::new();
        screen.root.pane_ids(&mut panes);
        assert_eq!(panes.len(), 2, "seq=1 split must leave 2 live panes");
        assert_eq!(screen.zoomed_pane, Some(pane), "barriered zoom-pane must have committed");
    });
}
