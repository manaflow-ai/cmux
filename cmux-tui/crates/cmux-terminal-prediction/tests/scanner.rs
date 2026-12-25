//! Port of classic cmux's `TerminalOutputScannerTests.swift`.

use cmux_terminal_prediction::OutputSignal::{
    AlternateScreen, ClearAtCursor, Concealed, CursorLeft, CursorLeftBy, Disruptive, Ignorable,
    Printable,
};
use cmux_terminal_prediction::{OutputSignal, OutputSkim, TerminalOutputScanner};

fn scan_chunks(chunks: &[&str]) -> Vec<OutputSignal> {
    let mut scanner = TerminalOutputScanner::new();
    chunks.iter().flat_map(|chunk| scanner.scan(chunk.as_bytes())).collect()
}

fn scan(text: &str) -> Vec<OutputSignal> {
    scan_chunks(&[text])
}

#[test]
fn printable_bytes_report_as_themselves() {
    assert_eq!(scan("ab"), [Printable(0x61), Printable(0x62)]);
}

#[test]
fn control_bytes_move_the_screen() {
    assert_eq!(scan("\r\n\x07\t"), [Disruptive, Disruptive, Disruptive, Disruptive]);
}

#[test]
fn style_changes_carry_no_grid_content() {
    assert_eq!(scan("\x1b[32m"), [Ignorable]);
    assert_eq!(scan("\x1b[0;1;38;5;214m"), [Ignorable]);
}

#[test]
fn operating_system_commands_are_ignorable_with_either_terminator() {
    assert_eq!(scan("\x1b]133;D;0\x07"), [Ignorable]);
    assert_eq!(scan("\x1b]7;file:///home/dev\x1b\\"), [Ignorable]);
}

#[test]
fn an_escape_ends_a_string_sequence_and_starts_the_next_one() {
    // Ghostty leaves any string sequence at the first ESC and parses what
    // follows as a new sequence. A scanner still inside the string would
    // miss the echoes, prompts and screen changes ghostty applies.
    assert_eq!(
        scan("\x1b]0;title\x1bx more\x07"),
        [
            Disruptive,
            Printable(0x20),
            Printable(0x6D),
            Printable(0x6F),
            Printable(0x72),
            Printable(0x65),
            Disruptive,
        ]
    );
    assert_eq!(
        scan("\x1b_x\x1b[31m hi\x1b[?1049h"),
        [Ignorable, Printable(0x20), Printable(0x68), Printable(0x69), AlternateScreen(true)]
    );
}

#[test]
fn eight_bit_controls_end_a_device_control_string() {
    // In DCS, APC, PM and SOS, ghostty leaves the string on any C1 byte;
    // 0x9C is the 8-bit string terminator.
    let mut scanner = TerminalOutputScanner::new();
    assert_eq!(scanner.scan(b"\x1bPabc\x9c\x78"), [Ignorable, Printable(0x78)]);
    assert_eq!(scanner.scan(b"\x1b_abc\x85\x78"), [Disruptive, Printable(0x78)]);
}

#[test]
fn device_control_and_application_strings_are_ignorable() {
    // Their payload is printable ASCII that never reaches the grid; read
    // as printed text it would contradict a correct prediction.
    assert_eq!(scan("\x1bP+q544e\x1b\\"), [Ignorable]);
    assert_eq!(scan("\x1b_private-app\x1b\\"), [Ignorable]);
    assert_eq!(scan("\x1b^private\x1b\\"), [Ignorable]);
    assert_eq!(scan("\x1bXstart of string\x1b\\x"), [Ignorable, Printable(0x78)]);
}

#[test]
fn images_move_the_cursor_and_are_disruptive() {
    // A kitty graphics command and a sixel image both place an image and
    // leave the cursor past it.
    assert_eq!(scan("\x1b_Gf=100,a=T;AAAA\x1b\\"), [Disruptive]);
    assert_eq!(scan("\x1bP0;1q#0;2;0;0;0#0~~\x1b\\"), [Disruptive]);
    assert_eq!(scan_chunks(&["\x1b_G", "i=1;AAAA\x1b", "\\x"]), [Disruptive, Printable(0x78)]);
}

