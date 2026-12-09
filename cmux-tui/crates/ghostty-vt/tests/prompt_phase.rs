//! The OSC 133 prompt phase of a terminal rebuilt from a replay, which
//! carries no marks (docs/program-resume.md, Restore).

use ghostty_vt::{Callbacks, Terminal};

/// A terminal rebuilt from another parser's replay has no OSC 133 marks
/// (the replay carries none): the prompt phase the host handed over is
/// restored, and the next mark in the output replaces it. Without it a new
/// shell's prompt drawn before the daemon attached read as unmarked, and a
/// crash resume was never typed (docs/program-resume.md).
#[test]
fn a_restored_prompt_phase_marks_a_replayed_prompt_until_the_next_mark() {
    let mut source = Terminal::new(20, 5, 1000, Callbacks::default()).unwrap();
    source.vt_write(b"\x1b]133;A\x07$ \x1b]133;B\x07");
    assert!(source.prompt_is_marked());
    let replay = source.vt_replay().unwrap();
    let mut target = Terminal::new(20, 5, 1000, Callbacks::default()).unwrap();
    target.vt_write(&replay.into_self_contained_bytes());
    assert!(!target.prompt_is_marked(), "the replay carries no mark");
    assert!(!source.prompt_phase_is_restored(), "a mark it read is no restore");
    target.restore_prompt_phase(true);
    assert!(target.prompt_is_marked());
    target.vt_write(b"rm -rf build");
    assert!(target.prompt_phase_is_restored(), "typed text after a restore has no input mark");
    assert!(target.latest_input_text(0).is_none_or(|text| text.trim().is_empty()));
    target.vt_write(b"\r\n\x1b]133;C\x07");
    assert!(!target.prompt_is_marked(), "a command start replaces it");
    assert!(!target.prompt_phase_is_restored(), "and is a real mark");
    target.restore_prompt_phase(false);
    assert!(!target.prompt_is_marked());
}

/// A terminal that replaces another with a replay of the same stream (the
/// host's answer to a resize) keeps the prompt the shell sits at marked.
#[test]
fn a_replacement_carries_the_prompt_phase_of_the_terminal_it_replaces() {
    let mut live = Terminal::new(20, 5, 1000, Callbacks::default()).unwrap();
    live.vt_write(b"\x1b]133;A\x07$ \x1b]133;B\x07");
    let replay = live.vt_replay().unwrap().into_self_contained_bytes();
    let mut replacement = Terminal::new(30, 5, 1000, Callbacks::default()).unwrap();
    replacement.vt_write(&replay);
    assert!(!replacement.prompt_is_marked(), "the replay carries no mark");
    replacement.carry_prompt_phase_from(&live);
    assert!(replacement.prompt_is_marked());
    assert!(replacement.prompt_phase_is_restored(), "the replay dropped the input marks");
    replacement.vt_write(b"\x1b]133;A\x07$ ");
    assert!(!replacement.prompt_phase_is_restored());
}
