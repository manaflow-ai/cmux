//! Port of classic cmux's `TerminalPredictionEngineTests.swift`.

use cmux_terminal_prediction::{
    PredictionConfiguration, Standing, Status, TerminalPredictionEngine,
};
use std::time::Duration;

fn ms(milliseconds: u64) -> Duration {
    Duration::from_millis(milliseconds)
}

/// What Swift's `typed(_ text: String, at:)` did with the literal bytes cmux
/// was about to send: a lone DEL or BS is Backspace, a lone printable ASCII
/// byte is that key, and anything else withdraws.
fn typed_text(engine: &mut TerminalPredictionEngine, text: &str, now: Duration) -> bool {
    match text.as_bytes() {
        [0x7F | 0x08] => engine.typed_backspace(now),
        [byte @ 0x20..=0x7E] => engine.typed(Some(*byte), now),
        _ => engine.typed(None, now),
    }
}

/// Drives the engine the way the host does: keystrokes in, PTY bytes back.
struct Session {
    engine: TerminalPredictionEngine,
    clock: Duration,
}

impl Session {
    fn new() -> Self {
        Self {
            engine: TerminalPredictionEngine::new(PredictionConfiguration::default(), true, true),
            clock: Duration::ZERO,
        }
    }

    fn advance(&mut self, step: Duration) {
        self.clock += step;
    }

    /// Types 10 ms after the previous event.
    fn type_key(&mut self, text: &str) {
        self.type_key_after(text, ms(10));
    }

    fn type_key_after(&mut self, text: &str, step: Duration) {
        self.advance(step);
        typed_text(&mut self.engine, text, self.clock);
    }

    /// The remote answers 70 ms after the previous event.
    fn remote(&mut self, text: &str) {
        self.remote_after(text, ms(70));
    }

    fn remote_after(&mut self, text: &str, step: Duration) {
        self.advance(step);
        self.engine.observed_output(text.as_bytes(), self.clock);
    }

    /// The characters drawn, without the blanks over deleted cells.
    fn drawn(&self) -> String {
        self.engine
            .glyphs()
            .iter()
            .filter(|glyph| glyph.standing != Standing::Erased)
            .map(|glyph| char::from(glyph.character))
            .collect()
    }

    /// Offsets of the cells drawn blank because the user deleted them.
    fn blanks(&self) -> Vec<i32> {
        self.engine
            .glyphs()
            .iter()
            .filter(|glyph| glyph.standing == Standing::Erased)
            .map(|glyph| glyph.offset)
            .collect()
    }

    fn live_offsets(&self) -> Vec<i32> {
        self.engine
            .glyphs()
            .iter()
            .filter(|glyph| glyph.standing != Standing::Erased)
            .map(|glyph| glyph.offset)
            .collect()
    }

    fn standings(&self) -> Vec<Standing> {
        self.engine.glyphs().iter().map(|glyph| glyph.standing).collect()
    }

    fn first_standing(&self) -> Option<Standing> {
        self.engine.glyphs().first().map(|glyph| glyph.standing)
    }

    fn status(&self) -> Status {
        self.engine.status(self.clock)
    }
}

