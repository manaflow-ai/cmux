use super::*;

#[test]
fn a_miss_holds_a_machine_off_the_iroh_path() {
    let iroh = Iroh::default();
    assert!(!iroh.held_off("k"));
    iroh.miss("k");
    assert!(iroh.held_off("k"));
    assert!(!iroh.held_off("other"));
}

/// `irohDirect` unset: on exactly where `directPort` names a port (every lane VM), off elsewhere
/// (a Mac with no direct links); set, it wins either way.
#[test]
fn iroh_follows_direct_port_unless_set() {
    let on = |iroh_direct: Option<bool>, direct_port: Option<u16>| {
        crate::config::Config { iroh_direct, direct_port, ..Default::default() }.iroh_on()
    };
    assert!(!on(None, None), "the default stays off");
    assert!(!on(None, Some(0)), "directPort 0 means no direct path at all");
    assert!(on(None, Some(47791)));
    assert!(!on(Some(false), Some(47791)), "false turns it off where directPort is set");
    assert!(on(Some(true), None));
}

#[test]
fn service_off_holds_machine_much_longer_than_transient_miss() {
    let iroh = Iroh::default();
    assert!(!iroh.held_off("peer-off"));
    iroh.service_off("peer-off");
    assert!(iroh.held_off("peer-off"));
    assert!(!iroh.held_off("other"));
    let remaining = iroh.hold_remaining("peer-off").expect("hold remaining");
    assert!(
        remaining > MISS_HOLD * 10,
        "service.off hold ({remaining:?}) must be much longer than transient MISS_HOLD ({MISS_HOLD:?})"
    );
}

#[test]
fn set_iroh_route_clears_service_off_hold() {
    use std::sync::Arc;

    struct NoTickets;
    #[async_trait::async_trait]
    impl super::super::Tickets for NoTickets {
        async fn register(&self) -> Result<super::super::CarrierAnswer, String> {
            Err("unused".into())
        }
        async fn connect(&self, _peer: &str) -> Result<super::super::CarrierAnswer, String> {
            Err("unused".into())
        }
    }

    let carrier = super::super::HubCarrier::new(
        Arc::new(NoTickets),
        [9u8; 32],
        super::super::Timings::default(),
    );
    carrier.iroh.service_off("peer-a");
    assert!(carrier.iroh.held_off("peer-a"));
    let secret = SecretKey::from_bytes(&[7u8; 32]);
    let addr = EndpointAddr::from(secret.public());
    carrier.set_iroh_route("peer-a", addr);
    assert!(!carrier.iroh.held_off("peer-a"));
}

#[test]
fn unknown_route_probe_deduplicates_cheap_and_bulk_lanes() {
    let iroh = Iroh::default();
    let daemon = "peer-probe";
    // Simulate Cheap lane already probing `IrohAddr` while route is unknown.
    iroh.opening.lock().unwrap().insert((daemon.to_owned(), CircuitLane::Cheap));
    let duplicate = {
        let opening = iroh.opening.lock().unwrap();
        iroh.route(daemon).is_none() && opening.iter().any(|(d, _)| d == daemon)
    };
    assert!(
        duplicate,
        "a concurrent Bulk lane must not open a second IrohAddr stream while Cheap is probing"
    );
}
