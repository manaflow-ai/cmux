use super::*;

fn atoms() -> Atoms {
    Atoms {
        clipboard: 100,
        primary: 1,
        targets: 101,
        utf8: 102,
        text: 103,
        text_plain: 104,
        incr: 105,
        transfer: 106,
    }
}

#[test]
fn targets_and_every_text_target_are_answered_while_this_host_owns_a_text() {
    let a = atoms();
    assert_eq!(answer_for(&a, a.targets, true, true), Answer::Targets);
    for target in [a.utf8, Atom::from(AtomEnum::STRING), a.text, a.text_plain] {
        assert_eq!(answer_for(&a, target, true, true), Answer::Text, "target {target}");
    }
}

#[test]
fn an_unknown_target_a_text_too_large_for_one_request_or_no_text_is_refused() {
    let a = atoms();
    assert_eq!(answer_for(&a, 999, true, true), Answer::Refuse);
    assert_eq!(answer_for(&a, a.utf8, true, false), Answer::Refuse);
    assert_eq!(answer_for(&a, a.targets, false, true), Answer::Refuse);
}

#[test]
fn latin1_bytes_read_as_their_characters() {
    assert_eq!(text_of(b"caf\xe9".to_vec()), TextRead::Text("café".into()));
    assert_eq!(text_of("naïve".as_bytes().to_vec()), TextRead::Text("naïve".into()));
}

/// The round trip on a real X server: `CMUX_RD_X11_TEST_DISPLAY=:99 cargo test` (CI and the
/// fleet's Xvfb hosts); skipped where there is none.
#[test]
fn a_copy_on_one_connection_is_counted_and_read_on_another() {
    let Ok(display) = std::env::var("CMUX_RD_X11_TEST_DISPLAY") else {
        eprintln!("skipped: no CMUX_RD_X11_TEST_DISPLAY");
        return;
    };
    let mut host = X11Clipboard::open(&display).expect("host clipboard");
    let mut other_app = X11Clipboard::open(&display).expect("other app's clipboard");
    let before = host.change_count();
    other_app.write_text("from another app ✓").expect("write");
    let deadline = Instant::now() + Duration::from_secs(2);
    while host.change_count() == before && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_ne!(host.change_count(), before, "the other app's copy is a change");
    assert_eq!(host.read_text(1 << 20), TextRead::Text("from another app ✓".into()));
    // The viewer's paste lands where any app reads it, and is not counted as a change here.
    let seen = other_app.change_count();
    host.write_text("from the viewer").expect("write");
    assert_eq!(other_app.read_text(1 << 20), TextRead::Text("from the viewer".into()));
    std::thread::sleep(Duration::from_millis(150));
    assert_eq!(host.change_count(), before + 1, "this host's own write is not a change");
    assert_ne!(other_app.change_count(), seen);
    assert_eq!(host.read_text(4), TextRead::TooLarge("from the viewer".len()));
}
