use super::*;

#[test]
fn failures_are_named_by_kind_or_text() {
    assert_eq!(Outcome::of(&io::Error::from(io::ErrorKind::TimedOut)), Outcome::Timeout);
    assert_eq!(Outcome::of(&io::Error::from(io::ErrorKind::ConnectionRefused)), Outcome::Refused);
    assert_eq!(Outcome::of(&io::Error::from(io::ErrorKind::HostUnreachable)), Outcome::Unreachable);
    assert_eq!(Outcome::of(&io::Error::other("invalid peer certificate")), Outcome::Tls);
    assert_eq!(Outcome::of_text("quic: no answer within 3000 ms"), Outcome::Timeout);
    assert_eq!(Outcome::of_text("something odd"), Outcome::Other);
}

#[test]
fn counts_render_one_line_per_leg() {
    let mut snapshot = Snapshot::new();
    snapshot.insert(("d".into(), "v4".into(), Outcome::Won), 3);
    snapshot.insert(("d".into(), "v6".into(), Outcome::Timeout), 2);
    snapshot.insert(("d".into(), "v6".into(), Outcome::Outrun), 1);
    assert_eq!(render(&snapshot), "d v4 won=3\nd v6 outrun=1 timeout=2");
}

#[test]
fn of_text_matches_reference_case_insensitive_classification() {
    fn ref_of_text(text: &str) -> Outcome {
        let lower = text.to_ascii_lowercase();
        let has = |words: &[&str]| words.iter().any(|word| lower.contains(word));
        if has(&["timed out", "timeout", "no answer within"]) {
            Outcome::Timeout
        } else if has(&["refused", "reset by peer", "connection reset"]) {
            Outcome::Refused
        } else if has(&["unreachable", "no route to host", "not available"]) {
            Outcome::Unreachable
        } else if has(&["tls", "certificate", "handshake", "noise"]) {
            Outcome::Tls
        } else {
            Outcome::Other
        }
    }

    let long_err = format!("{} TLS Handshake Failed", "x".repeat(400));
    for case in [
        "",
        "TIMED OUT waiting",
        "Request TimeOut",
        "No Answer Within 2s",
        "Connection REFUSED by host",
        "Reset By Peer",
        "CONNECTION RESET",
        "Network Unreachable",
        "No Route To Host",
        "Address Not Available",
        "TLS alert bad_certificate",
        "Noise handshake error",
        "timeout beats refused and tls",
        "refused beats unreachable and tls",
        "unreachable beats tls",
        "plain error message",
        "unicode — café — TIMEOUT",
        long_err.as_str(),
    ] {
        assert_eq!(Outcome::of_text(case), ref_of_text(case), "of_text mismatch for {case:?}");
        assert_eq!(
            Outcome::of(&io::Error::other(case)),
            ref_of_text(case),
            "Outcome::of mismatch for {case:?}"
        );
    }
}

#[test]
fn render_matches_reference_across_empty_and_multi_dial_snapshots() {
    assert_eq!(render(&Snapshot::new()), "");
    let mut snap = Snapshot::new();
    snap.insert(("alpha".into(), "quic".into(), Outcome::Won), 12);
    snap.insert(("alpha".into(), "quic".into(), Outcome::Timeout), 1);
    snap.insert(("alpha".into(), "tcp".into(), Outcome::Outrun), 5);
    snap.insert(("beta".into(), "v6".into(), Outcome::Tls), 2);
    snap.insert(("beta".into(), "v6".into(), Outcome::Other), 7);
    assert_eq!(
        render(&snap),
        "alpha quic won=12 timeout=1\nalpha tcp outrun=5\nbeta v6 tls=2 other=7"
    );
}
