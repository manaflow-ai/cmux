use super::*;

const C: u32 = 0x0007_0006;

#[test]
fn command_c_is_control_c() {
    let mut k = MacKeys::default();
    let mut out = k.map(LEFT_GUI, true);
    out.extend(k.map(C, true));
    out.extend(k.map(C, false));
    out.extend(k.map(LEFT_GUI, false));
    assert_eq!(out, [(LEFT_CONTROL, true), (C, true), (C, false), (LEFT_CONTROL, false)]);
}

#[test]
fn a_lone_command_taps_super() {
    let mut k = MacKeys::default();
    let mut out = k.map(RIGHT_GUI, true);
    out.extend(k.map(RIGHT_GUI, false));
    assert_eq!(
        out,
        [(RIGHT_CONTROL, true), (RIGHT_CONTROL, false), (RIGHT_GUI, true), (RIGHT_GUI, false)]
    );
}

#[test]
fn control_stays_control() {
    let mut k = MacKeys::default();
    assert_eq!(k.map(LEFT_CONTROL, true), [(LEFT_CONTROL, true)]);
    assert_eq!(k.map(C, true), [(C, true)]);
}

#[test]
fn a_key_up_alone_does_not_cancel_the_tap() {
    // A key released while Command is down (pressed before it) still leaves a lone Command.
    let mut k = MacKeys::default();
    k.map(LEFT_GUI, true);
    k.map(C, false);
    assert_eq!(k.map(LEFT_GUI, false).len(), 3);
}
