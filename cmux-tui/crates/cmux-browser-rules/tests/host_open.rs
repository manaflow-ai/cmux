//! The host-open rule at its op boundary: what the app does with an address a program on another
//! computer asks it to open.

use cmux_browser_rules::host_open::{Action, Reason, Request, decide, is_loopback_host};

fn request(host: &str, forward: bool, attended: Option<f64>) -> Request {
    Request {
        scheme: Some("http".into()),
        host: Some(host.into()),
        attended_seconds_ago: attended,
        recent_opens: 0,
        forward,
    }
}

#[test]
fn every_form_of_a_loopback_address_without_a_forward_is_refused() {
    for host in [
        "localhost",
        "app.localhost",
        "127.0.0.1",
        "127.1",
        "2130706433",
        "0x7f.0.0.1",
        "0177.0.0.1",
        "0",
        "0.0.0.0",
        "0.1.2.3",
        "[::1]",
        "[::]",
        "[::ffff:127.0.0.1]",
        "[::ffff:0.0.0.0]",
        "[::1%lo0]",
    ] {
        assert!(is_loopback_host(host), "{host}");
        let decision = decide(&request(host, false, Some(1.0)));
        assert_eq!((decision.action, decision.reason), (Action::Refuse, Reason::Update), "{host}");
    }
}

#[test]
fn a_name_or_a_public_address_is_not_loopback_and_opens_while_attended() {
    for host in ["example.com", "127.0.0.1.nip.io", "10.0.0.5", "[2001:db8::1]", "1password.com"] {
        assert!(!is_loopback_host(host), "{host}");
        assert_eq!(decide(&request(host, false, Some(1.0))).action, Action::Open, "{host}");
        assert_eq!(decide(&request(host, false, None)).action, Action::Hold, "{host}");
    }
}

#[test]
fn a_loopback_address_with_a_forward_follows_the_attended_rule() {
    assert_eq!(decide(&request("127.1", true, Some(1.0))).action, Action::Open);
    assert_eq!(decide(&request("127.1", true, None)).action, Action::Hold);
}
