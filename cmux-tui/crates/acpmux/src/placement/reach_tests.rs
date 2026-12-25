use super::*;

#[test]
fn a_stale_reading_or_a_failed_read_after_it_is_unreachable() {
    let now = 10 * STALE_MS;
    assert_eq!(row_unreachable(&json!({"healthAt": now - 60_000}), now), None);
    let stale = row_unreachable(&json!({"healthAt": now - STALE_MS - 1}), now).unwrap();
    assert!(stale.contains("5 min old"), "{stale}");
    let failed =
        row_unreachable(&json!({"healthAt": now - 90_000, "healthFailedAt": now - 30_000}), now)
            .unwrap();
    assert!(failed.contains("failed 30s ago"), "{failed}");
    // A read that failed before the reading it has is old news.
    assert_eq!(
        row_unreachable(&json!({"healthAt": now - 1_000, "healthFailedAt": now - 30_000}), now),
        None
    );
    // No reading and no failure: unknown, not unreachable (`weigh` says so).
    assert_eq!(row_unreachable(&json!({}), now), None);
    assert!(row_unreachable(&json!({"healthFailedAt": now - 1_000}), now).is_some());
}

#[test]
fn a_failed_transfer_keeps_a_host_off_for_the_cooldown() {
    let mut f = Failures::default();
    f.record("Lane-A", "scp: Connection closed", 1_000);
    let why = f.failure("lane-a", 31_000).unwrap();
    assert!(why.contains("scp: Connection closed 30s ago"), "{why}");
    assert!(why.contains("tried again in 10 min"), "{why}");
    assert_eq!(f.failure("lane-a", 1_000 + COOLDOWN_MS), None);
    assert_eq!(f.failure("lane-b", 2_000), None);
    // Round trip through the file's bytes.
    assert_eq!(Failures::parse(&f.to_bytes()), f);
    assert!(f.clear("lane-a"));
    assert_eq!(f.failure("lane-a", 2_000), None);
    assert_eq!(Failures::parse(b"not json"), Failures::default());
}

/// A lane host, 2026-11-28: its chat folder refused every start while `machine pick`
/// saw room for 6 and kept sending starts there.
#[test]
fn a_refused_start_keeps_the_host_out_of_the_pick_until_a_start_works_or_the_cooldown_ends() {
    use crate::rpc::RpcError;
    let refused = RpcError::invalid_params(
        "the Cloud chat folder could not be made: /home/cmux/chats is not a directory",
    )
    .with_data(json!({"reason": "session_new.invalid_params"}));
    let why = refused_start(&refused).unwrap();
    assert!(why.starts_with("session_new.invalid_params: the Cloud chat folder"), "{why}");
    let mut f = Failures::default();
    f.record_refused("Lane-Host", &why, 1_000);
    let said = f.failure("lane-host", 61_000).unwrap();
    assert!(said.starts_with("start refused: session_new.invalid_params"), "{said}");
    assert!(said.contains("60s ago; tried again in 9 min"), "{said}");
    assert_eq!(Failures::parse(&f.to_bytes()), f, "the kind survives the file");
    // The bounded mark ends by itself.
    assert_eq!(f.failure("lane-host", 1_000 + COOLDOWN_MS), None);
    // A start there that worked forgets it at once.
    assert!(f.has("lane-host") && f.clear("lane-host"));
    assert_eq!(f.failure("lane-host", 2_000), None);
}

#[test]
fn only_the_hosts_own_refusals_count() {
    use crate::rpc::RpcError;
    let with = |reason: &str| RpcError::invalid_params("no").with_data(json!({"reason": reason}));
    for host_fault in [
        CHAT_FOLDER_REASON,
        "session_new.internal",
        "session_new.not_found",
        "agent.exited",
        "peer_start_timeout",
    ] {
        assert!(refused_start(&with(host_fault)).is_some(), "{host_fault}");
    }
    assert!(refused_start(&RpcError::internal("boom")).is_some(), "no reason at all");
    for callers in [
        "remote.cwd_not_checkout",
        "remote.full_access_required",
        "policy.denied",
        "trust.pending",
        "peer.forward_refused",
        "peer_unreachable",
        crate::rpc::NO_PEER,
        "session_new.not_allowed",
        "message.too_large",
    ] {
        assert_eq!(refused_start(&with(callers)), None, "{callers}");
    }
    let full = RpcError::invalid_params("no").with_data(json!({"fullAccessRefusedBy": "h"}));
    assert_eq!(refused_start(&full), None);
}

