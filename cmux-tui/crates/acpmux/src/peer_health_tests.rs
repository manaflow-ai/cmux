use super::*;

#[test]
fn health_is_asked_once_a_minute_whatever_the_ping() {
    let start = tokio::time::Instant::now();
    // The first ready tick asks.
    assert!(health_due(None, start));
    // A 2 s ping ticks 29 more times before the next ask, not 2.
    let mut asks = 1;
    let mut last = start;
    for tick in 1..=150u32 {
        let now = start + Duration::from_secs(2) * tick;
        if health_due(Some(last), now) {
            asks += 1;
            last = now;
        }
    }
    // 300 s of 2 s pings: one ask a minute (at 0, 60, 120, 180, 240, 300 s).
    assert_eq!(asks, 6);
}

#[tokio::test]
async fn health_change_notifier_wakes_waiters() {
    let wake = changes();
    let notified = wake.notified();
    wake.notify_one();
    tokio::time::timeout(Duration::from_secs(1), notified)
        .await
        .expect("health change did not wake its waiter");
}

#[test]
fn a_pushed_reading_keeps_what_the_hub_takes_and_nothing_else() {
    let full = json!({
        "build": "0.1.0", "os": "linux", "host": "secret", "cpus": 8, "liveSessions": 3,
        "progressSessions": 0, "progressAgeMs": 60_000,
        "load": [1.5, 1.2, 0.9], "ram": {"freeBytes": 5, "totalBytes": 9},
        "disk": {"freeBytes": 7, "totalBytes": 99}, "swap": {"usedBytes": 1, "totalBytes": 2},
        "pressure": {"ok": false, "over": ["load", "Bad Name"], "cores": 8, "load1": 2.0},
        "problems": ["a path /home/x"], "node": {"wgPublicKey": "k"},
    });
    let w = wire(&full);
    assert_eq!(w["disk"], json!({"freeBytes": 7}));
    assert_eq!(w["pressure"], json!({"ok": false, "over": ["load"], "cores": 8}));
    assert_eq!(w["liveSessions"], 3);
    assert_eq!(w["progressSessions"], 0);
    assert_eq!(w["progressAgeMs"], 60_000);
    assert!(w.get("host").is_none() && w.get("problems").is_none() && w.get("os").is_none());
    assert!(w.to_string().len() <= WIRE_BYTES);
    assert_eq!(wire(&json!({})), json!({}));
}

/// The daemon's real build id ("<sha> <date>") reaches the hub, with its space as `+`.
#[test]
fn a_pushed_reading_carries_the_daemons_dated_build() {
    let w = wire(&json!({"build": "60580c43d 2026-11-30", "cpus": 4}));
    assert_eq!(w["build"], "60580c43d+2026-11-30");
    assert_eq!(wire(&json!({"build": "0.1.0"}))["build"], "0.1.0");
    assert!(wire(&json!({"build": "a/b"})).get("build").is_none());
}

/// A peer's row keeps `signIn`, which the pick reads (`placement::claude_signin_refusal`).
#[test]
fn a_peer_row_keeps_what_its_host_cannot_sign_in() {
    let v = trim(serde_json::json!({
        "cpus": 4,
        "signIn": {"claude": {"remote": false}},
        "harnesses": ["antigravity", "claude"],
        "junk": 1,
    }));
    assert_eq!(v["signIn"]["claude"]["remote"], false);
    assert_eq!(v["harnesses"], serde_json::json!(["antigravity", "claude"]));
    assert!(v.get("junk").is_none());
}

/// The hub heartbeat carries `signIn` too: a hub-listed lane host with no sign-in for a remote
/// start is left out of a Claude pick (2026-11-29, fleet-arm helpers on two lane hosts).
#[test]
fn a_pushed_reading_says_its_host_cannot_sign_in_a_remote_claude() {
    let w =
        wire(&serde_json::json!({"cpus": 4, "signIn": {"claude": {"remote": false, "x": "y"}}}));
    assert_eq!(w["signIn"], serde_json::json!({"claude": {"remote": false}}));
    assert!(
        wire(&serde_json::json!({"cpus": 4, "signIn": {"claude": {"remote": true}}}))
            .get("signIn")
            .is_none()
    );
    assert!(wire(&serde_json::json!({"cpus": 4})).get("signIn").is_none());
    // A host whose Claude turns fail on their sign-in or model route (the census) says the
    // same: a host listed only through the hub got 7 Claude lanes whose every turn its model
    // route refused (2026-12-06).
    for state in ["signedOut", "expired"] {
        let w = wire(&serde_json::json!({"cpus": 4, "signIn": {"claude": {"state": state,
            "ageMs": 60_000, "detail": "403 this host may not call models"}}}));
        assert_eq!(w["signIn"], serde_json::json!({"claude": {"remote": false}}), "{state}");
    }
    let codex_only = wire(&serde_json::json!({"cpus": 4, "signIn": {"codex": {"state": "expired",
        "ageMs": 1}}}));
    assert!(codex_only.get("signIn").is_none(), "only Claude's shape travels");
    let host = crate::placement::Candidate {
        name: "lane".into(),
        local: false,
        health: w,
        health_at: None,
        via_hub: true,
        unreachable: None,
    };
    assert!(crate::placement::claude_signin_refusal(&host).is_some());
}
