use super::*;

const MS: u64 = 1_000;

/// A shell 150 ms away: after two echoed keys, the third shows at once.
#[test]
fn predicts_after_a_confirmed_echo_run() {
    let prediction = TerminalPrediction::new(true, true);
    let mut now = 0;
    for byte in [b'l', b's'] {
        prediction.sent(vec![byte], now);
        now += 150 * MS;
        prediction.output(vec![byte], now);
        prediction.presented_frame(now);
    }
    assert!(prediction.layout(now, 2, 80).is_none(), "nothing in flight yet");
    prediction.sent(vec![b' '], now);
    prediction.sent(vec![b'-'], now + MS);
    let layout = prediction.layout(now + MS, 2, 80).expect("drawn before the echo");
    let drawn: Vec<u8> = layout.glyphs.iter().map(|glyph| glyph.character).collect();
    assert_eq!(drawn, b" -");
    assert!(layout.glyphs.iter().all(|glyph| glyph.standing == 0));
    assert_eq!(prediction.status(now + MS), 6);
}

#[test]
fn a_local_terminal_never_predicts() {
    let prediction = TerminalPrediction::new(true, false);
    prediction.sent(vec![b'a'], 0);
    prediction.output(vec![b'a'], 150 * MS);
    prediction.sent(vec![b'b'], 150 * MS);
    prediction.output(vec![b'b'], 300 * MS);
    prediction.sent(vec![b'c'], 300 * MS);
    assert!(prediction.layout(301 * MS, 2, 80).is_none());
    assert_eq!(prediction.status(301 * MS), 1);
}
