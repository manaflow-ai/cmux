//! `_acpmux/place_chat`: the reply `place_chat_decision` builds from the request params and
//! this host's budget, through `cmux_host_budget::place::decide`.

use super::place_chat_decision;
use cmux_host_budget::Level;
use cmux_host_budget::place::HereBudget;
use serde_json::{Value, json};

fn over() -> Option<HereBudget> {
    Some(HereBudget { level: Level::Warning, over: vec!["load1 9.0 >= 8 (8 cores)".into()] })
}

fn within() -> Option<HereBudget> {
    Some(HereBudget { level: Level::Normal, over: vec![] })
}

fn cloud(headroom: Value) -> Value {
    json!({"where": "auto", "targets": [{"place": "cloud", "headroom": headroom}]})
}

#[test]
fn place_chat_over_budget_spills_to_a_cloud_target_with_room() {
    let v = place_chat_decision(&cloud(json!("room")), over());
    assert_eq!(v["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(v["reason"]["code"], "over_budget");
    assert_eq!(v["reason"]["level"], "warning");
    assert_eq!(v["reason"]["over"], json!(["load1 9.0 >= 8 (8 cores)"]));
    assert_eq!(v["targets"], 1);
    let why = v["why"].as_str().unwrap();
    assert!(why.starts_with("this machine is over budget (Warning: load1 9.0"), "{why}");
}

#[test]
fn place_chat_without_targets_stays_here_and_says_none_is_available() {
    for params in [json!({"where": "auto", "targets": []}), json!({})] {
        let v = place_chat_decision(&params, over());
        assert_eq!(v["placement"], json!({"at": "here"}));
        assert_eq!(v["reason"]["code"], "no_room");
        assert_eq!(v["reason"]["places"], json!([]));
        assert_eq!(v["targets"], 0);
        let why = v["why"].as_str().unwrap();
        assert!(why.contains("no other machine is available"), "{why}");
    }
}

#[test]
fn place_chat_within_budget_stays_here() {
    let v = place_chat_decision(&cloud(json!("room")), within());
    assert_eq!(v["placement"], json!({"at": "here"}));
    assert_eq!(v["reason"], json!({"code": "within_budget", "level": "normal"}));
    assert_eq!(v["targets"], 1);
}

#[test]
fn place_chat_without_a_budget_reading_stays_here() {
    let v = place_chat_decision(&cloud(json!("room")), None);
    assert_eq!(v["placement"], json!({"at": "here"}));
    assert_eq!(v["reason"], json!({"code": "budget_unknown"}));
    assert_eq!(v["why"], "this machine's budget could not be read");
}

#[test]
fn place_chat_where_here_wins_over_the_budget() {
    let params = json!({"where": "here", "targets": [{"place": "cloud", "headroom": "room"}]});
    let v = place_chat_decision(&params, over());
    assert_eq!(v["placement"], json!({"at": "here"}));
    assert_eq!(v["reason"], json!({"code": "asked_here"}));
    let to = place_chat_decision(&json!({"where": "cloud"}), within());
    assert_eq!(to["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(to["reason"], json!({"code": "asked_there"}));
}

#[test]
fn place_chat_never_spills_to_a_target_whose_room_is_not_known() {
    for headroom in [json!("unknown"), json!("stale"), json!(null), json!({"full": ["mem 95%"]})] {
        let v = place_chat_decision(&cloud(headroom.clone()), over());
        assert_eq!(v["placement"], json!({"at": "here"}), "{headroom}");
        assert_eq!(v["reason"]["code"], "no_room", "{headroom}");
        assert_eq!(v["reason"]["places"][0]["place"], "cloud");
    }
    let v = place_chat_decision(&cloud(json!("bogus")), over());
    assert_eq!(v["reason"]["places"][0]["headroom"], "unknown");
    assert!(v["why"].as_str().unwrap().contains("cloud room unknown"));
}

#[test]
fn place_chat_auto_keeps_targets_without_the_legacy_labs_flag() {
    let gated = super::auto_targets_gated(&cloud(json!("room")), false);
    assert_eq!(gated, cloud(json!("room")));
    let v = place_chat_decision(&gated, over());
    assert_eq!(v["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(v["targets"], 1);
    let named = json!({"where": "cloud", "targets": [{"place": "cloud", "headroom": "room"}]});
    assert_eq!(super::auto_targets_gated(&named, false), named);
}

#[test]
fn place_chat_with_auto_cloud_off_has_no_fork() {
    let params = json!({"where": "auto", "parent": {"machine": "vm_a", "fork": true}, "key": "s1"});
    let v = super::with_fork(place_chat_decision(&params, within()), &params, false);
    assert!(v.get("fork").is_none(), "{v}");
}

#[test]
fn place_chat_with_auto_cloud_on_forks_the_parent_and_keeps_the_warm_placement() {
    let params = json!({"where": "auto", "targets": [{"place": "cloud", "headroom": "room"}],
        "parent": {"machine": "vm_a", "fork": true}, "key": "s1"});
    let v = super::with_fork(place_chat_decision(&params, over()), &params, true);
    assert_eq!(v["fork"], json!({"at": "fork", "machine": "vm_a", "clientKey": "autocloud-s1"}));
    assert_eq!(v["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(v["fallback"]["placement"], v["placement"]);
    assert_eq!(v["fallback"]["line"], crate::fork_fallback::COLD_LINE);
    let local = json!({"where": "auto", "key": "s1"});
    let v = super::with_fork(place_chat_decision(&local, within()), &local, true);
    assert_eq!(v["fork"]["at"], "warm");
}

fn write_repo_setup(dir: &std::path::Path, body: &str) {
    let cmux = dir.join(".cmux");
    std::fs::create_dir_all(&cmux).unwrap();
    std::fs::write(cmux.join("setup.json"), body).unwrap();
}

fn healthy_peer(name: &str, live_sessions: u64) -> Value {
    json!({
        "name": name,
        "connected": true,
        "state": "connected",
        "liveSessions": live_sessions,
        "health": {
            "cpus": 16,
            "load": [1.0, 1.0, 1.0],
            "liveSessions": live_sessions,
            "pressure": {"ok": true, "over": [], "cores": 16}
        }
    })
}

#[test]
fn place_chat_without_repo_manifest_falls_back_to_default() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });
    let v = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(v["placement"], json!({"at": "here"}));
    assert_eq!(v["reason"], json!({"code": "within_budget", "level": "normal"}));
    assert_eq!(v["targets"], 1);
}

#[test]
fn place_chat_malformed_repo_manifest_fails_open_to_default() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(repo.path(), "{not valid json");
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });
    let v = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(v["placement"], json!({"at": "here"}));
    assert_eq!(v["reason"], json!({"code": "within_budget", "level": "normal"}));
}

#[test]
fn place_chat_prefer_remote_routes_to_healthy_peer_when_local_is_idle_or_unknown() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(
        repo.path(),
        r#"{"schema":"cmux.setup/v1","version":1,"steps":[],"placement":{"prefer":"remote"}}"#,
    );
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });
    for local_budget in [within(), None] {
        let v = super::place_chat_decision_with_peers(
            &params,
            local_budget,
            &[healthy_peer("devbox-2", 1)],
            None,
        );
        assert_eq!(v["placement"], json!({"at": "there", "place": "devbox-2"}));
        assert_eq!(v["reason"], json!({"code": "repo_manifest", "prefer": "remote"}));
        assert_eq!(v["targets"], 2);
        let why = v["why"].as_str().unwrap();
        assert!(why.contains(".cmux/setup.json") && why.contains("devbox-2"), "{why}");
    }

    // With no connected peer, `prefer: "remote"` still uses a healthy Cloud target.
    let cloud_only = super::place_chat_decision_with_peers(&params, within(), &[], None);
    assert_eq!(cloud_only["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(cloud_only["reason"], json!({"code": "repo_manifest", "prefer": "remote"}));
}

#[test]
fn place_chat_prefer_remote_with_no_healthy_peer_falls_back_cleanly() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(repo.path(), r#"{"placement":{"prefer":"remote"}}"#);
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": []
    });
    let unhealthy_peers = vec![
        json!({"name": "offline", "connected": false, "state": "offline", "health": {"pressure": {"ok": true}}}),
        json!({"name": "degraded", "connected": true, "state": "degraded", "health": {"pressure": {"ok": true}}}),
        json!({"name": "busy", "connected": true, "state": "connected", "health": {"pressure": {"ok": false, "over": ["load"]}}}),
        json!({"name": "outdated", "connected": true, "state": "connected", "outdated": true, "health": {"pressure": {"ok": true}}}),
        json!({"name": "hub-only", "connected": true, "state": "connected", "via": "hub", "health": {"pressure": {"ok": true}}}),
        json!({"name": "cloud-vm", "connected": true, "state": "connected", "leased": true, "health": {"pressure": {"ok": true}}}),
        json!({"name": "no-health", "connected": true, "state": "connected", "health": null}),
    ];

    let idle = super::place_chat_decision_with_peers(&params, within(), &unhealthy_peers, None);
    assert_eq!(idle["placement"], json!({"at": "here"}));
    assert_eq!(idle["reason"], json!({"code": "within_budget", "level": "normal"}));

    let busy = super::place_chat_decision_with_peers(&params, over(), &unhealthy_peers, None);
    assert_eq!(busy["placement"], json!({"at": "here"}));
    assert_eq!(busy["reason"]["code"], "no_room");
}

