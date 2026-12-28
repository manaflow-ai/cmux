use super::*;
use crate::cli::list_read::Via;
use crate::cli::run::ls::{self, LsArgs};
use crate::test_support::list_daemon::{Serves, insert, meta, seed_down_peer, serve};
use clap::Parser;
use serde_json::json;

#[derive(Parser)]
struct LsCli {
    #[command(flatten)]
    args: LsArgs,
}

fn parse_ls(argv: &[&str]) -> LsArgs {
    let mut full = vec!["ls"];
    full.extend_from_slice(argv);
    LsCli::try_parse_from(full).unwrap().args
}

fn caller_method_count(client_name: &str, method: &str) -> u64 {
    let report = crate::caller_stats::global().report(&json!({"sinceSecs": 600, "top": 512}));
    let Some(callers) = report.get("callers").and_then(Value::as_array) else {
        return 0;
    };
    callers
        .iter()
        .filter(|c| c.get("client").and_then(Value::as_str) == Some(client_name))
        .flat_map(|c| c.get("methods").and_then(Value::as_array).into_iter().flatten())
        .filter(|m| m.get("method").and_then(Value::as_str) == Some(method))
        .filter_map(|m| m.get("requests").and_then(Value::as_u64))
        .sum()
}

fn caller_bytes_out(client_name: &str) -> u64 {
    let report = crate::caller_stats::global().report(&json!({"sinceSecs": 600, "top": 512}));
    let Some(callers) = report.get("callers").and_then(Value::as_array) else {
        return 0;
    };
    callers
        .iter()
        .filter(|c| c.get("client").and_then(Value::as_str) == Some(client_name))
        .filter_map(|c| c.get("replyBytes").and_then(Value::as_u64))
        .sum()
}

#[tokio::test]
async fn warm_follow_cache_avoids_full_sessions_pages_and_tracks_updates_and_removals() {
    let now = crate::store::now_ms();
    let daemon = serve(Serves::NoV2, |hub| {
        for i in 0..12 {
            let status = if i < 4 { "idle" } else { "closed" };
            insert(
                hub,
                meta(
                    &format!("chat-{i:02}"),
                    &format!("session-{i:02}"),
                    status,
                    now - (i * 1000),
                    json!({}),
                )
                .unwrap(),
            );
        }
        seed_down_peer(
            hub,
            "far-box",
            vec![json!({
                "sessionId": "far-1",
                "name": "far-box/remote-1",
                "status": "idle",
                "updatedAt": now - 500,
                "peer": "far-box",
            })],
        );
        12
    })
    .await
    .unwrap();

    let cache = tempfile::tempdir().unwrap();
    let cold_tag = format!("ls-follow-cold-{}", uuid::Uuid::now_v7());
    let client = Client::connect_named(&daemon.path, &cold_tag).await.unwrap();
    assert_eq!(client.v2_surface_advertised("list"), Some(false));

    // Cold read seeds the cache on disk with 0600 permissions.
    let cold = try_read_in(&client, cache.path(), None, false, |_| Step::Keep)
        .await
        .unwrap()
        .expect("cold follow cache should succeed");
    assert_eq!(cold.rows.len(), 13);
    let socket_str = client.socket().to_string_lossy().into_owned();
    let file = cache_file(cache.path(), &socket_str);
    assert!(file.is_file(), "cache file should be created at {}", file.display());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    }

    // Mutate one chat and add a new chat; warm follow picks up only the deltas.
    daemon.hub.own_row_changed_for_test("chat-02", "renamed");
    insert(&daemon.hub, meta("chat-99", "session-99", "idle", now + 5000, json!({})).unwrap());
    daemon.hub.row_changed_for_test("chat-99", "created");

    let warm_tag = format!("ls-follow-warm-{}", uuid::Uuid::now_v7());
    let client2 = Client::connect_named(&daemon.path, &warm_tag).await.unwrap();
    let warm = try_read_in(&client2, cache.path(), None, false, |_| Step::Keep)
        .await
        .unwrap()
        .expect("warm follow cache should succeed");

    assert_eq!(
        caller_method_count(&warm_tag, "_acpmux/sessions"),
        0,
        "warm follow read with usage=false must issue zero _acpmux/sessions requests"
    );
    assert_eq!(caller_method_count(&warm_tag, "_acpmux/watch"), 1);
    assert!(
        caller_bytes_out(&warm_tag) < caller_bytes_out(&cold_tag),
        "warm follow delta ({}) should transfer fewer bytes than cold seed ({})",
        caller_bytes_out(&warm_tag),
        caller_bytes_out(&cold_tag),
    );
    assert_eq!(warm.rows.len(), 14);
    assert_eq!(warm.rows[0]["sessionId"], "chat-99");

    // Purge a session: warm follow applies `gone` and removes it from the cached map.
    daemon.hub.row_changed_for_test("chat-00", "purged");
    let purge_tag = format!("ls-follow-purge-{}", uuid::Uuid::now_v7());
    let client3 = Client::connect_named(&daemon.path, &purge_tag).await.unwrap();
    let after_purge = try_read_in(&client3, cache.path(), None, false, |_| Step::Keep)
        .await
        .unwrap()
        .expect("warm follow after purge should succeed");
    assert_eq!(after_purge.rows.len(), 13);
    assert!(after_purge.rows.iter().all(|r| r["sessionId"] != "chat-00"));
}

