//! Tests of base modules that need a hub piece to check against, moved up from their base
//! modules' tests so base tests name nothing of the hub (RFD 0280).

use serde_json::json;

mod turn_errors {
    use crate::turn_errors::*;

    /// The SR2 gateway's own 529s (RFD 0205 §3.3, subrouter-internal#89 and #185), as Claude Code
    /// shows them: each is a capacity wait whose time is the gateway's `retry after`, so the chat
    /// reads "Waiting for capacity, about 1m" and never the raw text.
    #[test]
    fn the_gateway_shed_and_budget_529s_wait_for_capacity_until_their_retry_after() {
        for m in [
            r#"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded: upstream is overloaded and background requests are shed; retry after 60s (set X-Subrouter-Priority: interactive for a chat)"}}"#,
            r#"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded: the pool's forecast budget for background work is spent until the people's reserve is safe; retry after 60s (set X-Subrouter-Priority: interactive for a chat)"}}"#,
        ] {
            assert_eq!(resume_cause(m, m), Some("capacity"), "{m}");
            assert_eq!(crate::hub::retry_after_ms(m), Some(60_000), "{m}");
        }
    }
}

mod wire_size {
    use super::json;
    use crate::rpc::MAX_MESSAGE_BYTES;
    use crate::wire_size::*;

    fn pct(p: usize) -> usize {
        MAX_MESSAGE_BYTES / 100 * p
    }

    /// `_acpmux/status` reports the counts as `largeMessages`.
    #[tokio::test]
    async fn daemon_status_reports_large_messages() {
        global().observe(What::Method("_acpmux/size_watch_status_test"), pct(90));
        let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
        let mut cfg: crate::config::Config = serde_json::from_value(json!({
            "harnesses": {"fake": {"argv": ["python3", fake]}},
            "defaultHarness": "fake",
        }))
        .unwrap();
        cfg.store.mode = crate::config::StoreMode::Memory;
        let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
        let hub = crate::hub::Hub::new(cfg, store);
        let status = hub.status().await;
        let large = &status["largeMessages"];
        assert!(large["nearCap"].as_u64().is_some_and(|n| n >= 1), "{large}");
        assert!(large["tooLarge"].as_u64().is_some(), "{large}");
        assert_eq!(large["limit"], MAX_MESSAGE_BYTES);
        assert!(large["lastBytes"].as_u64().is_some_and(|b| b >= pct(75) as u64), "{large}");
    }
}

mod placement_sign_in {
    use super::json;
    use crate::placement_sign_in::*;

    const NOW: u64 = 1_000_000_000_000;
    const MIN: u64 = 60_000;

    fn ev(harness: &str, ago: u64, seen: Seen) -> Evidence {
        Evidence::new(harness, NOW - ago, seen, format!("{seen:?}"))
    }

    /// A peer's reading keeps `signIn` through the trim every link applies, so this host's
    /// placement sees the peer's broken sign-ins.
    #[test]
    fn a_peer_reading_keeps_its_sign_in_census() {
        let sign_in = census([ev("claude", MIN, Seen::SignedOut)], NOW);
        let trimmed = crate::peer::health::trim(
            json!({"cpus": 4, "signIn": sign_in.clone(), "uptimeSecs": 9}),
        );
        assert_eq!(trimmed, json!({"cpus": 4, "signIn": sign_in}));
        assert!(broken(&trimmed, "claude", 0).is_some());
    }
}