#[test]
fn place_chat_prefer_devbox_and_cloud_distinguish_target_kinds() {
    let devbox_repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(devbox_repo.path().join(".git")).unwrap();
    write_repo_setup(devbox_repo.path(), r#"{"placement":{"prefer":"devbox"}}"#);
    let devbox_params = json!({
        "where": "auto",
        "cwd": devbox_repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });

    // With a healthy devbox peer, `prefer: "devbox"` chooses the devbox over Cloud.
    let with_peer = super::place_chat_decision_with_peers(
        &devbox_params,
        within(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(with_peer["placement"], json!({"at": "there", "place": "devbox-2"}));
    assert_eq!(with_peer["reason"], json!({"code": "repo_manifest", "prefer": "devbox"}));

    // Without a devbox peer (and without localGitFetchRestricted), falls back to default when idle.
    let no_peer = super::place_chat_decision_with_peers(&devbox_params, within(), &[], None);
    assert_eq!(no_peer["placement"], json!({"at": "here"}));
    assert_eq!(no_peer["reason"], json!({"code": "within_budget", "level": "normal"}));

    // `prefer: "cloud"` chooses Cloud even when a healthy devbox peer is connected.
    let cloud_repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(cloud_repo.path().join(".git")).unwrap();
    write_repo_setup(cloud_repo.path(), r#"{"placement":{"prefer":"cloud"}}"#);
    let cloud_params = json!({
        "where": "auto",
        "cwd": cloud_repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });
    let picked_cloud = super::place_chat_decision_with_peers(
        &cloud_params,
        within(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(picked_cloud["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(picked_cloud["reason"], json!({"code": "repo_manifest", "prefer": "cloud"}));
}

#[test]
fn place_chat_local_git_fetch_restricted_steers_off_local() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(repo.path(), r#"{"placement":{"localGitFetchRestricted":true}}"#);
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });

    // Prefers a connected healthy devbox first.
    let peer = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[healthy_peer("devbox-2", 2)],
        None,
    );
    assert_eq!(peer["placement"], json!({"at": "there", "place": "devbox-2"}));
    assert_eq!(peer["reason"], json!({"code": "repo_manifest", "localGitFetchRestricted": true}));
    assert!(peer["why"].as_str().unwrap().contains("local git fetch"));

    // Falls back to Cloud when no devbox peer is connected.
    let cloud_pick = super::place_chat_decision_with_peers(&params, within(), &[], None);
    assert_eq!(cloud_pick["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(
        cloud_pick["reason"],
        json!({"code": "repo_manifest", "localGitFetchRestricted": true})
    );

    // Combined `prefer: "devbox"` + `localGitFetchRestricted: true` falls back to Cloud if no devbox.
    write_repo_setup(
        repo.path(),
        r#"{"placement":{"prefer":"devbox","localGitFetchRestricted":true}}"#,
    );
    let combined_cloud = super::place_chat_decision_with_peers(&params, within(), &[], None);
    assert_eq!(combined_cloud["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(
        combined_cloud["reason"],
        json!({"code": "repo_manifest", "prefer": "devbox", "localGitFetchRestricted": true})
    );
    let why = combined_cloud["why"].as_str().unwrap();
    assert!(why.contains("local git fetch") && why.contains("cloud"), "{why}");
}

#[test]
fn place_chat_prefer_local_keeps_chat_here_even_over_budget() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(repo.path(), r#"{"placement":{"prefer":"local"}}"#);
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });
    let v = super::place_chat_decision_with_peers(
        &params,
        over(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(v["placement"], json!({"at": "here"}));
    assert_eq!(v["reason"], json!({"code": "repo_manifest", "prefer": "local"}));
    assert_eq!(v["why"], "repo .cmux/setup.json prefers local");
}

#[test]
fn place_chat_explicit_where_overrides_repo_manifest() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(
        repo.path(),
        r#"{"placement":{"prefer":"remote","localGitFetchRestricted":true}}"#,
    );

    let here_params = json!({
        "where": "here",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });
    let here_v = super::place_chat_decision_with_peers(
        &here_params,
        within(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(here_v["placement"], json!({"at": "here"}));
    assert_eq!(here_v["reason"], json!({"code": "asked_here"}));

    let cloud_params = json!({
        "where": "cloud",
        "cwd": repo.path().to_str().unwrap()
    });
    let cloud_v = super::place_chat_decision_with_peers(
        &cloud_params,
        within(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(cloud_v["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(cloud_v["reason"], json!({"code": "asked_there"}));
}

#[test]
fn place_chat_walks_up_from_subdir_to_repo_root() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(
        repo.path(),
        r#"{"schema":"cmux.setup/v1","version":1,"steps":[],"placement":{"prefer":"devbox","localGitFetchRestricted":true}}"#,
    );
    let nested = repo.path().join("cmux-tui").join("crates").join("acpmux");
    std::fs::create_dir_all(&nested).unwrap();

    let params = json!({
        "where": "auto",
        "cwd": nested.to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });
    let v = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(v["placement"], json!({"at": "there", "place": "devbox-2"}));
    assert_eq!(
        v["reason"],
        json!({"code": "repo_manifest", "prefer": "devbox", "localGitFetchRestricted": true})
    );
}

#[test]
fn place_chat_ranks_healthy_peers_and_respects_caller_headroom_and_registry_holds() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(repo.path(), r#"{"placement":{"prefer":"devbox"}}"#);
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": []
    });
    let peers =
        vec![healthy_peer("devbox-3", 4), healthy_peer("devbox-2", 1), healthy_peer("devbox-1", 1)];

    // Without default_machine, fewest live sessions then alphabetical name wins.
    let least_busy = super::place_chat_decision_with_peers(&params, within(), &peers, None);
    assert_eq!(least_busy["placement"], json!({"at": "there", "place": "devbox-1"}));

    // Configured default_machine takes priority among healthy peers.
    let with_default =
        super::place_chat_decision_with_peers(&params, within(), &peers, Some("devbox-3"));
    assert_eq!(with_default["placement"], json!({"at": "there", "place": "devbox-3"}));

    // Caller marking devbox-2 as stale prevents peer row from overriding that headroom.
    let stale_caller = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "devbox-2", "headroom": "stale"}]
    });
    let v = super::place_chat_decision_with_peers(
        &stale_caller,
        within(),
        &[healthy_peer("devbox-2", 0)],
        None,
    );
    assert_eq!(v["placement"], json!({"at": "here"}));
    assert_eq!(v["reason"], json!({"code": "within_budget", "level": "normal"}));

    // Registry-held peer is skipped.
    let hint = crate::placement::repo_manifest::RepoPlacementHint {
        prefer: Some(crate::placement::repo_manifest::PlacementPreference::Devbox),
        local_git_fetch_restricted: false,
        ..Default::default()
    };
    let registry = json!({
        "machines": {
            "devbox-2": {"hold": "maintenance"}
        }
    });
    let held = super::place_chat_decision_with_hint(
        &params,
        within(),
        &[healthy_peer("devbox-2", 0), healthy_peer("devbox-3", 2)],
        Some("devbox-2"),
        Some(&hint),
        Some(&registry),
    );
    assert_eq!(held["placement"], json!({"at": "there", "place": "devbox-3"}));
}

#[test]
fn place_chat_ignores_peers_with_expired_or_failed_health_readings() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(repo.path(), r#"{"placement":{"prefer":"devbox"}}"#);
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": []
    });
    let now_ms = crate::store::now_ms();
    let stale_ms = now_ms.saturating_sub(crate::placement::reach::STALE_MS + 60_000);
    let fresh_ms = now_ms.saturating_sub(10_000);

    let stale_peer = json!({
        "name": "devbox-stale",
        "connected": true,
        "state": "connected",
        "healthAt": stale_ms,
        "health": {"pressure": {"ok": true, "over": [], "cores": 16}}
    });
    let failed_peer = json!({
        "name": "devbox-failed",
        "connected": true,
        "state": "connected",
        "healthAt": fresh_ms,
        "healthFailedAt": now_ms,
        "health": {"pressure": {"ok": true, "over": [], "cores": 16}}
    });
    let fresh_peer = json!({
        "name": "devbox-fresh",
        "connected": true,
        "state": "connected",
        "healthAt": fresh_ms,
        "health": {"pressure": {"ok": true, "over": [], "cores": 16}}
    });

    // Only stale/failed peers -> falls back cleanly to local budget decision.
    let no_fresh = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[stale_peer.clone(), failed_peer.clone()],
        Some("devbox-stale"),
    );
    assert_eq!(no_fresh["placement"], json!({"at": "here"}));
    assert_eq!(no_fresh["reason"], json!({"code": "within_budget", "level": "normal"}));

    // Fresh peer is picked over stale/failed peers even if stale peer is default_machine.
    let picked = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[stale_peer, failed_peer, fresh_peer],
        Some("devbox-stale"),
    );
    assert_eq!(picked["placement"], json!({"at": "there", "place": "devbox-fresh"}));
    assert_eq!(
        picked["reason"],
        json!({
            "code": "default_machine_offline_failover",
            "defaultMachine": "devbox-stale",
            "prefer": "devbox"
        })
    );
}

#[test]
fn place_chat_default_machine_and_fallback_machines_failover_in_order() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(
        repo.path(),
        r#"{
            "schema": "cmux.setup/v1",
            "version": 1,
            "steps": [],
            "placement": {
                "prefer": "devbox",
                "defaultMachine": "devbox1",
                "fallbackMachines": ["devbox2", "devbox3"]
            }
        }"#,
    );
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": []
    });

    let all_up = vec![
        healthy_peer("devbox1", 5),
        healthy_peer("devbox2", 0),
        healthy_peer("devbox3", 0),
        healthy_peer("devbox4", 0),
    ];
    let primary =
        super::place_chat_decision_with_peers(&params, within(), &all_up, Some("devbox4"));
    assert_eq!(primary["placement"], json!({"at": "there", "place": "devbox1"}));
    assert_eq!(
        primary["reason"],
        json!({"code": "repo_manifest", "prefer": "devbox", "defaultMachine": "devbox1"})
    );

    let devbox1_offline = json!({
        "name": "devbox1",
        "connected": false,
        "state": "offline",
        "health": {"pressure": {"ok": true}}
    });
    let first_fallback = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[
            devbox1_offline.clone(),
            healthy_peer("devbox2", 4),
            healthy_peer("devbox3", 0),
            healthy_peer("devbox4", 0),
        ],
        None,
    );
    assert_eq!(first_fallback["placement"], json!({"at": "there", "place": "devbox2"}));
    assert_eq!(
        first_fallback["reason"],
        json!({
            "code": "default_machine_offline_failover",
            "defaultMachine": "devbox1",
            "fromFallbackMachines": true,
            "prefer": "devbox"
        })
    );
    let why = first_fallback["why"].as_str().unwrap();
    assert!(
        why.contains("devbox1") && why.contains("fallbackMachines") && why.contains("devbox2"),
        "{why}"
    );

    let devbox2_overloaded = json!({
        "name": "devbox2",
        "connected": true,
        "state": "connected",
        "health": {"pressure": {"ok": false, "over": ["load"]}}
    });
    let second_fallback = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[
            devbox1_offline.clone(),
            devbox2_overloaded.clone(),
            healthy_peer("devbox3", 3),
            healthy_peer("devbox4", 0),
        ],
        None,
    );
    assert_eq!(second_fallback["placement"], json!({"at": "there", "place": "devbox3"}));
    assert_eq!(
        second_fallback["reason"],
        json!({
            "code": "default_machine_offline_failover",
            "defaultMachine": "devbox1",
            "fromFallbackMachines": true,
            "prefer": "devbox"
        })
    );

    let devbox3_degraded = json!({
        "name": "devbox3",
        "connected": true,
        "state": "degraded",
        "health": {"pressure": {"ok": true}}
    });
    let other_peer = super::place_chat_decision_with_peers(
        &params,
        within(),
        &[devbox1_offline, devbox2_overloaded, devbox3_degraded, healthy_peer("devbox4", 1)],
        None,
    );
    assert_eq!(other_peer["placement"], json!({"at": "there", "place": "devbox4"}));
    assert_eq!(
        other_peer["reason"],
        json!({
            "code": "default_machine_offline_failover",
            "defaultMachine": "devbox1",
            "prefer": "devbox"
        })
    );
    assert!(other_peer["reason"].get("fromFallbackMachines").is_none());

    let caller_stale = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "devbox1", "headroom": "stale"}]
    });
    let via_caller_stale = super::place_chat_decision_with_peers(
        &caller_stale,
        within(),
        &[healthy_peer("devbox1", 0), healthy_peer("devbox2", 2)],
        None,
    );
    assert_eq!(via_caller_stale["placement"], json!({"at": "there", "place": "devbox2"}));
    assert_eq!(via_caller_stale["reason"]["code"], "default_machine_offline_failover");
    assert_eq!(via_caller_stale["reason"]["fromFallbackMachines"], true);
}

