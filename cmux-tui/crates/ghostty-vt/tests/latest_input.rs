//! `Terminal::latest_input_text` reads the input of the command the shell
//! just started: the agent resume offer takes its program word from it and
//! command history records it (cmux-tui-core shell_history.rs).

use ghostty_vt::{Callbacks, Terminal};

const ROWS: u32 = 8;

/// One prompt (`A`), its input start (`B`) and the typed line, echoed.
fn prompt_and_input(term: &mut Terminal, line: &str) {
    term.vt_write(b"\x1b]133;A\x07cmux in ~ \xce\xbb \x1b]133;B\x07");
    term.vt_write(line.as_bytes());
}

/// After `clear` the earlier command's input row sits right above the next
/// prompt (the cleared screen went to the scrollback), so both rows hold
/// input cells. The command that starts is the one on the newest prompt:
/// `agy`, not `export PATH=...; clear` and the prompt text between them.
#[test]
fn the_input_after_clear_is_only_the_newest_prompts() {
    let mut term = Terminal::new(60, 6, 1000, Callbacks::default()).unwrap();
    prompt_and_input(&mut term, "export PATH=\"/tmp/bin:$PATH\"; clear");
    term.vt_write(b"\r\n\x1b]133;C\x07\x1b[H\x1b[2J\x1b]133;D;0\x07");
    prompt_and_input(&mut term, "agy");
    term.vt_write(b"\r\n\x1b]133;C\x07");
    assert_eq!(term.latest_input_text(ROWS).as_deref(), Some("agy"));
}

/// Two commands with no output between them: the second prompt's input
/// only.
#[test]
fn the_input_is_only_the_newest_prompts_when_rows_touch() {
    let mut term = Terminal::new(60, 6, 1000, Callbacks::default()).unwrap();
    prompt_and_input(&mut term, "true");
    term.vt_write(b"\r\n\x1b]133;C\x07\x1b]133;D;0\x07");
    prompt_and_input(&mut term, "agy --chat");
    term.vt_write(b"\r\n\x1b]133;C\x07");
    assert_eq!(term.latest_input_text(ROWS).as_deref(), Some("agy --chat"));
}

/// A command typed over two rows (a continuation prompt) is read whole, from
/// its first prompt row.
#[test]
fn a_continued_command_is_read_from_its_first_row() {
    let mut term = Terminal::new(60, 6, 1000, Callbacks::default()).unwrap();
    prompt_and_input(&mut term, "agy \\");
    term.vt_write(b"\r\n\x1b]133;A;k=s\x07> \x1b]133;B\x07--chat");
    term.vt_write(b"\r\n\x1b]133;C\x07");
    let input = term.latest_input_text(ROWS).unwrap_or_default();
    assert!(input.starts_with("agy \\"), "{input:?}");
    assert!(input.ends_with("--chat"), "{input:?}");
}
