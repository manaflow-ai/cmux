use super::*;

#[test]
fn wheel_and_motion_reports_are_lossy_in_every_encoding() {
    // SGR wheel up and down, wheel with Shift, any-event motion.
    assert!(is_lossy_mouse_input(b"\x1b[<64;27;20M"));
    assert!(is_lossy_mouse_input(b"\x1b[<65;27;20M\x1b[<65;27;20M"));
    assert!(is_lossy_mouse_input(b"\x1b[<68;1;1M"));
    assert!(is_lossy_mouse_input(b"\x1b[<35;10;5M"));
    // X10 wheel (cb 64 + 32) and URXVT motion (cb 35 + 32).
    assert!(is_lossy_mouse_input(b"\x1b[M`!!"));
    assert!(is_lossy_mouse_input(b"\x1b[67;10;5M"));
}

#[test]
fn clicks_keys_text_and_mixed_input_are_never_lossy() {
    for payload in [
        &b""[..],
        b"\x1b[<0;10;5M",
        b"\x1b[<0;10;5m",
        b"\x1b[<128;10;5M",
        b"\x1b[M !!",
        b"\x1b[32;10;5M",
        b"\x1b[A",
        b"\x1b",
        b"[<64;27;20M",
        b"\x1b[<64;27;20Mx",
        b"\x1b[<64;27;20M\x1b[A",
        b"\x1b[<64;27;20",
        b"hello",
    ] {
        assert!(!is_lossy_mouse_input(payload), "{payload:?}");
    }
}
