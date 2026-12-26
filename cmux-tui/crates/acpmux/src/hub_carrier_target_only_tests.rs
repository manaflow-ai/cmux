//! A stand-in list of target-only machines for the hub-message tests
//! (`server/mesh_control_sender_tests.rs`).

use super::*;

/// A carrier whose platform's last answer names `targets` target only, for the hub-message tests.
pub(crate) fn carrier_naming(targets: &[&str]) -> std::sync::Arc<HubCarrier> {
    struct Offline;
    #[async_trait::async_trait]
    impl crate::hub_carrier::Tickets for Offline {
        async fn register(&self) -> Result<CarrierAnswer, String> {
            Err("no answer here".into())
        }
        async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
            Err("no connect here".into())
        }
    }
    let answer = serde_json::from_value(serde_json::json!({
        "relay": "relay+do://relay.example", "slot": "s", "ticket": "t", "peers": [],
        "target_peers": targets,
    }))
    .unwrap_or_else(|e| panic!("a Register answer: {e}"));
    let carrier = HubCarrier::new(std::sync::Arc::new(Offline), [7u8; 32], Default::default());
    carrier.allowed.set(&answer, crate::hub_carrier::Asked::now());
    carrier
}
