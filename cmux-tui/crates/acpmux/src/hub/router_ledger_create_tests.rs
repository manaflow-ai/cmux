//! RFD 0220 B6 part 3: the router's workaround ledger, through the daemon's own create path
//! (`Hub::admit_new`), not the classifier alone. A pinned create on a host past its cap and an
//! unrouted create each write exactly one line; a routed create writes none.
//!
//! The lane cap comes from `FLEET_REGISTRY`/`FLEET_ORIGIN` and the ledger from `ACPMUX_HOME`,
//! all process-wide, so the body runs in a process of its own
//! (`lost_home_race_tests::isolated`).

use crate::router_ledger::{self, Route};
use serde_json::{Value, json};
use std::path::Path;

/// One `session/new`'s ask as `server/requests.rs` `routed_ask` makes it for an agent launcher
/// (`createdBy` names its session), with `route` as placement decided it.
fn ask<'a>(who: &'a str, route: Route, session: &'a str) -> super::admission::Ask<'a> {
    super::admission::Ask {
        force: false,
        can_force: false,
        person: false,
        name: Some(format!("ledger-{}", route.as_str())),
        who,
        local: true,
        peers: true,
        // Nothing may move it to a peer or wait for a machine: what it does is the ledger's alone.
        redirect: false,
        auto: false,
        waiting: None,
        harness: None,
        caller: Some(session),
        route: Some(route),
        route_why: None,
        origin: "local",
        created_by: Some(json!({"kind": "agent", "session": session})),
    }
}

/// The ledger's lines up to the `sentinel` written after the creates: the writer is one FIFO
/// thread, so once the sentinel is on disk every line a create queued before it is too, and a
/// create that wrote nothing is proven to have written nothing.
fn lines_before_sentinel(path: &Path) -> Vec<Value> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    loop {
        let lines = router_ledger::read(path, 0);
        if let Some(at) = lines.iter().position(|l| l["bypass"] == "sentinel") {
            return lines[..at].to_vec();
        }
        assert!(
            std::time::Instant::now() < deadline,
            "no sentinel in {}: {lines:?}",
            path.display()
        );
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

#[test]
fn a_pinned_over_cap_and_an_unrouted_create_each_write_one_line_and_a_routed_one_none() {
    crate::lost_home_race_tests::isolated(
        module_path!(),
        "a_pinned_over_cap_and_an_unrouted_create_each_write_one_line_and_a_routed_one_none",
        |home| {
            // This host is registry machine `ledger-test`, capped at 0: every create is past it.
            let registry = home.join("fleet-registry.json");
            let doc = json!({"machines": {"ledger-test": {"lanes": {"max_lanes": 0}}}});
            std::fs::write(&registry, doc.to_string()).unwrap();
            // SAFETY: this process runs this one test, before any thread that reads them.
            unsafe {
                std::env::set_var("FLEET_REGISTRY", &registry);
                std::env::set_var("FLEET_ORIGIN", "ledger-test");
                std::env::remove_var(super::admission::SATURATED_HOLD_ENV);
            }
            let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            rt.block_on(async {
                let mut cfg: crate::config::Config = serde_json::from_value(json!({})).unwrap();
                cfg.store.mode = crate::config::StoreMode::Memory;
                let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
                let hub = super::Hub::new(cfg, store);
                for (who, route, session) in [
                    ("session pinner", Route::Pinned, "pinner"),
                    ("session routed", Route::Auto, "routed"),
                    ("Local connection 3", Route::Unrouted, "bare"),
                ] {
                    let admitted = hub.admit_new(ask(who, route, session)).await;
                    let admitted = admitted.unwrap_or_else(|e| panic!("{who}: refused: {e:?}"));
                    assert!(admitted.warning.is_some(), "{who}: past the cap, warned");
                    drop(admitted);
                }
                hub.shutdown_all().await;
            });
            router_ledger::record(&router_ledger::Bypass {
                kind: "sentinel",
                route: Route::Unrouted,
                who: "test",
                caller: None,
                origin: "test",
                created_by: None,
                name: None,
                live: 0,
                max: None,
                why: None,
            });
            let lines = lines_before_sentinel(&router_ledger::path());
            println!("LEDGER {}", Value::from(lines));
        },
        |home, stdout| {
            // libtest may print `test NAME ... ` on the same line first.
            let text =
                stdout.lines().find_map(|l| l.split_once("LEDGER ").map(|(_, t)| t)).expect(stdout);
            let lines: Vec<Value> = serde_json::from_str(text).unwrap();
            let kinds: Vec<_> = lines.iter().map(|l| l["bypass"].as_str().unwrap_or("?")).collect();
            assert_eq!(
                kinds,
                ["pinned_over_cap", "unrouted"],
                "one line each, none routed: {lines:?}"
            );
            let (pinned, bare) = (&lines[0], &lines[1]);
            assert_eq!(pinned["route"], "pinned");
            assert_eq!(pinned["createdBy"]["session"], "pinner");
            assert_eq!((pinned["live"].as_u64(), pinned["max"].as_u64()), (Some(0), Some(0)));
            assert_eq!(pinned["why"], "unrouted", "no placeWhy given");
            assert_eq!(bare["route"], "unrouted");
            assert_eq!(bare["who"], "Local connection 3");
            assert!(lines.iter().all(|l| l["createdBy"]["session"] != "routed"), "{lines:?}");
            // `acpmux router ledger` counts them per launcher: one each, the routed one absent.
            let rows = router_ledger::by_launcher(&lines);
            let launchers: Vec<_> = rows
                .iter()
                .map(|r| (r["launcher"].as_str().unwrap(), r["count"].as_u64()))
                .collect();
            assert_eq!(launchers.len(), 2, "{rows:?}");
            assert!(launchers.contains(&("session pinner", Some(1))), "{rows:?}");
            assert!(launchers.contains(&("session bare", Some(1))), "{rows:?}");
            // Owner-only, in the home the child ran with.
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let file = home.join(router_ledger::FILE);
                assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
            }
        },
    );
}
