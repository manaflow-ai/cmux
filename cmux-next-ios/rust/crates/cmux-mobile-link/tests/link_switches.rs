//! The app's switches for link behaviour that was env-only (`CMUX_LINK_WARM_RELAY`,
//! `CMUX_FAST_RELAY_FAILOVER`). A GUI-launched phone or Mac app has no environment to set, so
//! these switches are how a real-phone test turns them on. Process-wide state: one test in its
//! own binary.

use cmux_mobile_link::dial::{self, DialOptions, wireguard};

#[test]
fn the_apps_switches_win_over_the_environment_and_none_falls_back_to_it() {
    // SAFETY: the only test in this binary; nothing else reads the environment concurrently.
    unsafe {
        std::env::remove_var(dial::WARM_RELAY_ENV);
        std::env::remove_var(wireguard::FAST_FAILOVER_ENV);
    }
    assert!(!DialOptions::default().warm_relay, "off by default");
    assert!(!wireguard::fast_failover(), "off by default");

    dial::set_warm_relay(Some(true));
    wireguard::set_fast_failover(Some(true));
    assert!(DialOptions::default().warm_relay);
    assert!(wireguard::fast_failover());

    dial::set_warm_relay(Some(false));
    unsafe { std::env::set_var(dial::WARM_RELAY_ENV, "on") };
    assert!(!DialOptions::default().warm_relay, "an explicit off beats the environment");

    dial::set_warm_relay(None);
    assert!(DialOptions::default().warm_relay, "None follows the environment again");
    unsafe { std::env::remove_var(dial::WARM_RELAY_ENV) };
    assert!(!DialOptions::default().warm_relay);

    wireguard::set_fast_failover(None);
    assert!(!wireguard::fast_failover());
}