#[tokio::test]
async fn corrupt_cache_and_stale_epoch_recover_cleanly() {
    let now = crate::store::now_ms();
    let daemon = serve(Serves::NoV2, |hub| {
        insert(hub, meta("chat-a", "alpha", "idle", now, json!({})).unwrap());
        1
    })
    .await
    .unwrap();

    let cache = tempfile::tempdir().unwrap();
    let client = Client::connect(&daemon.path).await.unwrap();
    let socket_str = client.socket().to_string_lossy().into_owned();
    let file = cache_file(cache.path(), &socket_str);

    // 1. Corrupt bytes on disk -> re-seeds cleanly (also exercises usage=true trigger).
    std::fs::write(&file, b"not valid json").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let got = try_read_in(&client, cache.path(), None, true, |_| Step::Keep)
        .await
        .unwrap()
        .expect("corrupt cache should recover");
    assert_eq!(got.rows.len(), 1);
    assert_eq!(got.rows[0]["sessionId"], "chat-a");

    // 2. Stale listEpoch -> daemon responds reset -> re-seeds cleanly.
    let stale = json!({
        "version": 1,
        "socket": socket_str,
        "listEpoch": "stale-epoch-from-previous-run",
        "listSeq": 42,
        "rows": [{"sessionId": "ghost", "name": "ghost", "status": "idle", "updatedAt": now}]
    });
    std::fs::write(&file, serde_json::to_vec(&stale).unwrap()).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let client2 = Client::connect(&daemon.path).await.unwrap();
    let got2 = try_read_in(&client2, cache.path(), None, false, |_| Step::Keep)
        .await
        .unwrap()
        .expect("stale epoch should reset and recover");
    assert_eq!(got2.rows.len(), 1);
    assert_eq!(got2.rows[0]["sessionId"], "chat-a");
}

#[tokio::test]
async fn v2_list_off_skips_status_and_peers_probes_on_json_ls() {
    let now = crate::store::now_ms();
    let daemon = serve(Serves::NoV2, |hub| {
        insert(hub, meta("chat-1", "one", "idle", now, json!({})).unwrap());
        insert(hub, meta("chat-2", "two", "closed", now - 1000, json!({})).unwrap());
        2
    })
    .await
    .unwrap();

    let open_tag = format!("ls-v2-open-{}", uuid::Uuid::now_v7());
    let open_client = Client::connect_named(&daemon.path, &open_tag).await.unwrap();
    assert_eq!(open_client.v2_surface_advertised("list"), Some(false));
    assert!(
        Via::List(daemon.path.clone())
            .open_scoped(&open_client, None, false)
            .await
            .unwrap()
            .is_none(),
        "open_scoped must short-circuit to None when v2 list surface is off"
    );
    assert_eq!(
        caller_method_count(&open_tag, "_acpmux/peers"),
        0,
        "v2_list_off open_scoped must skip _acpmux/peers hub probe"
    );

    let tag = format!("ls-v2-off-{}", uuid::Uuid::now_v7());
    let client = Client::connect_named(&daemon.path, &tag).await.unwrap();
    let out =
        ls::output(parse_ls(&["--machine", "local"]), true, &client, Via::V1, now).await.unwrap();
    let parsed: Value = serde_json::from_str(&out).unwrap();
    assert_eq!(parsed["sessions"].as_array().unwrap().len(), 2);

    let all_tag = format!("ls-v2-off-all-{}", uuid::Uuid::now_v7());
    let all_client = Client::connect_named(&daemon.path, &all_tag).await.unwrap();
    let out_all = ls::output(parse_ls(&[]), true, &all_client, Via::V1, now).await.unwrap();
    let parsed_all: Value = serde_json::from_str(&out_all).unwrap();
    assert_eq!(parsed_all["sessions"].as_array().unwrap().len(), 2);
    assert_eq!(
        caller_method_count(&all_tag, "_acpmux/status"),
        0,
        "v2_list_off must skip _acpmux/status probe even on unscoped --json ls"
    );
}
