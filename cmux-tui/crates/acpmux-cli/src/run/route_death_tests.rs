use super::*;
use std::future::pending;

#[tokio::test(start_paused = true)]
async fn silent_hub_reads_share_one_recovery_budget() {
    let start = Instant::now();
    let deadline = start + HUB_READ_BUDGET;
    let peers = hub_read(deadline, "peers", async {
        tokio::time::sleep(Duration::from_secs(2)).await;
        Ok(json!({"peers": [{"name": "vm-a", "connected": false, "downSince": 0}]}))
    })
    .await
    .unwrap();
    let snapshot = hub_read(deadline, "snapshot", pending::<Result<Value>>()).await;
    assert!(snapshot.is_none());
    assert_eq!(Instant::now() - start, HUB_READ_BUDGET);

    // Preserve the peer observation and let caller facts decide even without the snapshot.
    let seen = acpmux::death_route::observe::observe("vm-a/lane", &peers, snapshot.as_ref(), 5000);
    let facts = acpmux::death_route::observe::merge(seen, json!({"dead_seconds": 7200.0}));
    assert_eq!(facts["host_down"], true);
    assert_eq!(facts["dead_seconds"], 7200.0);

    // A later optional read cannot renew the exhausted budget.
    assert!(hub_read(deadline, "later read", pending::<Result<Value>>()).await.is_none());
    assert_eq!(Instant::now() - start, HUB_READ_BUDGET);
}

#[tokio::test(start_paused = true)]
async fn silent_connection_cannot_hold_recovery() {
    let start = Instant::now();
    assert!(
        hub_read(start + HUB_READ_BUDGET, "connect", pending::<Result<Value>>()).await.is_none()
    );
    assert_eq!(Instant::now() - start, HUB_READ_BUDGET);
}

#[tokio::test(start_paused = true)]
async fn failed_hub_read_preserves_time_for_remaining_observations() {
    let start = Instant::now();
    let deadline = start + HUB_READ_BUDGET;
    assert!(
        hub_read::<Value>(deadline, "peers", async { Err(anyhow!("disconnected")) })
            .await
            .is_none()
    );
    assert_eq!(
        hub_read(deadline, "snapshot", async { Ok(json!({"events": []})) }).await,
        Some(json!({"events": []}))
    );
    assert_eq!(Instant::now(), start);
}

fn link_down() -> Value {
    let peers = json!({"peers": [{"name": "vm-a", "connected": false, "downSince": 0},
                                  {"name": "hub", "connected": true}]});
    acpmux::death_route::observe::observe("vm-a/lane", &peers, None, 3_600_000)
}

#[test]
fn a_host_whose_link_is_down_but_answers_reach_is_not_down() {
    // 2026-11-30 04:0xZ vm-a: the direct tailnet link failed, the carrier got through
    let mut asked = vec![];
    let seen = every_route_says(link_down(), &json!({}), |h| {
        asked.push(h.to_owned());
        OtherRoutes::Answered
    });
    assert_eq!(asked, ["vm-a"]);
    assert_eq!(seen["host_down"], false);
    assert!(seen.get("dead_seconds").is_none());
    let f: acpmux::death_route::Facts =
        serde_json::from_value(acpmux::death_route::observe::merge(seen, json!({"tried": {}})))
            .unwrap();
    assert!(!f.host_down);
}

#[test]
fn a_host_no_route_answers_stays_down() {
    for said in [OtherRoutes::Silent, OtherRoutes::Unrun] {
        let seen = every_route_says(link_down(), &json!({}), |_| said);
        assert_eq!(seen["host_down"], true, "{said:?}");
        assert_eq!(seen["dead_seconds"], 3600.0);
    }
}

#[test]
fn a_callers_host_down_wins_and_is_not_probed_again() {
    // lane_deaths already asked every route (unread past the bound, the offline timer: two more VMs)
    for given in [json!({"host_down": true}), json!({"host_down": false})] {
        let seen = every_route_says(link_down(), &given, |_| {
            panic!("probed a host the caller already read")
        });
        let merged = acpmux::death_route::observe::merge(seen, given.clone());
        assert_eq!(merged["host_down"], given["host_down"]);
    }
}

#[test]
fn an_up_link_is_never_probed() {
    let peers = json!({"peers": [{"name": "vm-b", "connected": true}]});
    let seen = acpmux::death_route::observe::observe("vm-b/lane", &peers, None, 0);
    let seen = every_route_says(seen, &json!({}), |_| panic!("probed an up host"));
    assert_eq!(seen["host_down"], false);
}
