use super::{TerminalStreamFacts, TerminalStreamPlan, terminal_stream_plan};

fn facts(shown: bool, active: bool, off: Option<u64>, bg: Option<u64>) -> TerminalStreamFacts {
    TerminalStreamFacts { page_shown: shown, app_active: active, off_screen_ms: off, background_ms: bg }
}

const fn plan(stream: bool, recheck: Option<u64>) -> TerminalStreamPlan {
    TerminalStreamPlan { stream, recheck_in_ms: recheck }
}

#[test]
fn a_page_streams_only_while_someone_can_see_it() {
    let table: &[(&str, TerminalStreamFacts, TerminalStreamPlan)] = &[
        ("shown in the foreground", facts(true, true, None, None), plan(true, None)),
        // Off screen in the foreground: 3 s, then nothing.
        ("just left the screen", facts(false, true, Some(0), None), plan(true, Some(3_000))),
        ("a quick tab flip", facts(false, true, Some(1_200), None), plan(true, Some(1_800))),
        ("one tick before the grace", facts(false, true, Some(2_999), None), plan(true, Some(1))),
        ("at the grace", facts(false, true, Some(3_000), None), plan(false, None)),
        ("long off screen", facts(false, true, Some(600_000), None), plan(false, None)),
        // A page never shown (built for a card): its grace runs from its build.
        ("never shown, no time yet", facts(false, true, None, None), plan(true, Some(3_000))),
        // On screen when the app left: the 45 s background grace.
        ("just backgrounded", facts(true, false, None, Some(0)), plan(true, Some(45_000))),
        ("an app switch", facts(true, false, None, Some(20_000)), plan(true, Some(25_000))),
        ("at 45 s in the background", facts(true, false, None, Some(45_000)), plan(false, None)),
        ("locked overnight", facts(true, false, None, Some(36_000_000)), plan(false, None)),
        // Off screen and in the background: the off-screen grace, from when it left.
        (
            "off screen, then backgrounded",
            facts(false, false, Some(1_000), Some(500)),
            plan(true, Some(2_000)),
        ),
        (
            "off screen past the grace, backgrounded",
            facts(false, false, Some(3_000), Some(10)),
            plan(false, None),
        ),
    ];
    for (name, facts, want) in table {
        assert_eq!(terminal_stream_plan(*facts), *want, "{name}");
    }
}

#[test]
fn a_recheck_always_lands_on_the_decision_it_waits_for() {
    // Asking again after `recheck_in_ms` with the same states stops the stream.
    for start in [facts(false, true, Some(0), None), facts(true, false, None, Some(0))] {
        let first = terminal_stream_plan(start);
        assert!(first.stream);
        let wait = first.recheck_in_ms.unwrap_or_default();
        let later = TerminalStreamFacts {
            off_screen_ms: start.off_screen_ms.map(|ms| ms + wait),
            background_ms: start.background_ms.map(|ms| ms + wait),
            ..start
        };
        assert_eq!(terminal_stream_plan(later), plan(false, None));
    }
}