#[test]
fn a_cursor_save_and_restore_detour_is_ignorable() {
    // A status line or clock repainted elsewhere, then the cursor put
    // back where it was.
    assert_eq!(scan("\x1b7\x1b[24;70H12:01\x1b8x"), [Ignorable, Printable(0x78)]);
    assert_eq!(scan("\x1b[s\x1b[1;1Hclock\x1b[ux"), [Ignorable, Printable(0x78)]);
    // An alternate-screen switch inside still counts.
    assert_eq!(scan("\x1b7\x1b[?1049h"), [AlternateScreen(true)]);
}

#[test]
fn bel_is_payload_in_a_device_control_string() {
    // BEL is payload here, unlike in an OSC.
    assert_eq!(scan("\x1bP+q#0;2;0;0;0\x07#0!7~\x1b\\"), [Ignorable]);
    // tmux passthrough doubles each ESC inside its DCS. Ghostty ends the
    // DCS at the first ESC and runs the inner sequence, and so does this.
    assert_eq!(scan("\x1bPtmux;\x1b\x1b]0;title\x07\x1b\\"), [Ignorable, Ignorable]);
}

#[test]
fn a_device_control_string_split_across_chunks_is_still_one_signal() {
    assert_eq!(scan_chunks(&["\x1b_ai=1;", "AAAA", "\x1b", "\\x"]), [Ignorable, Printable(0x78)]);
}

#[test]
fn cancel_aborts_a_string_sequence() {
    assert_eq!(scan("\x1bPabc\x18x"), [Disruptive, Printable(0x78)]);
    assert_eq!(scan("\x1b]0;abc\x1ax"), [Disruptive, Printable(0x78)]);
}

#[test]
fn alternate_screen_modes_are_recognised_in_every_form() {
    assert_eq!(scan("\x1b[?1049h"), [AlternateScreen(true)]);
    assert_eq!(scan("\x1b[?1049l"), [AlternateScreen(false)]);
    assert_eq!(scan("\x1b[?47h"), [AlternateScreen(true)]);
    assert_eq!(scan("\x1b[?1047l"), [AlternateScreen(false)]);
}

#[test]
fn a_full_reset_leaves_the_alternate_screen() {
    // `ESC c` puts the terminal back on a cleared primary screen with no
    // `?1049l`, the way a mirror resets before replaying a snapshot.
    assert_eq!(scan("\x1bc"), [AlternateScreen(false)]);
    assert_eq!(scan_chunks(&["\x1b", "c"]), [AlternateScreen(false)]);
    // It ends a cursor-save detour too: the reset forgets the saved cursor.
    assert_eq!(scan("\x1b7\x1bcx"), [AlternateScreen(false), Printable(0x78)]);
}

#[test]
fn other_private_mode_changes_are_disruptive() {
    // Bracketed paste and mouse reporting change what input means, so the
    // echo stops being predictable.
    assert_eq!(scan("\x1b[?2004h"), [Disruptive]);
    assert_eq!(scan("\x1b[?1002h"), [Disruptive]);
}

#[test]
fn cursor_motion_is_disruptive() {
    assert_eq!(scan("\x1b[3D"), [CursorLeftBy(3)]);
    assert_eq!(scan("\x1b[2K"), [Disruptive]);
    assert_eq!(scan("\x1b[H"), [Disruptive]);
}

#[test]
fn one_cell_erase_halves_are_reported_for_the_engine_to_judge() {
    // A line editor erasing one character moves left, then clears.
    assert_eq!(scan("\x08"), [CursorLeft]);
    assert_eq!(scan("\x1b[D\x1b[1D"), [CursorLeft, CursorLeft]);
    assert_eq!(
        scan("\x1b[K\x1b[0K\x1b[P\x1b[1P"),
        [ClearAtCursor, ClearAtCursor, ClearAtCursor, ClearAtCursor]
    );
    // Other erase modes, wider deletes and selective erase are redraws.
    // A wider move left is reported with its count for the engine's
    // model of the line to judge.
    assert_eq!(
        scan("\x1b[2D\x1b[1K\x1b[2P\x1b[?K"),
        [CursorLeftBy(2), Disruptive, Disruptive, Disruptive]
    );
}

#[test]
fn a_sequence_split_across_chunks_is_still_one_signal() {
    // libghostty delivers whatever the read returned, so a sequence can
    // arrive a byte at a time. Re-synchronising per chunk would read this
    // as several disruptive events and withdraw a correct prediction.
    assert_eq!(scan_chunks(&["\x1b", "[", "?", "1", "0", "4", "9", "h"]), [AlternateScreen(true)]);
    assert_eq!(scan_chunks(&["a\x1b[3", "2mb"]), [Printable(0x61), Ignorable, Printable(0x62)]);
    assert_eq!(scan_chunks(&["\x1b]133;C\x1b", "\\x"]), [Ignorable, Printable(0x78)]);
}

