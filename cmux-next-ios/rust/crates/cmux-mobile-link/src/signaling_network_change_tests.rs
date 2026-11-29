use super::*;
use std::time::Duration;

#[test]
fn the_wait_after_a_network_change_follows_the_sockets_round_trip() {
    assert_eq!(network_probe(None), NETWORK_PROBE);
    assert_eq!(network_probe(Some(Duration::from_millis(10))), NETWORK_PROBE_FLOOR);
    assert_eq!(network_probe(Some(Duration::from_millis(100))), Duration::from_millis(400));
    assert_eq!(network_probe(Some(Duration::from_secs(2))), NETWORK_PROBE);
}

#[test]
fn the_new_sockets_open_after_a_network_change_is_bounded_by_the_old_ones_round_trip() {
    assert_eq!(network_open_budget(None), NETWORK_OPEN_CAP);
    assert_eq!(network_open_budget(Some(Duration::from_millis(80))), NETWORK_OPEN_FLOOR);
    assert_eq!(network_open_budget(Some(Duration::from_millis(200))), Duration::from_millis(1600));
    assert_eq!(network_open_budget(Some(Duration::from_secs(1))), NETWORK_OPEN_CAP);
    // Past the budget the old socket's probe has its answer: the probe is never longer.
    assert!(NETWORK_PROBE <= NETWORK_OPEN_FLOOR);
}