#[test]
fn concurrent_launchers_keep_each_hosts_failure() {
    const HOSTS: usize = 16;
    let dir = tempfile::tempdir().unwrap();
    let dir = dir.path();
    let start = std::sync::Barrier::new(HOSTS);
    std::thread::scope(|threads| {
        for i in 0..HOSTS {
            let start = &start;
            threads.spawn(move || {
                start.wait();
                Failures::update(dir, |f| f.record(&format!("lane-{i}"), "copy failed", 1))
                    .unwrap();
            });
        }
    });
    let stored = Failures::parse(&std::fs::read(dir.join(FILE)).unwrap());
    for i in 0..HOSTS {
        assert!(stored.failure(&format!("lane-{i}"), 2).is_some());
    }
}

#[test]
fn the_file_keeps_at_most_max_hosts_and_drops_expired_ones() {
    let mut f = Failures::default();
    for i in 0..(MAX_HOSTS as u64 + 5) {
        f.record(&format!("h{i}"), "x", 1_000 + i);
    }
    assert_eq!(f.0.len(), MAX_HOSTS);
    assert!(f.failure("h0", 2_000).is_none(), "the oldest went first");
    f.record("late", "x", 10 * COOLDOWN_MS);
    assert_eq!(f.0.len(), 1, "expired entries pruned");
}

#[test]
fn a_listed_machine_the_pick_passes_over_says_why() {
    let now = 10 * COOLDOWN_MS;
    let mut f = Failures::default();
    f.record_refused("cmux23", "session_new.internal: boom", now - 60_000);
    let mut list = json!({"peers": [
        {"name": "cmux23", "connected": true, "via": "hub", "healthAt": now},
        {"name": "fs-agent-lane-25", "connected": true, "via": "hub", "healthAt": now},
        {"name": "old", "connected": true, "healthAt": now - STALE_MS - 1},
        {"name": "gone", "connected": false},
    ]});
    let found = listed_unplaceable(&list, now, &f);
    let names: Vec<&str> = found.iter().map(|(n, _)| n.as_str()).collect();
    assert_eq!(names, ["cmux23", "old"]);
    assert_eq!(mark_unplaceable(&mut list, now, &f), 2);
    let peers = list["peers"].as_array().unwrap();
    assert_eq!(peers.len(), 4, "the listing is never made shorter");
    assert!(peers[0][PASSED_OVER].as_str().unwrap().starts_with("start refused:"));
    assert!(peers[1].get(PASSED_OVER).is_none());
    assert!(peers[2][PASSED_OVER].as_str().unwrap().contains("5 min old"));
    assert_eq!(list["unplaceable"], 2);
}

/// 2026-12-16: a start asked for `gpt-6.2-sol` as a harness; the host refused it, and that took
/// the only lane host under its cap out of the pick for ten minutes. A refusal of the request
/// itself is the caller's mistake on any host, whatever the name and whether or not this machine
/// knows it.
#[test]
fn a_refusal_of_the_request_is_the_callers_not_the_hosts() {
    use crate::rpc::RpcError;
    let old_host = |text: String| {
        RpcError::invalid_params(text).with_data(json!({"reason": "session_new.invalid_params"}))
    };
    for name in ["gpt-6.2-sol", "gemini", "a\"b", "\u{7f}x\u{200b}"] {
        let text = format!("unknown harness {name:?}; families: claude, codex; profiles: claude");
        assert_eq!(refused_start(&old_host(text)), None, "{name:?}");
    }
    assert_eq!(refused_start(&old_host("unknown preset \"p\"; presets: none".into())), None);
    let remote_preset = "preset \"p\" carries harness args or a system prompt, which a remote-origin session never starts with (remote chains build their settings from scratch)";
    assert_eq!(refused_start(&old_host(remote_preset.into())), None);
    let args = "args: only Claude Code harnesses take preset args; this harness takes none";
    assert_eq!(refused_start(&old_host(args.into())), None);
    let named = RpcError::invalid_params("preset \"p\" carries harness args")
        .with_data(json!({"reason": crate::placement::reach::BAD_REQUEST}));
    assert_eq!(refused_start(&named), None);
    // The host's own trouble still counts.
    let folder = old_host("/home/cmux/chats is not a directory".into());
    assert!(refused_start(&folder).is_some());
    let unavailable = old_host("harness codex is unavailable: not signed in".into());
    assert!(refused_start(&unavailable).is_some());
}