/// Reaches the state where the engine is willing to draw: two echoed
/// characters over a link slow enough to be worth predicting.
fn armed_session() -> Session {
    let mut session = Session::new();
    session.type_key("l");
    session.remote("l");
    session.type_key("s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    session
}

#[test]
fn draws_nothing_before_the_remote_has_echoed_anything() {
    let mut session = Session::new();
    session.type_key("l");

    assert_eq!(session.drawn(), "");
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn a_password_prompt_never_displays_a_typed_character() {
    // Established echo run at the shell, then sudo prints its prompt and
    // stops echoing. Every keystroke after that must stay invisible.
    let mut session = armed_session();
    session.remote("\r\n[sudo] password for leo: ");

    for character in ["h", "u", "n", "t", "e", "r", "2"] {
        session.type_key(character);
        assert_eq!(session.drawn(), "");
    }
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn an_unterminated_string_sequence_does_not_hide_a_password_prompt() {
    // An interrupted image transfer leaves an APC open. Ghostty closes it
    // at the next ESC and prints the prompt; the engine must see the
    // prompt too, or it keeps the echo run alive and draws the password.
    let mut session = armed_session();
    session.remote("\x1b_Gi=1\x1b[2J\r\n[sudo] password for leo: ");

    for character in ["h", "u", "n", "t", "e", "r", "2"] {
        session.type_key(character);
        assert_eq!(session.drawn(), "");
    }
}

#[test]
fn output_that_arrived_before_the_keystroke_is_not_its_echo() {
    // The IO thread stamps arrivals; the main actor drains them later. A
    // key typed in between must not claim output that was already in
    // flight, or a prompt could arm the echo run.
    //
    // The link is already measured slow, so claiming that output re-arms
    // a run that draws the next key. A fresh session would not show the
    // bug: its first latency sample would be negative, and a link that
    // measures fast draws nothing either way.
    let mut session = armed_session();
    session.remote("\r\n");
    assert_eq!(session.status(), Status::Listening);

    session.advance(ms(10));
    let arrival = session.clock;
    session.type_key("$");
    session.engine.observed_output(b"$", arrival);

    session.type_key("s");
    assert_eq!(session.drawn(), "");
    assert_eq!(session.engine.observed_echo_latency(), Some(ms(70)));
}

#[test]
fn an_erase_that_arrived_before_the_backspace_is_not_its_echo() {
    // The erase counterpart of the case above: a cursor-left and clear
    // already in flight when Backspace was pressed must not complete
    // that Backspace's erase, or the glyph typed after it stays drawn
    // while the real erase is still to come.
    let mut session = armed_session();
    let typed_a = session.clock + ms(10);
    session.type_key("a");
    session.type_key("\u{7f}");
    let typed_backspace = session.clock;
    session.type_key("b");
    assert_eq!(session.drawn(), "b");

    session.engine.observed_output(b"a", typed_a + ms(5));
    session.engine.observed_output(b"\x08\x1b[K", typed_backspace - ms(1));
    assert_eq!(session.drawn(), "");
}

#[test]
fn predicts_once_the_echo_run_is_established() {
    let mut session = armed_session();

    session.type_key("s");
    assert_eq!(session.drawn(), "s");
    assert_eq!(session.first_standing(), Some(Standing::Speculative));

    session.type_key("-");
    session.type_key("a");
    assert_eq!(session.drawn(), "s-a");
    assert_eq!(session.live_offsets(), [0, 1, 2]);
}

#[test]
fn a_consumed_binding_does_not_raise_an_input_barrier() {
    let mut session = armed_session();
    session.type_key("s");
    session.engine.typed_nothing(session.clock + ms(1));
    session.type_key("-");

    assert_eq!(session.drawn(), "s-");
    assert_eq!(session.status(), Status::Predicting);
}

#[test]
fn a_confirmed_glyph_keeps_drawing_until_a_frame_is_presented() {
    // The tee fires before the VT parser, so dropping the glyph at
    // confirmation blanks the cell until the paint catches up.
    let mut session = armed_session();
    session.type_key("s");
    session.remote("s");

    assert_eq!(session.drawn(), "s");
    assert_eq!(session.first_standing(), Some(Standing::Confirmed));

    session.advance(ms(5));
    session.engine.presented_frame(session.clock);
    assert_eq!(session.drawn(), "");
}

#[test]
fn offsets_shift_down_as_confirmed_glyphs_retire() {
    let mut session = armed_session();
    session.type_key("a");
    session.type_key("b");
    assert_eq!(session.live_offsets(), [0, 1]);

    session.remote("a");
    session.advance(ms(5));
    session.engine.presented_frame(session.clock);

    assert_eq!(session.drawn(), "b");
    assert_eq!(session.live_offsets(), [0]);
}

#[test]
fn a_confirmed_glyph_sits_left_of_the_live_cursor() {
    // The host anchors on ghostty's cursor, which the parser has already
    // advanced past the echo. The held glyph has to land on the cell the
    // echo went to, not one to the right of it.
    let mut session = armed_session();
    session.type_key("a");
    session.type_key("b");
    session.remote("a");

    assert_eq!(session.drawn(), "ab");
    assert_eq!(session.live_offsets(), [-1, 0]);
    assert_eq!(session.standings(), [Standing::Confirmed, Standing::Speculative]);

    session.remote_after("b", ms(1));
    assert_eq!(session.live_offsets(), [-2, -1]);
}

#[test]
fn keystrokes_typed_before_arming_still_occupy_their_cells() {
    // "a" and "b" go out before any echo, so neither is drawn. The echo
    // of "a" arms the run; "c" is then drawn, and has to land after the
    // cell "b" is about to take rather than on top of it.
    let mut session = Session::new();
    session.type_key("x");
    session.remote("x");
    session.type_key("a");
    session.type_key_after("b", ms(5));
    session.remote("a");
    assert_eq!(session.drawn(), "");

    session.type_key_after("c", ms(5));
    assert_eq!(session.drawn(), "c");
    assert_eq!(session.live_offsets(), [1]);

    // "b" arrives: never drawn, so nothing is held, and "c" is now the
    // cell under the cursor. (The first echo, of "x", only starts the
    // streak that the echo of "a" completes.)
    session.remote_after("b", ms(1));
    assert_eq!(session.live_offsets(), [0]);
    assert_eq!(session.standings(), [Standing::Speculative]);
}

#[test]
fn a_contradicted_prediction_is_withdrawn_whole() {
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("t");
    assert_eq!(session.drawn(), "st");

    // Autocorrect, a completion, anything that is not the echo.
    session.remote("x");
    assert_eq!(session.drawn(), "");
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn remote_output_we_did_not_type_ends_the_run() {
    let mut session = armed_session();
    session.type_key("s");

    // Command output arriving at the cursor moves the cell our offsets are
    // measured from.
    session.remote("total 48\r\n");
    assert_eq!(session.drawn(), "");
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn editing_keys_and_return_stop_predicting_rather_than_guess() {
    // Backspace is not here: over an unconfirmed glyph it retracts, which
    // the backspace tests below cover.
    for input in ["\r", "\x1b[3~", "\x1b[D", "\x03"] {
        let mut session = armed_session();
        session.type_key("s");
        assert_eq!(session.drawn(), "s", "{input:?}");

        // The glyph already sent echoes ahead of the key, so it stays
        // drawn until then instead of vanishing and coming back.
        session.type_key(input);
        assert_eq!(session.drawn(), "s", "{input:?}");
        session.type_key("x");
        assert_eq!(session.drawn(), "s", "{input:?}");

        // Confirmed, it retires with the frame that paints its echo.
        session.remote("s");
        session.engine.presented_frame(session.clock);
        assert_eq!(session.drawn(), "", "{input:?}");
        session.type_key("y");
        assert_eq!(session.drawn(), "", "{input:?}");
    }
}

#[test]
fn return_answered_by_a_newline_is_not_a_misprediction() {
    // Typing a command and Return faster than the round trip: the remote
    // answers with the echo, then CR LF. The newline is Return doing what
    // it does, so repeating this never suspends prediction.
    let mut session = armed_session();
    for _ in 0..6 {
        session.type_key("s");
        session.type_key("\r");
        session.remote("s\r\n$ ");
        session.engine.presented_frame(session.clock);
        assert_eq!(session.drawn(), "");
        session.advance(ms(600));
        session.type_key("l");
        session.remote("l");
    }
    assert_ne!(session.status(), Status::Suspended);
}

#[test]
fn a_line_erase_after_return_leaves_the_submitted_line_drawn() {
    // Ctrl-U acts on the new line; the submitted one keeps its glyph
    // until its echo arrives.
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("\r");
    session.advance(ms(10));
    session.engine.typed_line_erase(session.clock);
    assert_eq!(session.drawn(), "s");
    assert!(session.blanks().is_empty());
}

#[test]
fn non_ascii_text_is_never_predicted() {
    // Width is not one cell for CJK, and combining marks do not advance the
    // cursor at all.
    for input in ["é", "世", "👍"] {
        let mut session = armed_session();
        session.type_key(input);
        assert_eq!(session.drawn(), "", "{input}");
    }
}

#[test]
fn the_alternate_screen_withholds_prediction() {
    let mut session = armed_session();
    session.type_key("s");
    assert_eq!(session.drawn(), "s");

    session.remote("\x1b[?1049h");
    assert_eq!(session.drawn(), "");
    assert_eq!(session.status(), Status::AlternateScreen);

    session.type_key("j");
    assert_eq!(session.drawn(), "");

    session.remote("\x1b[?1049l");
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn a_full_reset_out_of_the_alternate_screen_predicts_again() {
    // A mirror leaves a full-screen program through a reset (`ESC c`) and
    // replays a primary-screen snapshot that never says `?1049l`: the shell
    // prompt is back, and typing at it predicts again.
    let mut session = armed_session();
    session.remote("\x1b[?1049h");
    assert_eq!(session.status(), Status::AlternateScreen);

    session.remote("\x1bc$ ");
    assert_ne!(session.status(), Status::AlternateScreen);

    // The person reads the prompt before typing.
    session.advance(ms(2_000));
    session.type_key("l");
    session.remote("l");
    session.type_key("s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    session.type_key("x");
    assert_eq!(session.status(), Status::Predicting);
    assert_eq!(session.drawn(), "x");
}

#[test]
fn a_reset_with_glyphs_in_flight_withdraws_them() {
    // Whatever the reset cleared, the cells the glyphs stood over are gone.
    let mut session = armed_session();
    session.type_key("x");
    assert_eq!(session.drawn(), "x");
    session.remote("\x1bc");
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_seed_after_missed_output_replaces_a_mode_seen_before_it() {
    // The surface was replaced (a replay while detached): the full-screen
    // program the engine saw open may have exited in the output it never saw,
    // and the host's read of the new screen is the only truth left.
    let mut session = armed_session();
    session.remote("\x1b[?1049h");
    assert_eq!(session.status(), Status::AlternateScreen);
    session.engine.seed_alternate_screen(false);
    assert_eq!(
        session.status(),
        Status::AlternateScreen,
        "a seed older than seen output is ignored"
    );

    session.engine.missed_output(session.clock);
    session.engine.seed_alternate_screen(false);
    assert_ne!(session.status(), Status::AlternateScreen);

    session.remote("\x1b[?1049h");
    session.engine.missed_output(session.clock);
    session.engine.seed_alternate_screen(true);
    assert_eq!(session.status(), Status::AlternateScreen);
}

#[test]
fn a_seeded_alternate_screen_withholds_prediction_until_it_exits() {
    // Prediction started with vim already open: no mode switch is ever
    // seen, and vim echoes typed characters in insert mode, which would
    // otherwise arm a run.
    let mut session = Session::new();
    session.engine.seed_alternate_screen(true);
    assert_eq!(session.status(), Status::AlternateScreen);

    session.type_key("l");
    session.remote("l");
    session.type_key("s");
    assert_eq!(session.drawn(), "");

    session.remote("\x1b[?1049l");
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn a_mode_switch_seen_in_output_outranks_the_seed() {
    // Output is teed ahead of the terminal's parser, so a read taken at
    // the first keystroke can predate vim's switch the engine already saw.
    let mut session = Session::new();
    session.remote("\x1b[?1049h");
    session.engine.seed_alternate_screen(false);
    assert_eq!(session.status(), Status::AlternateScreen);
}

#[test]
fn a_fast_link_is_left_alone() {
    let mut session = Session::new();
    session.type_key("l");
    session.remote_after("l", ms(2));
    session.type_key("s");
    session.remote_after("s", ms(2));

    assert_eq!(session.status(), Status::LinkIsFastEnough);
    session.type_key("s");
    assert_eq!(session.drawn(), "");
}

#[test]
fn slow_echo_measurement_drives_the_decision_to_predict() {
    let mut session = Session::new();
    session.type_key("l");
    session.remote_after("l", ms(70));
    assert_eq!(session.engine.observed_echo_latency(), Some(ms(70)));
    // One echo is what a tty in cooked mode gives a key typed ahead of a
    // password prompt; the second shows the remote really echoes.
    assert_eq!(session.status(), Status::Listening);

    session.type_key("s");
    session.remote_after("s", ms(70));
    assert_eq!(session.status(), Status::Predicting);
}

#[test]
fn repeated_visible_withdrawals_suspend_prediction() {
    let mut session = armed_session();

    for _ in 0..4 {
        session.type_key("s");
        assert_eq!(session.drawn(), "s");
        session.remote("x");
        // Re-arm for the next cycle, once the dropped keystroke's echo
        // could no longer be in flight.
        session.advance(ms(200));
        session.type_key("l");
        session.remote("l");
        session.type_key("l");
        session.remote("l");
    }

    assert_eq!(session.status(), Status::Suspended);
    session.type_key("s");
    assert_eq!(session.drawn(), "");

    session.advance(Duration::from_secs(31));
    session.type_key("l");
    session.remote("l");
    session.type_key("l");
    session.remote("l");
    assert_eq!(session.status(), Status::Predicting);
}

#[test]
fn a_glyph_the_remote_never_echoes_is_withdrawn() {
    let mut session = armed_session();
    session.type_key("s");
    assert_eq!(session.drawn(), "s");

    session.advance(ms(1501));
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_host_that_stops_presenting_frames_does_not_pin_a_glyph() {
    let mut session = armed_session();
    session.type_key("s");
    session.remote("s");
    assert_eq!(session.drawn(), "s");

    session.advance(ms(121));
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_long_burst_stops_predicting_instead_of_running_away() {
    let mut session = armed_session();
    for _ in 0..40 {
        session.type_key_after("x", ms(1));
    }
    assert_eq!(session.engine.glyphs().len(), 40);

    session.type_key_after("x", ms(1));
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_surface_not_known_to_be_remote_never_predicts() {
    // A local shell under load can echo slower than the threshold. It
    // must still never see a predicted glyph, and a host that has not
    // classified the surface yet gets the local behavior.
    let mut engine = TerminalPredictionEngine::new(PredictionConfiguration::default(), true, false);
    engine.typed(Some(b'l'), ms(10));
    engine.observed_output(b"l", ms(80));
    engine.typed(Some(b's'), ms(90));

    assert!(engine.glyphs().is_empty());
    assert_eq!(engine.status(ms(90)), Status::LocalSurface);
}

#[test]
fn classifying_the_surface_remote_lets_the_next_echo_arm() {
    let mut engine = TerminalPredictionEngine::new(PredictionConfiguration::default(), true, false);
    engine.typed(Some(b'l'), ms(10));
    engine.is_remote_surface = true;
    engine.typed(Some(b's'), ms(20));
    engine.typed(Some(b't'), ms(25));
    engine.observed_output(b"st", ms(90));
    engine.typed(Some(b'x'), ms(100));

    assert_eq!(engine.status(ms(100)), Status::Predicting);
    assert_eq!(engine.glyphs().last().map(|glyph| glyph.character), Some(b'x'));
}

#[test]
fn untracked_input_withdraws_and_keeps_later_keystrokes_undrawn() {
    // A paste lands between keystrokes. Its echo comes back ahead of the
    // next key's, so drawing that key at the cursor would put it where the
    // pasted text is about to go.
    let mut session = armed_session();
    session.type_key("s");
    assert_eq!(session.drawn(), "s");

    session.advance(ms(5));
    let _ = session.engine.sent_untracked_input(session.clock);
    // "s" was sent before the paste, so its echo still lands first.
    assert_eq!(session.drawn(), "s");

    session.type_key("x");
    assert_eq!(session.drawn(), "s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    assert_eq!(session.drawn(), "");
    session.remote("foo");
    session.remote("x");
    assert_eq!(session.drawn(), "");
}

#[test]
fn the_setting_gates_everything() {
    let mut session = Session::new();
    session.engine.is_enabled = false;
    session.type_key("l");
    session.remote("l");
    session.type_key("s");

    assert_eq!(session.drawn(), "");
    assert_eq!(session.status(), Status::Disabled);
}

#[test]
fn syntax_highlighting_around_the_echo_still_confirms() {
    // zsh and fish wrap the echoed character in SGR. Treating colour as a
    // screen change would withdraw a correct prediction on every keystroke.
    let mut session = armed_session();
    session.type_key("s");
    session.remote("\x1b[0m\x1b[32ms\x1b[0m");

    assert_eq!(session.drawn(), "s");
    assert_eq!(session.first_standing(), Some(Standing::Confirmed));
}

#[test]
fn terminfo_attribute_reset_around_the_echo_still_confirms() {
    // xterm-family terminfo spells sgr0 as `ESC ( B ESC [ m`.
    let mut session = armed_session();
    session.type_key("s");
    session.remote("\x1b(B\x1b[ms");

    assert_eq!(session.drawn(), "s");
    assert_eq!(session.first_standing(), Some(Standing::Confirmed));
}

#[test]
fn shell_integration_markers_do_not_end_the_run() {
    // cmux's shell integration emits OSC 133 and OSC 7 constantly; they
    // carry no grid content.
    let mut session = armed_session();
    session.type_key("s");
    session.remote("\x1b]133;C\x07s");

    assert_eq!(session.first_standing(), Some(Standing::Confirmed));
}

// Deadlines

#[test]
fn nothing_drawn_means_no_deadline_to_watch() {
    let mut session = armed_session();
    assert_eq!(session.engine.next_expiry(), None);

    session.type_key("s");
    assert!(session.engine.next_expiry().is_some());

    session.remote("x");
    assert_eq!(session.engine.next_expiry(), None);
}

#[test]
fn the_deadline_is_the_oldest_glyph_and_moves_in_on_confirmation() {
    let mut session = armed_session();
    session.type_key_after("s", ms(10));
    let typed_at = session.clock;
    session.type_key_after("t", ms(10));

    // The speculative lifetime of the first glyph, not the second.
    assert_eq!(session.engine.next_expiry(), Some(typed_at + ms(1500)));

    session.remote_after("s", ms(70));
    // A confirmed glyph waits on the shorter presentation hold instead.
    assert_eq!(session.engine.next_expiry(), Some(session.clock + ms(120)));
}

#[test]
fn a_glyph_the_host_never_ticks_still_has_a_deadline_to_tick_at() {
    // The case this exists for: the link dies mid-line, so no output and
    // no frame ever arrives to drive a withdrawal.
    let mut session = armed_session();
    session.type_key("s");
    let deadline = session.engine.next_expiry().expect("a drawn glyph has a deadline");

    session.clock = deadline + ms(1);
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "");
}

// Backspace over glyphs the remote has not echoed yet.
//
// The remote still receives, and echoes, every keystroke: the character,
// then its erase. The overlay drops the glyph at once, and the engine has to
// read that later echo as the confirmation it is rather than as output it
// did not predict.

const BACKSPACE: &str = "\u{7f}";

#[test]
fn backspace_retracts_an_unconfirmed_glyph() {
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("a");
    assert_eq!(session.drawn(), "sa");

    session.type_key(BACKSPACE);
    assert_eq!(session.drawn(), "s");
    assert_eq!(session.live_offsets(), [0]);
    assert_eq!(session.status(), Status::Predicting);

    // Typing continues in the cell the retracted glyph gave back.
    session.type_key("d");
    assert_eq!(session.drawn(), "sd");
    assert_eq!(session.live_offsets(), [0, 1]);
}

#[test]
fn either_backspace_byte_retracts() {
    // Ghostty sends DEL by default and BS when configured to.
    for input in ["\u{7f}", "\u{8}"] {
        let mut session = armed_session();
        session.type_key("s");
        session.type_key("a");
        session.type_key(input);
        assert_eq!(session.drawn(), "s", "{input:?}");
        assert_eq!(session.status(), Status::Predicting, "{input:?}");
    }
}

#[test]
fn the_late_echo_of_a_retracted_glyph_confirms_without_withdrawing() {
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("a");
    session.type_key(BACKSPACE);

    session.remote("s");
    assert_eq!(session.drawn(), "s");
    assert_eq!(session.live_offsets(), [-1]);

    // The remote prints the retracted "a" before it erases it. That cell
    // is the grid's to paint; the overlay must not bring the glyph back.
    // Each echo lands inside the hold of the confirmed "s".
    session.remote_after("a", ms(10));
    assert_eq!(session.drawn(), "s");
    assert_eq!(session.live_offsets(), [-2]);

    session.remote_after("\x08 \x08", ms(10));
    assert_eq!(session.drawn(), "s");
    assert_eq!(session.live_offsets(), [-1]);
    assert_eq!(session.status(), Status::Predicting);

    // Still armed: the next keystroke predicts, and its echo confirms.
    session.type_key("d");
    assert_eq!(session.drawn(), "sd");
    assert_eq!(session.live_offsets(), [-1, 0]);
    session.remote_after("d", ms(10));
    assert_eq!(session.standings(), [Standing::Confirmed, Standing::Confirmed]);
    assert_eq!(session.live_offsets(), [-2, -1]);
}

#[test]
fn an_erase_split_across_reads_keeps_offsets_on_the_live_cursor() {
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("a");
    session.type_key(BACKSPACE);
    session.remote("sa");
    assert_eq!(session.live_offsets(), [-2]);

    session.remote_after("\x08", ms(1));
    assert_eq!(session.live_offsets(), [-1]);
    session.remote_after(" ", ms(1));
    assert_eq!(session.live_offsets(), [-2]);
    session.remote_after("\x08", ms(1));
    assert_eq!(session.live_offsets(), [-1]);
    assert_eq!(session.drawn(), "s");
    assert_eq!(session.status(), Status::Predicting);
}

#[test]
fn every_common_erase_form_confirms_the_retraction() {
    // Tty canonical echo, readline, zsh's line editor, and the forms a
    // terminfo with delete-character or cursor-left emits.
    let erases = [
        "\x08 \x08",
        "\x08\x1b[K",
        "\x08\x1b[0K",
        "\x08\x1b[P",
        "\x08\x1b[1P",
        "\x1b[D\x1b[K",
        "\x1b[1D\x1b[K",
        "\x1b[1D\x1b[P",
    ];
    for erase in erases {
        let mut session = armed_session();
        session.type_key("s");
        session.type_key("a");
        session.type_key(BACKSPACE);
        session.remote(&format!("sa{erase}"));

        let bytes = erase.as_bytes();
        assert_eq!(session.drawn(), "s", "{bytes:?}");
        assert_eq!(session.live_offsets(), [-1], "{bytes:?}");
        assert_eq!(session.status(), Status::Predicting, "{bytes:?}");
    }
}

#[test]
fn syntax_highlighting_around_an_erase_still_confirms() {
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("a");
    session.type_key(BACKSPACE);
    session.remote("s\x1b[31ma\x1b[0m\x08\x1b[K\x1b[32m");

    assert_eq!(session.drawn(), "s");
    assert_eq!(session.status(), Status::Predicting);
}

#[test]
fn retracting_every_glyph_then_retyping_keeps_the_run() {
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("a");
    session.type_key(BACKSPACE);
    session.type_key(BACKSPACE);
    assert_eq!(session.drawn(), "");

    session.type_key("b");
    assert_eq!(session.drawn(), "b");
    assert_eq!(session.live_offsets(), [0]);

    // The erases arrive innermost first, as the remote processed them.
    session.remote("sa\x08 \x08\x08 \x08b");
    assert_eq!(session.drawn(), "b");
    assert_eq!(session.standings(), [Standing::Confirmed]);
    assert_eq!(session.live_offsets(), [-1]);
    assert_eq!(session.status(), Status::Predicting);
}

#[test]
fn backspace_over_confirmed_text_withdraws() {
    // The remote has already drawn "s" and a frame painted it, so erasing
    // it is the remote's business: behave as before and withdraw.
    let mut session = armed_session();
    session.type_key("s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    assert_eq!(session.drawn(), "");

    session.type_key(BACKSPACE);
    assert_eq!(session.drawn(), "");
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn backspace_over_an_echo_not_yet_painted_blanks_it_until_the_erase() {
    // The echo of "s" arrived but no frame has painted it: the overlay
    // still holds it. Dropping it would show a blank, then the grid's
    // "s" for a frame, then the erase. It is blanked instead.
    let mut session = armed_session();
    session.type_key("s");
    session.remote("s");
    assert_eq!(session.standings(), [Standing::Confirmed]);

    session.type_key(BACKSPACE);
    assert_eq!(session.drawn(), "");
    assert_eq!(session.blanks(), [-1]);
    assert_eq!(session.status(), Status::Predicting);

    // The erase lands; the blank stays until a frame shows it.
    session.remote("\x08\x1b[K");
    assert!(session.engine.holds_layout_until_frame());
    session.engine.presented_frame(session.clock);
    assert!(session.engine.glyphs().is_empty());
    assert!(!session.engine.holds_layout_until_frame());
}

#[test]
fn a_layout_hold_with_no_frame_releases_after_the_confirmation_hold() {
    // A host that never reports presented frames (ghostty's IOSurface
    // layer skips the drawable hook frames are counted on) must not keep
    // the overlay frozen on the blanks the erase removed.
    let mut session = armed_session();
    session.type_key("s");
    session.type_key(BACKSPACE);
    session.remote("s");
    session.remote("\x08\x1b[K");
    assert!(session.engine.holds_layout_until_frame());
    let held = session.clock;
    assert_eq!(session.engine.next_expiry(), Some(held + ms(120)));

    let changed_early = session.engine.tick(held + ms(100));
    assert!(!changed_early);
    assert!(session.engine.holds_layout_until_frame());
    let changed_after = session.engine.tick(held + ms(121));
    assert!(changed_after);
    assert!(!session.engine.holds_layout_until_frame());
    assert_eq!(session.engine.next_expiry(), None);
}

#[test]
fn backspace_on_an_empty_line_withdraws() {
    let mut session = armed_session();
    session.advance(ms(5));
    session.engine.presented_frame(session.clock);
    assert_eq!(session.drawn(), "");

    session.type_key(BACKSPACE);
    assert_eq!(session.status(), Status::Listening);

    session.type_key("s");
    assert_eq!(session.drawn(), "");
}

#[test]
fn backspace_at_a_password_prompt_shows_nothing() {
    let mut session = armed_session();
    session.remote("\r\n[sudo] password for leo: ");

    for character in ["h", "u", "n", BACKSPACE, "t", "e", BACKSPACE, "r", "2"] {
        session.type_key(character);
        assert_eq!(session.drawn(), "");
    }
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn unexpected_output_after_a_retraction_withdraws() {
    // Anything but the character and one of the recognised erases means
    // the remote is not a line editor doing what we modelled.
    let outcomes = [
        // A different character where the retracted one was expected.
        "sx",
        // The erase with no echo of the character first.
        "s\x08 \x08",
        // A redraw of the whole line.
        "sa\r\x1b[K$ s",
        // Two cells erased for one keystroke.
        "sa\x1b[2D\x1b[K",
        // An erase that stops halfway and prints something else.
        "sa\x08x",
    ];
    for outcome in outcomes {
        let mut session = armed_session();
        session.type_key("s");
        session.type_key("a");
        session.type_key(BACKSPACE);
        session.type_key("d");
        assert_eq!(session.drawn(), "sd");

        session.remote(outcome);
        let bytes = outcome.as_bytes();
        assert_eq!(session.drawn(), "", "{bytes:?}");
        assert_eq!(session.status(), Status::Listening, "{bytes:?}");
    }
}

#[test]
fn a_remote_backspace_with_nothing_retracted_still_withdraws() {
    // Moving back over echoed text is fine as long as the remote prints
    // it again; printing something else there is a redraw.
    let mut session = armed_session();
    session.type_key("s");
    session.remote("\x08x");
    assert_eq!(session.drawn(), "");
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn an_undrawn_erase_still_sets_the_deadline_for_what_is_drawn() {
    // The erase is what expires first, and expiring it withdraws "d".
    // A deadline read off drawn glyphs alone would leave "d" drawn at an
    // offset that assumes the erase, a second past when it gave up.
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("a");
    session.type_key(BACKSPACE);
    let erased_at = session.clock;
    session.remote("sa");
    session.type_key_after("d", Duration::from_secs(1));
    assert_eq!(session.drawn(), "d");

    let deadline = session.engine.next_expiry().expect("a drawn glyph has a deadline");
    assert_eq!(deadline, erased_at + ms(1500));

    session.clock = deadline + ms(1);
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "");
}

#[test]
fn unmodelled_erases_do_not_suspend_prediction() {
    // A shell that repaints the whole line on Backspace is doing nothing
    // wrong; withdrawing is enough, and counting it would suspend
    // prediction after a few corrections.
    let mut session = armed_session();
    for _ in 0..6 {
        session.type_key("s");
        session.type_key("a");
        session.type_key(BACKSPACE);
        assert_eq!(session.drawn(), "s");
        session.remote("sa\r\x1b[K$ s");
        assert_eq!(session.drawn(), "");
        assert_ne!(session.status(), Status::Suspended);
        // Re-arm for the next cycle, once the dropped keystrokes' echo
        // could no longer be in flight.
        session.advance(ms(300));
        session.type_key("l");
        session.remote("l");
        session.type_key("l");
        session.remote("l");
        session.advance(ms(5));
        session.engine.presented_frame(session.clock);
    }
    assert_eq!(session.status(), Status::Predicting);
}

#[test]
fn an_echo_that_moves_the_cursor_under_a_drawn_glyph_asks_for_a_redraw() {
    // "a" goes out before the run arms, so it is never drawn; "b" is.
    // The echo of "a" changes nothing drawn but moves the cursor "b" is
    // measured from, and the host re-anchors only when asked.
    let mut session = Session::new();
    session.type_key("k");
    session.remote("k");
    session.type_key("l");
    session.type_key_after("a", ms(5));
    session.remote("l");
    session.type_key_after("b", ms(5));
    assert_eq!(session.live_offsets(), [1]);

    session.advance(ms(10));
    let redraw = session.engine.observed_output(b"a", session.clock);
    assert!(redraw);
    assert_eq!(session.live_offsets(), [0]);
}

#[test]
fn an_erase_the_remote_never_sends_is_withdrawn() {
    let mut session = armed_session();
    session.type_key("s");
    session.type_key("a");
    session.type_key(BACKSPACE);
    session.remote("sa");
    session.type_key_after("d", ms(1));
    assert_eq!(session.drawn(), "sd");

    session.advance(ms(1501));
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "");
}

#[test]
fn steady_typing_after_a_paste_predicts_again_without_a_pause() {
    // An unmodelled key (here a paste) withdraws, and output stays untracked
    // for two round trips. Keys typed in that window used to push it out
    // again, so typing faster than one key per two round trips never
    // predicted until a pause. They are now tracked: while the paste's own
    // output may still be printing their echoes are ambiguous, and after
    // that the first one closes the window. Every echo comes 150 ms after
    // its key, and keys are 100 ms apart, beyond the coalescing gap.
    let mut session = Session::new();
    for key in ["l", "s", "a", "b"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.advance(ms(100));
    let _ = session.engine.sent_untracked_input(session.clock);
    session.type_key_after("c", ms(100));
    assert_eq!(session.drawn(), "");
    session.remote_after("pasted", ms(50));
    session.type_key_after("d", ms(50));
    assert_eq!(session.drawn(), "");
    session.remote_after("c", ms(50));
    session.type_key_after("e", ms(50));
    session.remote_after("d", ms(50));
    session.engine.presented_frame(session.clock);
    session.type_key_after("f", ms(50));
    session.remote_after("e", ms(50));
    session.type_key_after("g", ms(50));
    session.remote_after("f", ms(50));
    session.engine.presented_frame(session.clock);
    // The old window would still be open: every key pushed it 350 ms out.
    session.type_key_after("h", ms(0));
    assert!(
        session.drawn().ends_with('h'),
        "drawn {:?}, status {:?}",
        session.drawn(),
        session.status()
    );
}

#[test]
fn steady_typing_after_backspace_predicts_again_without_a_pause() {
    // The same after Backspace over echoed text, whose echo may redraw the
    // rest of the line.
    let mut session = Session::new();
    for key in ["l", "s", "a", "b"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("\x7f", ms(100));
    session.type_key_after("c", ms(100));
    session.remote_after("\x08\x1b[K", ms(50));
    for (typed, echoed) in [("d", "c"), ("e", "d"), ("f", "e"), ("g", "f")] {
        session.type_key_after(typed, ms(50));
        session.remote_after(echoed, ms(50));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("h", ms(50));
    assert!(
        session.drawn().ends_with('h'),
        "drawn {:?}, status {:?}",
        session.drawn(),
        session.status()
    );
}

#[test]
fn a_frame_after_a_glyph_aged_out_asks_for_a_redraw() {
    // The host redraws only when an engine call says something changed. A
    // glyph whose echo never came is withdrawn at the first call after its
    // lifetime; when that call is a presented frame, it must say so, or the
    // stale glyph stays on screen until the next keystroke or output.
    let mut session = armed_session();
    session.type_key("x");
    assert_eq!(session.drawn(), "x");
    session.advance(Duration::from_secs(5));
    assert!(session.engine.presented_frame(session.clock));
    assert_eq!(session.drawn(), "");
}

#[test]
fn output_after_a_contradicted_prediction_does_not_re_arm_by_matching_new_keys() {
    // A wrong guess means the remote printed something nobody predicted, such
    // as a prompt redraw, and more of it may follow. Until it settles, output
    // that happens to match a key typed since proves nothing about echo, so it
    // must not re-arm prediction for the key after it.
    let mut session = Session::new();
    for key in ["l", "s", "a", "b"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("q", ms(100));
    session.remote_after("Z", ms(20));
    for key in ["y", "z"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(80));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("w", ms(50));
    assert!(
        !session.drawn().contains('w'),
        "drawn {:?}, status {:?}",
        session.drawn(),
        session.status()
    );
}

#[test]
fn an_echo_sooner_than_half_the_round_trip_does_not_misalign_the_queue() {
    // Half the measured round trip is typical, not a floor. When the link
    // speeds up, a tracked key's echo can come sooner; taking it for an older
    // key's echo would match every later echo to the wrong key and draw the
    // next glyph cells away from the cursor.
    let mut session = Session::new();
    for key in ["l", "s", "q", "r"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("\x7f", ms(100));
    session.type_key_after("a", ms(100));
    for (echoed, next) in [("a", "b"), ("b", "c"), ("c", "a"), ("a", "b")] {
        session.remote_after(echoed, ms(40));
        session.type_key_after(next, ms(60));
    }
    session.remote_after("b", ms(40));
    session.type_key_after("z", ms(10));
    assert!(
        !session.drawn().contains('z'),
        "drawn {:?}, status {:?}",
        session.drawn(),
        session.status()
    );
}

#[test]
fn output_before_an_opaque_period_ends_is_not_taken_for_echo_when_the_window_would_close() {
    // A contradicted guess keeps output opaque for a settle period from the
    // contradiction, which can end after the untracked window from the key
    // itself. Redraw text in between must not confirm keys typed since.
    let mut session = Session::new();
    for key in ["l", "s", "a", "b"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("q", ms(100));
    session.remote_after("Z", ms(120));
    session.type_key_after("y", ms(80));
    session.type_key_after("z", ms(100));
    session.remote_after("yz", ms(60));
    session.type_key_after("w", ms(20));
    assert!(
        !session.drawn().contains('w'),
        "drawn {:?}, status {:?}",
        session.drawn(),
        session.status()
    );
}

#[test]
fn a_contradicted_rewrite_does_not_re_arm_by_matching_new_keys() {
    // The same as a contradicted guess, when the remote first moved back over
    // text it echoed and then printed something other than that text.
    let mut session = Session::new();
    for key in ["l", "s", "a", "b"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("q", ms(100));
    session.remote_after("\x08Z", ms(20));
    for key in ["y", "z"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(80));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("w", ms(50));
    assert!(
        !session.drawn().contains('w'),
        "drawn {:?}, status {:?}",
        session.drawn(),
        session.status()
    );
}

#[test]
fn retyping_the_character_a_backspace_erased_cannot_leave_a_key_unechoed() {
    // Backspace and the same character again can reach the line editor in one
    // read, however far apart they were sent: together they change nothing,
    // so nothing comes back for either. Had the character been tracked, it
    // would wait for an echo that never comes, and the next keys' echoes would
    // confirm the wrong entries.
    let mut session = Session::new();
    for key in ["l", "s", "a", "b"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("\x7f", ms(100));
    session.type_key_after("b", ms(100));
    session.type_key_after("b", ms(300));
    session.type_key_after("b", ms(100));
    session.remote_after("b", ms(50));
    session.remote_after("b", ms(100));
    session.type_key_after("z", ms(50));
    let glyphs = session.engine.glyphs();
    let z = glyphs.iter().find(|glyph| glyph.character == b'z');
    assert!(
        z.is_none_or(|glyph| glyph.offset == 0),
        "drawn {:?} at {:?}",
        session.drawn(),
        session.live_offsets()
    );
}

#[test]
fn a_rewind_past_the_echoed_text_does_not_re_arm_by_matching_new_keys() {
    // A cursor move further back than anything echoed is a redraw too, and
    // what it prints next is no more an echo than any other redraw's text.
    let mut session = Session::new();
    for key in ["l", "s", "a", "b"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("q", ms(100));
    session.remote_after("\x1b[5D", ms(20));
    for key in ["y", "z"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(80));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("w", ms(50));
    assert!(
        !session.drawn().contains('w'),
        "drawn {:?}, status {:?}",
        session.drawn(),
        session.status()
    );
}

#[test]
fn a_redraw_with_only_held_confirmations_does_not_re_arm_by_matching_new_keys() {
    // Output nobody typed while the queue holds only echoed glyphs waiting for
    // their frame withdraws with no keys in flight. It is a redraw all the
    // same, and its text must not confirm keys typed after it.
    let mut session = Session::new();
    for key in ["l", "s", "a", "b"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(150));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("q", ms(100));
    session.remote_after("q", ms(150));
    session.remote_after("Z", ms(5));
    for key in ["y", "z"] {
        session.type_key_after(key, ms(100));
        session.remote_after(key, ms(80));
        session.engine.presented_frame(session.clock);
    }
    session.type_key_after("w", ms(50));
    assert!(
        !session.drawn().contains('w'),
        "drawn {:?}, status {:?}",
        session.drawn(),
        session.status()
    );
}

#[test]
fn concealed_echo_never_draws_a_predicted_glyph() {
    // `printf '\033[8m'; cat` on a slow link: the remote echoes every key
    // concealed, and its echoes confirm the keys, but a predicted glyph would
    // print in the clear what the remote hides.
    let mut session = armed_session();
    session.remote("\x1b[8m");
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        assert_eq!(session.drawn(), "", "status {:?}", session.status());
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    assert_eq!(session.drawn(), "", "status {:?}", session.status());
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn turning_conceal_on_withdraws_what_is_drawn() {
    let mut session = armed_session();
    session.type_key("x");
    assert_eq!(session.drawn(), "x");
    session.remote("\x1b[1;8m");
    assert_eq!(session.drawn(), "");
}

#[test]
fn revealing_text_predicts_again() {
    let mut session = armed_session();
    session.remote("\x1b[8m");
    session.type_key("q");
    session.remote("q");
    session.remote("\x1b[28m");
    session.engine.presented_frame(session.clock);
    session.type_key("w");
    assert_eq!(session.drawn(), "w", "status {:?}", session.status());
}

#[test]
fn colour_number_eight_is_not_conceal() {
    // Colour index 8 and a truecolour prompt longer than the parameter cap.
    let mut session = armed_session();
    session.remote("\x1b[38;5;8m\x1b[48;2;8;28;8;38;2;255;255;255m\x1b[38:5:8m");
    session.type_key("x");
    assert_eq!(session.drawn(), "x", "status {:?}", session.status());
}

#[test]
fn concealment_survives_missed_output() {
    // A resize or a replaced screen: the terminal still conceals what it
    // prints, so echoes after it must not arm prediction.
    let mut session = armed_session();
    session.remote("\x1b[8m");
    session.engine.missed_output(session.clock);
    session.advance(ms(2_000));
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    assert_eq!(session.drawn(), "", "status {:?}", session.status());
}

#[test]
fn a_replay_read_after_missed_output_sets_concealment() {
    // The host passes the bytes that replaced the screen after missed output;
    // with nothing in flight they only set modes.
    let mut session = armed_session();
    session.engine.missed_output(session.clock);
    session.remote("$ secret: \x1b[8m");
    session.advance(ms(2_000));
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    assert_eq!(session.drawn(), "", "status {:?}", session.status());
    session.remote("\x1b[0m\r\n$ ");
    session.advance(ms(2_000));
    session.type_key("l");
    session.remote("l");
    session.type_key("s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    session.type_key("x");
    assert_eq!(session.drawn(), "x", "status {:?}", session.status());
}

#[test]
fn a_cursor_restore_after_missed_output_conceals_again() {
    let mut session = armed_session();
    session.remote("\x1b[8m\x1b7\x1b[0m");
    session.engine.missed_output(session.clock);
    session.remote("\x1b8");
    session.advance(ms(2_000));
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    assert_eq!(session.drawn(), "", "status {:?}", session.status());
}

#[test]
fn a_csi_cursor_restore_conceals_again() {
    let mut session = armed_session();
    session.remote("\x1b[8m\x1b[s\x1b[0m\x1b[u");
    session.advance(ms(2_000));
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    assert_eq!(session.drawn(), "", "status {:?}", session.status());
}

#[test]
fn a_full_screen_program_that_exits_into_a_concealing_pen_predicts_nothing() {
    let mut session = armed_session();
    session.remote("\x1b[8m\x1b[?1049h\x1b[0m\x1b[H\x1b[2Jmenu\x1b[?1049l");
    session.advance(ms(2_000));
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    assert_eq!(session.drawn(), "", "status {:?}", session.status());
}

fn conceals_after(output: &str) -> String {
    let mut session = armed_session();
    session.remote(output);
    session.advance(ms(2_000));
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    format!("drawn {:?}, status {:?}", session.drawn(), session.status())
}

#[test]
fn a_save_on_the_alternate_screen_keeps_the_primary_screens_saved_conceal_state() {
    let result = conceals_after("\x1b[8m\x1b[?1049h\x1b[0m\x1b7\x1b8\x1b[?1049l");
    assert!(result.starts_with("drawn \"\""), "{result}");
}

#[test]
fn a_save_and_restore_inside_a_mode_list_conceal_again() {
    let result = conceals_after("\x1b[8m\x1b[?1048;25h\x1b[0m\x1b[?1048;25l");
    assert!(result.starts_with("drawn \"\""), "{result}");
}

#[test]
fn a_save_in_a_mode_list_past_the_parameter_cap_conceals_again() {
    let result = conceals_after("\x1b[8m\x1b[?25;25;25;25;1048h\x1b[0m\x1b[?1048l");
    assert!(result.starts_with("drawn \"\""), "{result}");
}

#[test]
fn an_sgr_pop_inside_a_cursor_detour_withdraws_what_is_drawn() {
    let mut session = armed_session();
    session.remote("\x1b[8m\x1b[#{\x1b[0m");
    session.advance(ms(2_000));
    session.type_key("l");
    session.remote("l");
    session.type_key("s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    session.type_key("x");
    assert_eq!(session.drawn(), "x", "status {:?}", session.status());
    session.remote("\x1b7\x1b[#}");
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_soft_reset_reveals_text() {
    let mut session = armed_session();
    session.remote("\x1b[8m\x1b[!p");
    session.advance(ms(2_000));
    session.type_key("l");
    session.remote("l");
    session.type_key("s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    session.type_key("x");
    assert_eq!(session.drawn(), "x", "status {:?}", session.status());
}

#[test]
fn a_restore_after_missed_output_that_left_a_full_screen_program_conceals() {
    // The lost output left the alternate screen, and may have saved any pen:
    // the next restore cannot be taken as revealing.
    let mut session = armed_session();
    session.remote("\x1b[8m\x1b7\x1b[0m\x1b[?1049h\x1b7");
    session.engine.missed_output(session.clock);
    session.engine.seed_alternate_screen(false);
    let result = conceals_after_more(&mut session, "\x1b8");
    assert!(result.starts_with("drawn \"\""), "{result}");
}

#[test]
fn a_save_seen_after_missed_output_restores_exactly() {
    let mut session = armed_session();
    session.engine.missed_output(session.clock);
    session.engine.seed_alternate_screen(false);
    session.remote("\x1b7\x1b8");
    session.advance(ms(2_000));
    session.type_key("l");
    session.remote("l");
    session.type_key("s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    session.type_key("x");
    assert_eq!(session.drawn(), "x", "status {:?}", session.status());
}

fn conceals_after_more(session: &mut Session, output: &str) -> String {
    session.remote(output);
    session.advance(ms(2_000));
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    format!("drawn {:?}, status {:?}", session.drawn(), session.status())
}

#[test]
fn a_control_inside_an_sgr_does_not_hide_the_conceal() {
    // `ESC [ 8 BEL m`: the terminal rings, then completes SGR 8.
    let result = conceals_after("\x1b[8\x07m");
    assert!(result.starts_with("drawn \"\""), "{result}");
}

#[test]
fn a_screen_switch_past_the_tracked_modes_still_counts() {
    let mut list = String::from("\x1b[?");
    for _ in 0..16 {
        list.push_str("1048;");
    }
    list.push_str("47h");
    let mut session = armed_session();
    session.remote(&list);
    assert_eq!(session.status(), Status::AlternateScreen);
}

#[test]
fn a_resize_keeps_an_ordinary_cursor_restore_visible() {
    // A resize loses no output, so a repaint's save and restore after it
    // carries the visible pen it saved.
    let mut session = armed_session();
    session.engine.layout_changed(session.clock);
    let result = conceals_after_more(&mut session, "\x1b7\x1b8");
    assert!(result.starts_with("drawn \"e\""), "{result}");
}

#[test]
fn a_resize_keeps_a_concealing_save() {
    let mut session = armed_session();
    session.remote("\x1b[8m\x1b7\x1b[0m");
    session.engine.layout_changed(session.clock);
    let result = conceals_after_more(&mut session, "\x1b8");
    assert!(result.starts_with("drawn \"\""), "{result}");
}

#[test]
fn a_resize_withdraws_what_is_drawn() {
    let mut session = armed_session();
    session.advance(ms(2_000));
    for key in ["h", "u", "n", "t"] {
        session.type_key(key);
        session.remote(key);
        session.engine.presented_frame(session.clock);
    }
    session.type_key("e");
    assert_eq!(session.drawn(), "e");
    session.engine.layout_changed(session.clock);
    assert_eq!(session.drawn(), "");
}

/// A shell at `prompt` whose line editor echoed `ls`: the prompt is known.
fn session_at_prompt(prompt: &str) -> Session {
    let mut session = Session::new();
    session.remote(prompt);
    session.advance(ms(500));
    session.type_key("l");
    session.remote("l");
    session.type_key("s");
    session.remote("s");
    session.engine.presented_frame(session.clock);
    session
}

#[test]
fn the_first_key_at_a_known_prompt_draws_with_the_press() {
    // Return's answer ends at the prompt the line editor echoed after: the
    // next command's first key shows at once, not two echoes later.
    let mut session = session_at_prompt("$ ");
    session.type_key("\r");
    session.remote("\r\nCargo.toml  src\r\n$ ");
    session.advance(ms(400));
    session.type_key("g");
    assert_eq!(session.status(), Status::Predicting);
    assert_eq!(session.drawn(), "g");
    session.type_key("i");
    assert_eq!(session.drawn(), "gi");
    session.remote("g");
    session.remote("i");
    session.engine.presented_frame(session.clock);
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_styled_prompt_with_mode_and_clear_sequences_is_known_again() {
    // zsh: CR, SGR resets, clear below, a coloured prompt, clear right,
    // bracketed paste on, and shell-integration marks.
    let prompt = "\r\x1b[0m\x1b[27m\x1b[24m\x1b[J\x1b]133;A\x07\x1b[32m~/cmux\x1b(B\x1b[m % \x1b[K\x1b[?2004h";
    let mut session = session_at_prompt(prompt);
    session.type_key("\r");
    session.remote(&format!("\x1b[?2004l\r\r\nok\r\n{prompt}"));
    session.advance(ms(400));
    session.type_key("g");
    assert_eq!(session.drawn(), "g");
}

#[test]
fn a_password_prompt_after_a_known_prompt_never_displays_a_typed_character() {
    let mut session = session_at_prompt("$ ");
    session.type_key("\r");
    session.remote("\r\n[sudo] password for leo: ");
    for character in ["h", "u", "n", "t", "e", "r", "2"] {
        session.type_key(character);
        assert_eq!(session.drawn(), "");
    }
    assert_eq!(session.status(), Status::Listening);
}

#[test]
fn a_prompt_that_answers_an_older_key_keeps_the_two_echo_rule() {
    // A key typed before Return's answer arrived is still on its way: the
    // prompt does not answer it, so nothing arms.
    let mut session = session_at_prompt("$ ");
    session.type_key("\r");
    session.type_key("g");
    session.remote("\r\n$ ");
    session.advance(ms(400));
    session.type_key("i");
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_row_the_engine_cannot_read_is_never_a_known_prompt() {
    // The cursor moved after the prompt text (a right prompt drawn, then a
    // jump back): where it stands is not known.
    let mut session = session_at_prompt("$ ");
    session.type_key("\r");
    session.remote("\r\n$ \x1b[70Cmain\x1b[74D");
    session.advance(ms(400));
    session.type_key("g");
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_full_screen_program_never_arms_at_a_known_prompt() {
    let mut session = session_at_prompt("$ ");
    session.type_key("\r");
    session.remote("\x1b[?1049h\r\n$ ");
    session.advance(ms(400));
    session.type_key("j");
    assert_eq!(session.drawn(), "");
}

#[test]
fn return_typed_behind_a_barrier_still_arms_at_the_prompt_it_brings_back() {
    // A glyph in flight, Left (a barrier), then Return behind it: the remote
    // reads them in order, so the prompt after Return answers all three.
    let mut session = session_at_prompt("\r\n$ ");
    session.type_key("x");
    assert_eq!(session.drawn(), "x");
    session.type_key("\x1b[D");
    session.type_key("\r");
    session.remote("x");
    session.remote("\x08");
    session.remote("\r\nx: command not found\r\n$ ");
    session.advance(ms(400));
    session.type_key("g");
    assert_eq!(session.drawn(), "g");
}

#[test]
fn a_run_that_arms_late_in_the_line_still_learns_the_prompt() {
    // The first keys' echoes come back ambiguous (an untracked key was in
    // flight), so the run arms only near the end of the command; the prompt
    // the line started at is still the one learned.
    let mut session = Session::new();
    session.remote("$ ");
    session.advance(ms(500));
    session.type_key("\x1b[I");
    for character in ["e", "c", "h", "o"] {
        session.type_key_after(character, ms(140));
    }
    for character in ["e", "c", "h", "o"] {
        session.remote_after(character, ms(140));
    }
    session.advance(ms(1_000));
    for character in [" ", "h", "i"] {
        session.type_key(character);
        session.remote(character);
    }
    session.engine.presented_frame(session.clock);
    session.type_key("\r");
    session.remote("\r\nhi\r\n$ ");
    session.advance(ms(400));
    session.type_key("g");
    assert_eq!(session.drawn(), "g");
}

#[test]
fn a_pause_inside_a_command_does_not_learn_the_line_so_far_as_a_prompt() {
    // Typing `gi`, a pause long enough for every echo to land, then `t`: the
    // row `$ gi` is not a prompt, so a Return answered with it arms nothing.
    let mut session = session_at_prompt("$ ");
    session.type_key("\r");
    session.remote("\r\n$ ");
    session.advance(ms(400));
    for character in ["g", "i"] {
        session.type_key(character);
        session.remote(character);
    }
    session.engine.presented_frame(session.clock);
    session.advance(ms(400));
    for character in ["t", " "] {
        session.type_key(character);
        session.remote(character);
    }
    session.engine.presented_frame(session.clock);
    session.type_key("\x03");
    session.remote("^C\r\n$ gi");
    session.advance(ms(400));
    session.type_key("x");
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_layout_change_after_the_first_prompt_still_learns_it() {
    // The phone lays the surface out after the shell's first prompt arrived.
    let mut session = Session::new();
    session.remote("$ ");
    session.engine.layout_changed(session.clock);
    session.advance(ms(600));
    for character in ["l", "s"] {
        session.type_key(character);
        session.remote(character);
    }
    session.engine.presented_frame(session.clock);
    session.type_key("\r");
    session.remote("\r\nCargo.toml\r\n$ ");
    session.advance(ms(400));
    session.type_key("g");
    assert_eq!(session.drawn(), "g");
}

// The link redialing (`set_link_held`): Leo, 2026-11-30, "it doesn't hide
// hitches well enough". Keys typed while the phone redials its Mac are held
// by the session and sent on the new connection; their glyphs stay drawn.

#[test]
fn keys_typed_while_the_link_redials_show_at_once_and_stay_drawn() {
    let mut session = armed_session();
    session.engine.set_link_held(true, session.clock);
    session.type_key("g");
    session.type_key("i");
    session.type_key("t");
    assert_eq!(session.drawn(), "git");

    // Past the stalled-echo lifetime (1.5 s), still drawn: the link is down,
    // not the key swallowed.
    session.advance(ms(5_000));
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "git");
    assert_eq!(session.status(), Status::Predicting);
}

#[test]
fn held_glyphs_go_at_the_sessions_key_hold() {
    let mut session = armed_session();
    session.engine.set_link_held(true, session.clock);
    session.type_key("x");
    let typed_at = session.clock;
    assert_eq!(session.engine.next_expiry(), Some(typed_at + ms(10_000)));
    session.advance(ms(10_001));
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "");
}

#[test]
fn glyphs_in_flight_when_the_link_drops_stay_drawn() {
    let mut session = armed_session();
    session.type_key("a");
    session.engine.set_link_held(true, session.clock + ms(1));
    session.advance(ms(3_000));
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "a");
}

#[test]
fn the_held_keys_echo_after_the_link_returns_confirms_them_without_counting_the_stall() {
    let mut session = armed_session();
    let before = session.engine.observed_echo_latency().unwrap();
    session.engine.set_link_held(true, session.clock);
    session.type_key("o");
    session.type_key("k");
    session.advance(ms(4_000));
    session.engine.set_link_held(false, session.clock);
    assert_eq!(session.drawn(), "ok");

    session.remote("o");
    session.remote("k");
    assert_eq!(session.first_standing(), Some(Standing::Confirmed));
    let after = session.engine.observed_echo_latency().unwrap();
    assert!(after < before * 2, "a 4 s outage is not a round trip: {before:?} -> {after:?}");

    session.advance(ms(5));
    session.engine.presented_frame(session.clock);
    assert_eq!(session.drawn(), "");
    // Still armed: the next key shows at once.
    session.type_key("!");
    assert_eq!(session.drawn(), "!");
}

#[test]
fn after_the_link_returns_an_unanswered_key_ages_out_as_before() {
    let mut session = armed_session();
    session.engine.set_link_held(true, session.clock);
    session.type_key("z");
    session.advance(ms(4_000));
    session.engine.set_link_held(false, session.clock);
    session.advance(ms(1_400));
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "z");
    session.advance(ms(200));
    session.engine.tick(session.clock);
    assert_eq!(session.drawn(), "");
}

#[test]
fn a_dropped_key_while_held_withdraws_its_glyph() {
    let mut session = armed_session();
    session.engine.set_link_held(true, session.clock);
    session.type_key("q");
    session.advance(ms(2_000));
    session.engine.missed_output(session.clock);
    assert_eq!(session.drawn(), "");
}