#[test]
fn an_overlong_control_sequence_stays_bounded_and_classifies() {
    // The remote controls sequence length; parameters past the cap are
    // dropped, not stored, and must not truncate into a false match.
    let digits = "9".repeat(100_000);
    assert_eq!(scan(&format!("\x1b[?1049{digits}h")), [Disruptive]);
    assert_eq!(scan(&format!("\x1b[38;2;{digits}mx")), [Ignorable, Printable(0x78)]);
    // The cap resets per sequence.
    assert_eq!(scan(&format!("\x1b[{digits}H\x1b[?1049h")), [Disruptive, AlternateScreen(true)]);
}

#[test]
fn an_unknown_escape_is_disruptive_and_recovers() {
    assert_eq!(scan("\x1bMx"), [Disruptive, Printable(0x78)]);
}

#[test]
fn designating_ascii_is_ignorable() {
    // xterm's sgr0 is `ESC ( B ESC [ m`; shells emit it around the
    // characters they echo, so it must not read as `(` then a printed B.
    assert_eq!(scan("\x1b(B\x1b[m"), [Ignorable, Ignorable]);
    assert_eq!(scan("\x1b)Bx"), [Ignorable, Printable(0x78)]);
    assert_eq!(scan_chunks(&["\x1b(", "B"]), [Ignorable]);
}

#[test]
fn designating_another_character_set_is_disruptive() {
    // DEC line drawing remaps later printables, so the echo no longer
    // matches the key that was typed.
    assert_eq!(scan("\x1b(0x"), [Disruptive, Printable(0x78)]);
    assert_eq!(scan("\x1b#8x"), [Disruptive, Printable(0x78)]);
}

#[test]
fn conceal_and_reveal_are_reported_once_each() {
    assert_eq!(scan("\x1b[8m"), [Concealed(true)]);
    assert_eq!(
        scan("\x1b[8ma\x1b[8m\x1b[0m"),
        [Concealed(true), Printable(0x61), Ignorable, Concealed(false)]
    );
    assert_eq!(scan("\x1b[8m\x1b[28m"), [Concealed(true), Concealed(false)]);
    assert_eq!(scan("\x1b[8m\x1b[m"), [Concealed(true), Concealed(false)]);
    assert_eq!(scan("\x1b[8m\x1bc"), [Concealed(true), AlternateScreen(false)]);
}