/// A start the mesh hub failed before it passed it on (`teamWide`) or one still pending is
/// not the host's refusal: the host stays in the pick (2026-11-29, cmux23 for a 503).
#[test]
fn a_hub_outage_is_not_the_hosts_refusal() {
    use crate::rpc::RpcError;
    let hub = RpcError::new(-32000, "not started on cmux23")
        .with_data(json!({"reason": "mesh.unavailable", "teamWide": true, "retryable": true}));
    assert_eq!(refused_start(&hub), None);
    let pending = RpcError::new(-32000, "pending")
        .with_data(json!({"reason": "mesh.start_pending", "retryable": true}));
    assert_eq!(refused_start(&pending), None);
    // The hub passed it on and the machine refused: that still counts.
    let refused = RpcError::new(-32000, "cmux23 did not start it")
        .with_data(json!({"reason": "mesh.start_refused", "peer": "cmux23"}));
    assert!(refused_start(&refused).is_some());
}

/// A live hub-listed peer whose address-book heartbeat (`lastSeen`) is fresh and whose last health
/// ask did not fail must not stay stuck showing `unreachable: last health reading is 85 min old`
/// after `HubHealth::INTEREST_MS` expires, while offline, failed-health, direct-link, and
/// cooldown peers remain unreachable.
#[test]
fn a_live_hub_peer_with_fresh_heartbeat_is_not_unreachable_on_stale_health() {
    let now = 200 * 60_000;
    let stale_health = now - 85 * 60_000;
    let fresh_seen = now - 10_000;

    let live_hub = json!({
        "name": "hub-host-1",
        "connected": true,
        "via": "hub",
        "lastSeen": fresh_seen,
        "healthAt": stale_health,
    });
    assert_eq!(row_unreachable(&live_hub, now), None);

    // An explicit failed health ask after healthAt still marks the peer unreachable even with a
    // fresh heartbeat.
    let failed_hub = json!({
        "name": "hub-host-2",
        "connected": true,
        "via": "hub",
        "lastSeen": fresh_seen,
        "healthAt": stale_health,
        "healthFailedAt": now - 30_000,
    });
    let failed_why = row_unreachable(&failed_hub, now).expect("failed ask must be unreachable");
    assert!(failed_why.contains("failed 30s ago"), "{failed_why}");

    // A genuinely offline hub peer (stale lastSeen) stays unreachable.
    let offline_hub = json!({
        "name": "hub-host-3",
        "connected": true,
        "via": "hub",
        "lastSeen": now - STALE_MS - 1,
        "healthAt": stale_health,
    });
    let offline_why =
        row_unreachable(&offline_hub, now).expect("stale lastSeen must be unreachable");
    assert!(offline_why.contains("85 min old"), "{offline_why}");

    // Missing or zero lastSeen stays unreachable.
    let zero_seen = json!({
        "name": "hub-host-4",
        "connected": true,
        "via": "hub",
        "lastSeen": 0,
        "healthAt": stale_health,
    });
    assert!(row_unreachable(&zero_seen, now).is_some());

    // Direct links keep polling every minute, so a stale healthAt on a non-hub peer stays
    // unreachable even if lastSeen is fresh.
    let stale_direct = json!({
        "name": "direct-1",
        "connected": true,
        "lastSeen": fresh_seen,
        "healthAt": stale_health,
    });
    let direct_why = row_unreachable(&stale_direct, now).expect("direct stale health unreachable");
    assert!(direct_why.contains("85 min old"), "{direct_why}");

    // `mark_unplaceable` skips live hub peers awaiting refresh, while still marking failed,
    // offline, and cooled-down peers.
    let mut failures = Failures::default();
    failures.record("cooled-hub", "scp: Connection closed", now - 20_000);
    let mut list = json!({"peers": [
        live_hub,
        {
            "name": "cooled-hub",
            "connected": true,
            "via": "hub",
            "lastSeen": fresh_seen,
            "healthAt": stale_health,
        },
        failed_hub,
        offline_hub,
    ]});
    assert_eq!(mark_unplaceable(&mut list, now, &failures), 3);
    let peers = list["peers"].as_array().unwrap();
    assert!(peers[0].get(PASSED_OVER).is_none(), "live hub peer should not be passed over");
    assert!(peers[1][PASSED_OVER].as_str().unwrap().contains("scp: Connection closed"));
    assert!(peers[2][PASSED_OVER].as_str().unwrap().contains("failed 30s ago"));
    assert!(peers[3][PASSED_OVER].as_str().unwrap().contains("85 min old"));
}