#[test]
fn place_chat_fallback_machines_can_failover_to_cloud_entry() {
    let repo = tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    write_repo_setup(
        repo.path(),
        r#"{"placement":{"prefer":"devbox","defaultMachine":"devbox1","fallbackMachines":["devbox2","cloud"]}}"#,
    );
    let params = json!({
        "where": "auto",
        "cwd": repo.path().to_str().unwrap(),
        "targets": [{"place": "cloud", "headroom": "room"}]
    });
    let v = super::place_chat_decision_with_peers(&params, within(), &[], None);
    assert_eq!(v["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(
        v["reason"],
        json!({
            "code": "default_machine_offline_failover",
            "defaultMachine": "devbox1",
            "fromFallbackMachines": true,
            "prefer": "devbox"
        })
    );
}

#[test]
fn place_chat_local_builds_blocked_steers_idle_host_to_healthy_peer_or_cloud() {
    use crate::placement::repo_manifest::{
        LocalBuildGuard, PlacementPreference, RepoPlacementHint,
    };

    let guard_env = LocalBuildGuard::blocked("env", Some("CMUX_LOCAL_BUILD_GUARD_ACTIVE=1".into()));
    let guard_caps = LocalBuildGuard::blocked(
        "host_capabilities",
        Some("devbox0: interactive personal workstation".into()),
    );

    let params = json!({"where": "auto", "targets": [{"place": "cloud", "headroom": "room"}]});
    let steered = super::place_chat_decision_with_context(
        &params,
        within(),
        &[healthy_peer("devbox2", 2), healthy_peer("devbox1", 0)],
        None,
        None,
        None,
        &guard_env,
    );
    assert_eq!(steered["placement"], json!({"at": "there", "place": "devbox1"}));
    assert_eq!(
        steered["reason"],
        json!({
            "code": "local_builds_blocked",
            "source": "env",
            "detail": "CMUX_LOCAL_BUILD_GUARD_ACTIVE=1"
        })
    );
    assert!(steered["why"].as_str().unwrap().contains("local builds are blocked"));

    let steered_cloud = super::place_chat_decision_with_context(
        &params,
        within(),
        &[],
        None,
        None,
        None,
        &guard_caps,
    );
    assert_eq!(steered_cloud["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(
        steered_cloud["reason"],
        json!({
            "code": "local_builds_blocked",
            "source": "host_capabilities",
            "detail": "devbox0: interactive personal workstation"
        })
    );

    let devbox_hint =
        RepoPlacementHint { prefer: Some(PlacementPreference::Devbox), ..Default::default() };
    let rescued_cloud = super::place_chat_decision_with_context(
        &params,
        within(),
        &[],
        None,
        Some(&devbox_hint),
        None,
        &guard_env,
    );
    assert_eq!(rescued_cloud["placement"], json!({"at": "there", "place": "cloud"}));
    assert_eq!(
        rescued_cloud["reason"],
        json!({
            "code": "local_builds_blocked",
            "source": "env",
            "detail": "CMUX_LOCAL_BUILD_GUARD_ACTIVE=1",
            "prefer": "devbox"
        })
    );

    let failover_hint = RepoPlacementHint {
        prefer: Some(PlacementPreference::Devbox),
        default_machine: Some("devbox1".into()),
        fallback_machines: vec!["devbox2".into()],
        ..Default::default()
    };
    let failover = super::place_chat_decision_with_context(
        &params,
        within(),
        &[healthy_peer("devbox2", 1), healthy_peer("devbox3", 0)],
        None,
        Some(&failover_hint),
        None,
        &guard_caps,
    );
    assert_eq!(failover["placement"], json!({"at": "there", "place": "devbox2"}));
    assert_eq!(
        failover["reason"],
        json!({
            "code": "default_machine_offline_failover",
            "defaultMachine": "devbox1",
            "fromFallbackMachines": true,
            "prefer": "devbox",
            "localBuildsBlocked": true,
            "source": "host_capabilities",
            "detail": "devbox0: interactive personal workstation"
        })
    );

    let local_hint =
        RepoPlacementHint { prefer: Some(PlacementPreference::Local), ..Default::default() };
    let stayed_local = super::place_chat_decision_with_context(
        &params,
        within(),
        &[healthy_peer("devbox1", 0)],
        None,
        Some(&local_hint),
        None,
        &guard_env,
    );
    assert_eq!(stayed_local["placement"], json!({"at": "here"}));
    assert_eq!(stayed_local["reason"], json!({"code": "repo_manifest", "prefer": "local"}));

    let explicit_here =
        json!({"where": "here", "targets": [{"place": "cloud", "headroom": "room"}]});
    let asked_here = super::place_chat_decision_with_context(
        &explicit_here,
        within(),
        &[healthy_peer("devbox1", 0)],
        None,
        None,
        None,
        &guard_env,
    );
    assert_eq!(asked_here["placement"], json!({"at": "here"}));
    assert_eq!(asked_here["reason"], json!({"code": "asked_here"}));

    let no_targets = json!({"where": "auto", "targets": []});
    let fallback_here = super::place_chat_decision_with_context(
        &no_targets,
        within(),
        &[],
        None,
        None,
        None,
        &guard_env,
    );
    assert_eq!(fallback_here["placement"], json!({"at": "here"}));
    assert_eq!(
        fallback_here["reason"],
        json!({"code": "within_budget", "level": "normal", "localBuildsBlocked": true})
    );
}