#[test]
fn conceal_after_a_long_parameter_list_is_still_read() {
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b[38;2;255;255;255;48;2;10;20;30;1;8m");
    assert!(scanner.is_concealed());
}

#[test]
fn colour_operands_are_not_conceal() {
    for text in ["\x1b[38;5;8m", "\x1b[48;2;8;8;8m", "\x1b[38:5:8m", "\x1b[58;5;8m", "\x1b[>8m"] {
        let mut scanner = TerminalOutputScanner::new();
        scanner.scan(text.as_bytes());
        assert!(!scanner.is_concealed(), "{text:?}");
    }
}

#[test]
fn a_cursor_restore_brings_back_the_saved_conceal_state() {
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b7\x1b[8mX\x1b8");
    assert!(!scanner.is_concealed());
    scanner.scan(b"\x1b[8m\x1b7\x1b[0mX\x1b8");
    assert!(scanner.is_concealed());
}

#[test]
fn a_restart_keeps_the_conceal_state_a_cursor_save_holds() {
    // SGR 8, ESC 7, SGR 0, then a resize: the terminal's ESC 8 still brings
    // concealment back.
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b[8m\x1b7\x1b[0m");
    assert!(!scanner.is_concealed());
    let mut scanner = scanner.restarted();
    assert_eq!(scanner.scan(b"\x1b8"), [Concealed(true)]);
}

#[test]
fn a_csi_cursor_restore_brings_back_the_saved_conceal_state() {
    let mut scanner = TerminalOutputScanner::new();
    assert_eq!(
        scanner.scan(b"\x1b[8m\x1b[s\x1b[0m\x1b[u"),
        [Concealed(true), Concealed(false), Concealed(true)]
    );
    assert!(scanner.is_concealed());
    scanner.scan(b"\x1b[0m\x1b[sX\x1b[8m\x1b[u");
    assert!(!scanner.is_concealed());
}

#[test]
fn leaving_the_alternate_screen_restores_the_saved_conceal_state() {
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b[8m\x1b[?1049h\x1b[0m");
    assert!(!scanner.is_concealed());
    scanner.scan(b"\x1b[?1049l");
    assert!(scanner.is_concealed());
}

#[test]
fn an_sgr_pop_never_reveals() {
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b[8m\x1b[#{\x1b[0m\x1b[#}");
    assert!(scanner.is_concealed());
    // A pop of an unconcealed pen while concealed keeps concealing.
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b[#{\x1b[8m\x1b[#}");
    assert!(scanner.is_concealed());
}

#[test]
fn each_screen_keeps_its_own_saved_conceal_state() {
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b[8m\x1b[?1049h\x1b[0m\x1b7\x1b8\x1b[?1049l");
    assert!(scanner.is_concealed());
    // A save on the primary screen, then one in a full-screen program that
    // conceals: back on the primary screen, its own save restores revealed.
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b7\x1b[?47h\x1b[8m\x1b7\x1b[?47l\x1b8");
    assert!(!scanner.is_concealed());
}

#[test]
fn modes_in_a_list_apply_one_by_one() {
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b[8m\x1b[?1048;25h\x1b[0m\x1b[?25;1048l");
    assert!(scanner.is_concealed());
    assert_eq!(scanner.scan(b"\x1b[?25;1049h"), [AlternateScreen(true)]);
}

#[test]
fn a_mode_list_past_the_parameter_cap_is_still_read() {
    let mut scanner = TerminalOutputScanner::new();
    scanner.scan(b"\x1b[8m\x1b[?25;25;25;25;1048h\x1b[0m\x1b[?1048l");
    assert!(scanner.is_concealed());
    assert_eq!(scanner.scan(b"\x1b[?25;25;25;25;25;1049h"), [AlternateScreen(true)]);
}

#[test]
fn a_c0_control_inside_a_control_sequence_runs_and_the_sequence_goes_on() {
    assert_eq!(scan("\x1b[8\x07m"), [Disruptive, Concealed(true)]);
    assert_eq!(scan("\x1b[3\x7f2m"), [Ignorable]);
    assert_eq!(scan("\x1b[8\x18m"), [Disruptive, Printable(b'm')]);
    assert_eq!(scan("\x1b[8\x1b[0m"), [Ignorable]);
}

#[test]
fn fast_scan_and_skim_match_byte_by_byte_across_all_chunk_splits() {
    // Exercises 0/1/2/multi-digit SGRs, colour operands with 8/28, colon subparameters,
    // long OSC/DCS/APC/sixel/kitty payloads across SWAR 8-byte boundaries, C1 aborts,
    // private mode lists (>16 overflow), XTPUSHSGR (>10 stack overflow), detours,
    // DECSTR, and embedded C0/DEL/ESC bytes inside CSI.
    let mut corpus: Vec<u8> = Vec::new();
    corpus
        .extend_from_slice(b"\x1b[m\x1b[0m\x1b[00m\x1b[8msecret\x1b[28mvisible\x1b[08mhid\x1b[0m");
    corpus.extend_from_slice(
        b"\x1b[32mCompiling\x1b[0m \x1b[38;5;8mgray\x1b[48;2;8;28;0mrgb\x1b[38:5:8mcolon\x1b[?8mpriv",
    );
    corpus.extend_from_slice(
        b"\x1b]0;a very long osc window title spanning multiple 8-byte SWAR words 0123456789abcdef\x07",
    );
    corpus.extend_from_slice(b"\x1b]52;c;YWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXo=\x1b\\");
    corpus.extend_from_slice(b"\x1b]0;aborted-by-can-in-long-payload-0123456789\x18after");
    corpus.extend_from_slice(b"\x1b]0;aborted-by-sub-in-long-payload-0123456789\x1aafter");
    corpus.extend_from_slice(b"\x1b_Ga=T,f=32,s=1,v=1;AAAAAAAAAAAAAAAAAAAA\x1b\\");
    corpus.extend_from_slice(b"\x1bP0;1q#0;2;0;0;0~-!16~-0123456789abcdef\x9c");
    corpus.extend_from_slice(
        b"\x1bPplain-dcs-payload-with-bel-\x07-and-more-bytes-0123456789\x85rest",
    );
    corpus.extend_from_slice(b"\x1b[?1049halt\x1b[?1049lpri\x1b[?47;1048h\x1b[?47;1048l");
    corpus.extend_from_slice(
        b"\x1b[8m\x1b[?1048;1048;1048;1048;1048;1048;1048;1048;1048;1048;1048;1048;1048;1048;1048;1048;1049h\x1b[0m\x1b[?1049l",
    );
    // Overflow XTPUSHSGR stack (>10 entries) and pop them all.
    corpus.extend_from_slice(b"\x1b[8m");
    for _ in 0..12 {
        corpus.extend_from_slice(b"\x1b[#{\x1b[0m");
    }
    for _ in 0..12 {
        corpus.extend_from_slice(b"\x1b[#}");
    }
    // Detour save/restore and DECSTR soft reset + embedded C0/DEL/ESC inside CSI.
    corpus.extend_from_slice(b"\x1b[8m\x1b[sdetour-text-0123456789\x1b[0m\x1b[u\x1b[!p");
    corpus.extend_from_slice(
        b"\x1b[8\x07m\x1b[3\x7f2m\x1b[8\x18m\x1b[8\x1b[0m\x1b[12D\x1b[1K\x1b[0K\x1b[P",
    );
    corpus.extend_from_slice(b"\x1b[?1#{\x1b[0m\x1b[?1#}");
    corpus.extend_from_slice(b"trailing printable ascii run 0123456789abcdefghijklmnopqrstuvwxyz");

    // Reference: feed byte-by-byte via `next()`.
    let mut ref_scanner = TerminalOutputScanner::new();
    let ref_signals: Vec<OutputSignal> =
        corpus.iter().filter_map(|&byte| ref_scanner.next(byte)).collect();
    let ref_concealed = ref_scanner.is_concealed();

    let mut ref_skim = OutputSkim::default();
    for &sig in &ref_signals {
        match sig {
            Ignorable | Concealed(_) => {}
            AlternateScreen(entered) => {
                ref_skim.alternate_screen = Some(entered);
                ref_skim.touched_the_screen = true;
            }
            _ => ref_skim.touched_the_screen = true,
        }
    }

    for chunk_size in [1, 2, 3, 4, 5, 7, 8, 13, 31, 64, corpus.len()] {
        let mut s = TerminalOutputScanner::new();
        let mut got = Vec::new();
        for chunk in corpus.chunks(chunk_size) {
            got.extend(s.scan(chunk));
        }
        assert_eq!(got, ref_signals, "scan mismatch for chunk_size={chunk_size}");
        assert_eq!(
            s.is_concealed(),
            ref_concealed,
            "scan conceal mismatch for chunk_size={chunk_size}"
        );

        let mut sk = TerminalOutputScanner::new();
        let mut combined = OutputSkim::default();
        for chunk in corpus.chunks(chunk_size) {
            let part = sk.skim(chunk);
            combined.touched_the_screen |= part.touched_the_screen;
            if part.alternate_screen.is_some() {
                combined.alternate_screen = part.alternate_screen;
            }
        }
        assert_eq!(combined, ref_skim, "skim mismatch for chunk_size={chunk_size}");
        assert_eq!(
            sk.is_concealed(),
            ref_concealed,
            "skim conceal mismatch for chunk_size={chunk_size}"
        );
    }
}

#[test]
fn eval_sgr_slice_matches_byte_by_byte_for_every_two_byte_csi_and_offsets() {
    let mut cases: Vec<Vec<u8>> = vec![b"\x1b[m".to_vec()];
    for a in 0x20u8..=0x3Fu8 {
        cases.push(vec![0x1B, b'[', a, b'm']);
        for b in [b'0', b'2', b'3', b'8', b';', b':', b'?', b'9'] {
            cases.push(vec![0x1B, b'[', a, b, b'm']);
        }
    }
    for initial_concealed in [false, true] {
        for seq in &cases {
            let mut fast = TerminalOutputScanner::new();
            let mut slow = TerminalOutputScanner::new();
            if initial_concealed {
                fast.scan(b"\x1b[8m");
                slow.scan(b"\x1b[8m");
            }
            let fast_out = fast.scan(seq);
            let slow_out: Vec<_> = seq.iter().filter_map(|&b| slow.next(b)).collect();
            assert_eq!(
                fast_out, slow_out,
                "SGR signal mismatch for {seq:?} (initial_concealed={initial_concealed})"
            );
            assert_eq!(
                fast.is_concealed(),
                slow.is_concealed(),
                "SGR conceal state mismatch for {seq:?} (initial_concealed={initial_concealed})"
            );
        }
    }
}
