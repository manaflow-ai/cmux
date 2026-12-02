use std::sync::{Arc, Mutex};

use ghostty_vt::{
    Callbacks, Cell, ColorSpec, CursorShape, Dirty, Error, RenderState, Rgb, Terminal,
    TerminalColorOverrides,
};

fn snapshot_cells(term: &mut Terminal) -> Vec<Vec<Cell>> {
    let mut rs = RenderState::new().unwrap();
    rs.update(term).unwrap();
    let mut rows = Vec::new();
    rs.walk_rows(|_, _, cells| rows.push(cells.to_vec())).unwrap();
    rows
}

fn assert_no_dynamic_color_overrides(colors: &TerminalColorOverrides) {
    assert_eq!(colors.foreground, None);
    assert_eq!(colors.background, None);
    assert_eq!(colors.cursor, None);
    assert!(colors.palette.iter().all(Option::is_none));
}

#[test]
fn writes_and_renders_text() {
    let mut term = Terminal::new(20, 4, 1000, Callbacks::default()).unwrap();
    term.vt_write(b"hello \x1b[1;32mworld\x1b[0m\r\nline2");

    let mut rs = RenderState::new().unwrap();
    rs.update(&mut term).unwrap();
    assert_ne!(rs.dirty(), Dirty::Clean);
    assert_eq!(rs.size(), (20, 4));

    let lines = rs.text_lines().unwrap();
    assert_eq!(lines[0], "hello world");
    assert_eq!(lines[1], "line2");

    // Styled cell: 'w' of "world" is bold with a colored foreground.
    let mut bold_seen = false;
    rs.walk_rows(|row, _, cells| {
        if row == 0 {
            bold_seen = cells.iter().any(|c| c.text == "w" && c.bold);
        }
    })
    .unwrap();
    assert!(bold_seen);
}

#[test]
fn resize_reflows() {
    let mut term = Terminal::new(10, 4, 1000, Callbacks::default()).unwrap();
    term.vt_write(b"abcdefghij");
    term.resize(5, 4, 8, 16).unwrap();
    assert_eq!(term.cols(), 5);
    let mut rs = RenderState::new().unwrap();
    rs.update(&mut term).unwrap();
    let lines = rs.text_lines().unwrap();
    assert_eq!(lines[0], "abcde");
    assert_eq!(lines[1], "fghij");
}

#[test]
fn title_and_pty_callbacks() {
    let title_changed = Arc::new(Mutex::new(false));
    let pty_out: Arc<Mutex<Vec<u8>>> = Arc::new(Mutex::new(Vec::new()));

    let tc = title_changed.clone();
    let po = pty_out.clone();
    let callbacks = Callbacks {
        on_pty_write: Some(Box::new(move |bytes| po.lock().unwrap().extend_from_slice(bytes))),
        on_title_changed: Some(Box::new(move || *tc.lock().unwrap() = true)),
        on_bell: None,
        on_clipboard_read: None,
        on_program_status: None,
    };
    let mut term = Terminal::new(80, 24, 0, callbacks).unwrap();

    term.vt_write(b"\x1b]2;my title\x07");
    assert!(*title_changed.lock().unwrap());
    assert_eq!(term.title().as_deref(), Some("my title"));

    // DSR cursor position query must produce a pty response.
    term.vt_write(b"\x1b[6n");
    assert!(!pty_out.lock().unwrap().is_empty());
}

#[test]
fn default_colors_answer_osc_queries() {
    let pty_out: Arc<Mutex<Vec<u8>>> = Arc::new(Mutex::new(Vec::new()));

    let po = pty_out.clone();
    let callbacks = Callbacks {
        on_pty_write: Some(Box::new(move |bytes| po.lock().unwrap().extend_from_slice(bytes))),
        on_title_changed: None,
        on_bell: None,
        on_clipboard_read: None,
        on_program_status: None,
    };
    let mut term = Terminal::new(80, 24, 0, callbacks).unwrap();

    term.vt_write(b"\x1b]11;?\x07");
    assert!(pty_out.lock().unwrap().is_empty());

    term.set_default_colors(None, Some(Rgb { r: 0x13, g: 0x14, b: 0x15 }), None);
    term.vt_write(b"\x1b]11;?\x07");
    assert_eq!(&*pty_out.lock().unwrap(), b"\x1b]11;rgb:1313/1414/1515\x07");

    pty_out.lock().unwrap().clear();
    term.set_default_colors(Some(Rgb { r: 0x01, g: 0x02, b: 0x03 }), None, None);
    term.vt_write(b"\x1b]10;?\x07");
    assert_eq!(&*pty_out.lock().unwrap(), b"\x1b]10;rgb:0101/0202/0303\x07");

    pty_out.lock().unwrap().clear();
    term.set_default_colors(None, None, Some(Rgb { r: 0xc0, g: 0xc1, b: 0xb5 }));
    term.vt_write(b"\x1b]12;?\x07");
    assert_eq!(&*pty_out.lock().unwrap(), b"\x1b]12;rgb:c0c0/c1c1/b5b5\x07");

    pty_out.lock().unwrap().clear();
    term.vt_write(b"\x1b]11;rgb:20/40/60\x07");
    term.vt_write(b"\x1b]11;?\x07");
    assert_eq!(&*pty_out.lock().unwrap(), b"\x1b]11;rgb:2020/4040/6060\x07");
}

#[test]
fn replace_defaults_can_clear_prior_embedder_colors_and_cursor() {
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    let initial_colors = term.effective_colors();
    let initial_cursor = term.effective_cursor_visual().unwrap();

    term.replace_default_colors(
        Some(Rgb { r: 1, g: 2, b: 3 }),
        Some(Rgb { r: 4, g: 5, b: 6 }),
        Some(Rgb { r: 7, g: 8, b: 9 }),
    );
    term.replace_default_cursor(Some(CursorShape::Bar), Some(false));
    assert_eq!(
        term.effective_colors(),
        (
            Some(Rgb { r: 1, g: 2, b: 3 }),
            Some(Rgb { r: 4, g: 5, b: 6 }),
            Some(Rgb { r: 7, g: 8, b: 9 })
        )
    );
    assert_eq!(term.effective_cursor_visual().unwrap(), (CursorShape::Bar, false));

    term.replace_default_colors(None, None, None);
    term.replace_default_cursor(None, None);
    assert_eq!(term.effective_colors(), initial_colors);
    assert_eq!(term.effective_cursor_visual().unwrap(), initial_cursor);
}

#[test]
fn ghostty_config_colors_and_palette_defaults_use_engine_parsers() {
    assert_eq!(ghostty_vt::parse_color("ForestGreen"), Some(Rgb { r: 0x22, g: 0x8b, b: 0x22 }));
    assert_eq!(
        ghostty_vt::parse_palette_entry("0xF = #123456"),
        Some((15, Rgb { r: 0x12, g: 0x34, b: 0x56 }))
    );
    assert_eq!(ghostty_vt::parse_palette_entry("256=#ffffff"), None);

    let mut term = Terminal::new(8, 2, 0, Callbacks::default()).unwrap();
    let mut palette = [None; 256];
    palette[1] = Some(Rgb { r: 0x44, g: 0x55, b: 0x66 });
    term.set_default_palette(&palette);
    term.vt_write(b"\x1b[31mR");

    let mut state = RenderState::new().unwrap();
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(1), Rgb { r: 0x44, g: 0x55, b: 0x66 });
    assert!(!state.palette_overridden(1));
    assert_eq!(
        state.build_frame().unwrap().row_runs(0).unwrap()[0].fg,
        Some(Rgb { r: 0x44, g: 0x55, b: 0x66 })
    );
}

#[test]
fn alt_screen_and_modes() {
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    assert_eq!(term.active_screen(), ghostty_vt::Screen::Primary);
    term.vt_write(b"\x1b[?1049h");
    assert_eq!(term.active_screen(), ghostty_vt::Screen::Alternate);
    assert!(!term.mouse_tracking());
    term.vt_write(b"\x1b[?1000h");
    assert!(term.mouse_tracking());
}

#[test]
fn render_state_cursor_visual_tracks_defaults_and_decscusr() {
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    term.set_default_cursor(Some(CursorShape::Bar), Some(false));

    let mut rs = RenderState::new().unwrap();
    rs.update(&mut term).unwrap();
    assert!(!term.cursor_overridden());
    assert_eq!(term.color_overrides().cursor_visual, Some((CursorShape::Bar, false)));
    assert_eq!(rs.cursor_visual().unwrap(), (CursorShape::Bar, false));

    term.vt_write(b"\x1b[3");
    term.vt_write(b" q");
    rs.update(&mut term).unwrap();
    assert!(term.cursor_overridden());
    assert_eq!(term.color_overrides().cursor_visual, Some((CursorShape::Underline, true)));
    assert_eq!(rs.cursor_visual().unwrap(), (CursorShape::Underline, true));

    term.vt_write(b"\x1b[0 q");
    rs.update(&mut term).unwrap();
    assert!(!term.cursor_overridden());
    assert_eq!(term.color_overrides().cursor_visual, Some((CursorShape::Bar, false)));
    assert_eq!(rs.cursor_visual().unwrap(), (CursorShape::Bar, false));
}

#[test]
fn color_overrides_report_resolved_decscusr_visuals_and_resets() {
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    term.set_default_cursor(Some(CursorShape::Bar), Some(false));
    assert_eq!(term.color_overrides().cursor_visual, Some((CursorShape::Bar, false)));
    for (value, expected) in [
        (1, (CursorShape::Block, true)),
        (2, (CursorShape::Block, false)),
        (3, (CursorShape::Underline, true)),
        (4, (CursorShape::Underline, false)),
        (5, (CursorShape::Bar, true)),
        (6, (CursorShape::Bar, false)),
    ] {
        term.vt_write(format!("\x1b[{value} q").as_bytes());
        assert_eq!(term.color_overrides().cursor_visual, Some(expected));
    }

    term.vt_write(b"\x1b[0 q");
    assert_eq!(term.color_overrides().cursor_visual, Some((CursorShape::Bar, false)));
    assert!(!term.cursor_overridden());
    term.vt_write(b"\x1b[2 q");
    term.vt_write(b"\x1b[ q");
    assert_eq!(term.color_overrides().cursor_visual, Some((CursorShape::Bar, false)));
    assert!(!term.cursor_overridden());
    term.vt_write(b"\x1b[5 q");
    term.vt_write(b"\x1bc");
    assert_eq!(term.color_overrides().cursor_visual, Some((CursorShape::Bar, false)));
    assert!(!term.cursor_overridden());
}

#[test]
fn effective_cursor_visual_follows_active_screen_and_mode_12() {
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    term.set_default_cursor(Some(CursorShape::Block), Some(false));
    assert_eq!(term.effective_cursor_visual().unwrap(), (CursorShape::Block, false));

    term.vt_write(b"\x1b[6 q");
    assert_eq!(term.effective_cursor_visual().unwrap(), (CursorShape::Bar, false));

    term.vt_write(b"\x1b[?1049h\x1b[3 q\x1b[?1049l");
    assert_eq!(
        term.effective_cursor_visual().unwrap(),
        (CursorShape::Bar, true),
        "primary shape is restored while terminal-global blink follows the alt-screen DECSCUSR"
    );

    term.vt_write(b"\x1b[?12l");
    assert_eq!(term.effective_cursor_visual().unwrap(), (CursorShape::Bar, false));
    assert_eq!(term.color_overrides().cursor_visual, Some((CursorShape::Bar, false)));
}

#[test]
fn cursor_activity_advances_for_same_pair_screen_roundtrips_and_resets() {
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    let initial_visual = term.effective_cursor_visual().unwrap();

    let before_screen = term.cursor_activity().unwrap();
    term.vt_write(b"\x1b[?1049h\x1b[?1049l");
    assert_eq!(term.effective_cursor_visual().unwrap(), initial_visual);
    assert_ne!(term.cursor_activity().unwrap(), before_screen);

    let before_reset = term.cursor_activity().unwrap();
    term.vt_write(b"\x1b[0 q");
    assert_eq!(term.effective_cursor_visual().unwrap(), initial_visual);
    assert_ne!(term.cursor_activity().unwrap(), before_reset);

    let before_ris = term.cursor_activity().unwrap();
    term.vt_write(b"\x1bc");
    assert_eq!(term.effective_cursor_visual().unwrap(), initial_visual);
    assert_ne!(term.cursor_activity().unwrap(), before_ris);
}

#[test]
fn cursor_override_tracker_matches_control_string_exits() {
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    term.vt_write(b"\x1b]2;not-a-sequence \x1b[3 q\x07");
    assert!(term.cursor_overridden(), "ESC exits OSC before the following DECSCUSR");
    term.vt_write(b"\x1bc");
    assert!(!term.cursor_overridden());

    term.vt_write(b"\x1b[3q");
    assert!(!term.cursor_overridden());

    term.vt_write(b"\x1b[5 q");
    assert!(term.cursor_overridden());
    term.vt_write(b"\x1bc");
    assert!(!term.cursor_overridden());
    term.vt_write(b"\x1bPab\x18\x1b[3 q");
    assert!(term.cursor_overridden(), "CAN must abort DCS before the next DECSCUSR");
    term.vt_write(b"\x1bc");
    assert!(!term.cursor_overridden());
    term.vt_write(b"\x1bPab\x1b[5 q");
    assert!(term.cursor_overridden(), "ESC must leave DCS before the next DECSCUSR");
}

#[test]
fn cursor_override_tracker_survives_utf8_text() {
    // U+1F44D encodes as f0 9f 91 8d; the 0x9f byte is UTF-8 text in ground
    // state, not a C1 OSC opener. A tracker that misreads it enters a control
    // string it never leaves and misses every later DECSCUSR.
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    term.vt_write("👍".as_bytes());
    term.vt_write(b"\x1b[5 q");
    assert!(term.cursor_overridden());

    // Same for 0x9d (e.g. in "\u{275d}" = e2 9d 9d), including inside a
    // BEL-terminated OSC title that itself contains emoji.
    let mut term = Terminal::new(80, 24, 0, Callbacks::default()).unwrap();
    term.vt_write("❝".as_bytes());
    term.vt_write("\u{1b}]0;title 👍\u{7}".as_bytes());
    term.vt_write(b"\x1b[3 q");
    assert!(term.cursor_overridden());
}

#[test]
fn vt_replay_restores_cursor_position_after_tabstops() {
    // The formatter emits tabstop programming after its cursor restore. The
    // replay wrapper re-asserts the true cursor last so a byte-mode frontend
    // does not end parked on the final tabstop column.
    let mut source = Terminal::new(104, 39, 0, Callbacks::default()).unwrap();
    source.vt_write(b"operator in ~ \xce\xbb ");
    let expected = source.cursor_position().unwrap();
    assert_eq!(expected, (16, 0));

    let full = source.vt_replay_bytes().unwrap();
    let bounded = source.vt_replay_bounded_bytes(8 * 1024 * 1024).unwrap();
    for replay in [&full, &bounded] {
        let mut mirror = Terminal::new(104, 39, 0, Callbacks::default()).unwrap();
        mirror.vt_write(replay);
        assert_eq!(
            mirror.cursor_position().unwrap(),
            expected,
            "mirror cursor diverged after replay"
        );
    }
}

fn assert_theme_portable_replay_boundaries(
    label: &str,
    transcript: &[u8],
    cols: u16,
    rows: u16,
) -> Vec<usize> {
    let mut failures = Vec::new();
    let mut delayed_boundaries = Vec::new();

    for split in 0..=transcript.len() {
        let mut source = Terminal::new(cols, rows, 100, Callbacks::default()).unwrap();
        source.vt_write(&transcript[..split]);
        let mut admitted = split;
        while !source.vt_stream_is_ground() && admitted < transcript.len() {
            source.vt_write(&transcript[admitted..=admitted]);
            admitted += 1;
        }
        if admitted != split {
            delayed_boundaries.push(split);
        }
        assert!(
            source.vt_stream_is_ground(),
            "complete transcript never reached a snapshot boundary after split {split}"
        );
        let replay = source.vt_replay_bounded_theme_portable(8 * 1024 * 1024).unwrap();

        let mut mirror = Terminal::new(cols, rows, 100, Callbacks::default()).unwrap();
        mirror.vt_write(&replay);
        source.vt_write(&transcript[admitted..]);
        mirror.vt_write(&transcript[admitted..]);

        let source_text = source.viewport_text().unwrap();
        let mirror_text = mirror.viewport_text().unwrap();
        let source_cells = snapshot_cells(&mut source);
        let mirror_cells = snapshot_cells(&mut mirror);
        let has_replacement = mirror_text.contains('\u{fffd}');
        let text_equal = source_text == mirror_text;
        let cells_equal = source_cells == mirror_cells;
        let cursor_equal = source.cursor_position() == mirror.cursor_position();
        if has_replacement || !text_equal || !cells_equal || !cursor_equal {
            failures.push(format!(
                "{label} split {split}, admitted {admitted}: source={source_text:?} mirror={mirror_text:?} \
                 source_cursor={:?} mirror_cursor={:?} replacement={has_replacement} \
                 text_equal={text_equal} cells_equal={cells_equal} cursor_equal={cursor_equal}",
                source.cursor_position(),
                mirror.cursor_position()
            ));
        }
    }

    assert!(
        failures.is_empty(),
        "snapshot replay lost incremental parser state:\n{}",
        failures.join("\n")
    );
    delayed_boundaries
}

// Exact bytes captured from a fresh interactive zsh startup, with the
// username and hostname replaced by synthetic strings of identical length.
// This includes zsh's right-prompt erasure, OSC title/cwd updates, styled
// prompt, UTF-8 lambda, bracketed-paste mode, and end-of-line cleanup.
const ZSH_STARTUP_CAPTURE: &[u8] = &[
    0x5e, 0x44, 0x08, 0x08, 0x65, 0x78, 0x69, 0x74, 0x0d, 0x0a, 0x1b, 0x5b, 0x31, 0x6d, 0x1b, 0x5b,
    0x33, 0x38, 0x3b, 0x35, 0x3b, 0x31, 0x31, 0x38, 0x6d, 0x1b, 0x5b, 0x37, 0x6d, 0x25, 0x1b, 0x5b,
    0x32, 0x37, 0x6d, 0x1b, 0x5b, 0x31, 0x6d, 0x1b, 0x5b, 0x33, 0x38, 0x3b, 0x35, 0x3b, 0x31, 0x31,
    0x38, 0x6d, 0x1b, 0x5b, 0x30, 0x6d, 0x1b, 0x5b, 0x33, 0x38, 0x3b, 0x35, 0x3b, 0x31, 0x31, 0x38,
    0x6d, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20,
    0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20,
    0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20,
    0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20,
    0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20,
    0x0d, 0x20, 0x0d, 0x1b, 0x5d, 0x32, 0x3b, 0x74, 0x65, 0x72, 0x6d, 0x69, 0x6e, 0x61, 0x6c, 0x40,
    0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0x2d, 0x68, 0x6f, 0x73, 0x74, 0x2d, 0x6d, 0x61, 0x63,
    0x68, 0x69, 0x6e, 0x65, 0x2d, 0x30, 0x31, 0x3a, 0x7e, 0x2f, 0x66, 0x75, 0x6e, 0x2f, 0x63, 0x6d,
    0x75, 0x78, 0x74, 0x65, 0x72, 0x6d, 0x2d, 0x68, 0x71, 0x2f, 0x77, 0x6f, 0x72, 0x6b, 0x74, 0x72,
    0x65, 0x65, 0x73, 0x2f, 0x66, 0x65, 0x61, 0x74, 0x2d, 0x63, 0x6d, 0x75, 0x78, 0x2d, 0x74, 0x75,
    0x69, 0x2d, 0x74, 0x65, 0x72, 0x6d, 0x69, 0x6e, 0x61, 0x6c, 0x2d, 0x73, 0x74, 0x72, 0x65, 0x61,
    0x6d, 0x07, 0x1b, 0x5d, 0x31, 0x3b, 0x2e, 0x2e, 0x72, 0x6d, 0x69, 0x6e, 0x61, 0x6c, 0x2d, 0x73,
    0x74, 0x72, 0x65, 0x61, 0x6d, 0x07, 0x1b, 0x5d, 0x37, 0x3b, 0x66, 0x69, 0x6c, 0x65, 0x3a, 0x2f,
    0x2f, 0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0x2d, 0x68, 0x6f, 0x73, 0x74, 0x2d, 0x6d, 0x61,
    0x63, 0x68, 0x69, 0x6e, 0x65, 0x2d, 0x30, 0x31, 0x2e, 0x6c, 0x6f, 0x63, 0x61, 0x6c, 0x2f, 0x55,
    0x73, 0x65, 0x72, 0x73, 0x2f, 0x74, 0x65, 0x72, 0x6d, 0x69, 0x6e, 0x61, 0x6c, 0x2f, 0x66, 0x75,
    0x6e, 0x2f, 0x63, 0x6d, 0x75, 0x78, 0x74, 0x65, 0x72, 0x6d, 0x2d, 0x68, 0x71, 0x2f, 0x77, 0x6f,
    0x72, 0x6b, 0x74, 0x72, 0x65, 0x65, 0x73, 0x2f, 0x66, 0x65, 0x61, 0x74, 0x2d, 0x63, 0x6d, 0x75,
    0x78, 0x2d, 0x74, 0x75, 0x69, 0x2d, 0x74, 0x65, 0x72, 0x6d, 0x69, 0x6e, 0x61, 0x6c, 0x2d, 0x73,
    0x74, 0x72, 0x65, 0x61, 0x6d, 0x1b, 0x5c, 0x0d, 0x1b, 0x5b, 0x30, 0x6d, 0x1b, 0x5b, 0x32, 0x37,
    0x6d, 0x1b, 0x5b, 0x32, 0x34, 0x6d, 0x1b, 0x5b, 0x4a, 0x1b, 0x5b, 0x33, 0x38, 0x3b, 0x35, 0x3b,
    0x31, 0x33, 0x35, 0x6d, 0x74, 0x65, 0x72, 0x6d, 0x69, 0x6e, 0x61, 0x6c, 0x1b, 0x5b, 0x30, 0x30,
    0x6d, 0x20, 0x69, 0x6e, 0x20, 0x1b, 0x5b, 0x33, 0x38, 0x3b, 0x35, 0x3b, 0x31, 0x31, 0x38, 0x6d,
    0x7e, 0x2f, 0x66, 0x75, 0x6e, 0x2f, 0x63, 0x6d, 0x75, 0x78, 0x74, 0x65, 0x72, 0x6d, 0x2d, 0x68,
    0x71, 0x2f, 0x77, 0x6f, 0x72, 0x6b, 0x74, 0x72, 0x65, 0x65, 0x73, 0x2f, 0x66, 0x65, 0x61, 0x74,
    0x2d, 0x63, 0x6d, 0x75, 0x78, 0x2d, 0x74, 0x75, 0x69, 0x2d, 0x74, 0x65, 0x72, 0x6d, 0x69, 0x6e,
    0x61, 0x6c, 0x2d, 0x73, 0x74, 0x72, 0x65, 0x61, 0x6d, 0x1b, 0x5b, 0x30, 0x30, 0x6d, 0x20, 0x6f,
    0x6e, 0x20, 0x1b, 0x5b, 0x33, 0x38, 0x3b, 0x35, 0x3b, 0x38, 0x31, 0x6d, 0x66, 0x65, 0x61, 0x74,
    0x2d, 0x63, 0x6d, 0x75, 0x78, 0x2d, 0x74, 0x75, 0x69, 0x2d, 0x74, 0x65, 0x72, 0x6d, 0x69, 0x6e,
    0x61, 0x6c, 0x2d, 0x73, 0x74, 0x72, 0x65, 0x61, 0x6d, 0x1b, 0x5b, 0x30, 0x30, 0x6d, 0x1b, 0x5b,
    0x33, 0x38, 0x3b, 0x35, 0x3b, 0x31, 0x36, 0x36, 0x6d, 0x20, 0xce, 0xbb, 0x1b, 0x5b, 0x30, 0x30,
    0x6d, 0x20, 0x1b, 0x5b, 0x4b, 0x1b, 0x5b, 0x3f, 0x31, 0x68, 0x1b, 0x3d, 0x1b, 0x5b, 0x3f, 0x32,
    0x30, 0x30, 0x34, 0x68, 0x1b, 0x5b, 0x3f, 0x32, 0x30, 0x30, 0x34, 0x6c, 0x0d, 0x0d, 0x0a,
];

#[test]
fn theme_portable_replay_preserves_zsh_startup_at_every_byte_boundary() {
    let delayed_boundaries =
        assert_theme_portable_replay_boundaries("zsh-startup", ZSH_STARTUP_CAPTURE, 97, 69);
    let osc7 = b"\x1b]7;file://";
    let osc7_start =
        ZSH_STARTUP_CAPTURE.windows(osc7.len()).position(|window| window == osc7).unwrap();
    let unsafe_boundary = osc7_start + 1;
    assert!(
        delayed_boundaries.contains(&unsafe_boundary),
        "unsafe OSC 7 split {unsafe_boundary} was admitted without waiting"
    );
}

#[test]
fn theme_portable_replay_preserves_stream_state_at_every_byte_boundary() {
    let transcript = concat!(
        "before λ 🙂 e\u{301} ",
        "\u{1b}[1;31mstyled 赤\u{1b}[0m ",
        "\u{1b}]0;title λ🙂\u{1b}\\",
        "\u{1b}P$qm\u{1b}\\",
        "\u{1b}_ignored\u{1b}\\",
        "\r\u{1b}[K",
        " after"
    )
    .as_bytes();
    let delayed_boundaries = assert_theme_portable_replay_boundaries("mixed", transcript, 80, 4);
    for (label, sequence, unsafe_prefix) in [
        ("lambda", "λ".as_bytes(), 1),
        ("emoji", "🙂".as_bytes(), 1),
        ("SGR", b"\x1b[1;31m".as_slice(), 1),
        ("OSC title", b"\x1b]0;title".as_slice(), 1),
    ] {
        let start =
            transcript.windows(sequence.len()).position(|window| window == sequence).unwrap();
        let boundary = start + unsafe_prefix;
        assert!(
            delayed_boundaries.contains(&boundary),
            "unsafe {label} split {boundary} was admitted without waiting"
        );
    }
    for (sequence, unsafe_prefix) in
        [(b"\x1bP".as_slice(), 1), (b"\x1b_".as_slice(), 1), (b"\r\x1b[".as_slice(), 2)]
    {
        let start =
            transcript.windows(sequence.len()).position(|window| window == sequence).unwrap();
        let boundary = start + unsafe_prefix;
        assert!(
            delayed_boundaries.contains(&boundary),
            "unsafe {sequence:?} split {boundary} was admitted without waiting"
        );
    }
}

/// A live terminal is rarely at a parser boundary: streaming agents emit
/// escape sequences constantly, so attach and resize must be able to replay
/// from inside any sequence. Unlike
/// [`assert_theme_portable_replay_boundaries`], this never waits for ground
/// before snapshotting.
fn assert_theme_portable_replay_resumes_mid_sequence(
    label: &str,
    transcript: &[u8],
    cols: u16,
    rows: u16,
) {
    let mut failures = Vec::new();
    for split in 0..=transcript.len() {
        let mut source = Terminal::new(cols, rows, 100, Callbacks::default()).unwrap();
        source.vt_write(&transcript[..split]);
        let resumable = source.vt_replay_resumes_stream();
        let replay = source.vt_replay_bounded_theme_portable_with_aliases(8 * 1024 * 1024).unwrap();

        // Consumers append their own color sequences after the replay bytes,
        // so those must end at a parser boundary. The incomplete sequence is
        // written last, right before the live stream that completes it.
        let mut mirror = Terminal::new(cols, rows, 100, Callbacks::default()).unwrap();
        mirror.vt_write(&replay.bytes);
        let bytes_end_at_boundary = mirror.vt_stream_is_ground();
        mirror.vt_write(&replay.pending_sequence);
        source.vt_write(&transcript[split..]);
        mirror.vt_write(&transcript[split..]);

        let source_text = source.viewport_text().unwrap();
        let mirror_text = mirror.viewport_text().unwrap();
        let cells_equal = snapshot_cells(&mut source) == snapshot_cells(&mut mirror);
        let cursor_equal = source.cursor_position() == mirror.cursor_position();
        let title_equal = source.title() == mirror.title();
        if !resumable
            || !bytes_end_at_boundary
            || source_text != mirror_text
            || !cells_equal
            || !cursor_equal
            || !title_equal
        {
            failures.push(format!(
                "{label} split {split}: resumable={resumable} \
                 bytes_end_at_boundary={bytes_end_at_boundary} source={source_text:?} \
                 mirror={mirror_text:?} cells_equal={cells_equal} cursor_equal={cursor_equal} \
                 title_equal={title_equal}"
            ));
        }
    }
    assert!(
        failures.is_empty(),
        "mid-sequence replay diverged from the source terminal:\n{}",
        failures.join("\n")
    );
}

#[test]
fn theme_portable_replay_resumes_inside_every_partial_sequence() {
    let transcript = concat!(
        "before λ 🙂 e\u{301} ",
        "\u{1b}[1;31mstyled 赤\u{1b}[0m ",
        "\u{1b}]0;title λ🙂\u{1b}\\",
        "\u{1b}]8;;https://example.com\u{7}link\u{1b}]8;;\u{7} ",
        "\u{1b}P$qm\u{1b}\\",
        "\u{1b}_ignored\u{1b}\\",
        "\u{1b}]2;bel title\u{7}",
        "\u{1b}[2;5H\u{1b}[38;2;10;20;30mrgb\u{1b}[m",
        "\r\u{1b}[K",
        " after"
    )
    .as_bytes();
    assert_theme_portable_replay_resumes_mid_sequence("mixed", transcript, 80, 4);
}

#[test]
fn theme_portable_replay_resumes_zsh_startup_at_every_byte() {
    assert_theme_portable_replay_resumes_mid_sequence("zsh-startup", ZSH_STARTUP_CAPTURE, 97, 69);
}

#[test]
fn replay_after_invalid_utf8_does_not_duplicate_replacement_characters() {
    // Ghostty prints U+FFFD for an abandoned lead byte, so that byte is part
    // of the snapshot and must not be replayed again as a pending sequence.
    for prefix in [&b"a\xce\x1b[3"[..], &b"a\xe2\x82\x1b]0;t"[..], &b"a\xf0\x9f\x1b"[..]] {
        let mut source = Terminal::new(20, 2, 0, Callbacks::default()).unwrap();
        source.vt_write(prefix);
        assert!(source.vt_replay_resumes_stream(), "{prefix:?}");
        let replay = source.vt_replay_bounded_theme_portable(1024 * 1024).unwrap();
        let mut mirror = Terminal::new(20, 2, 0, Callbacks::default()).unwrap();
        mirror.vt_write(&replay);
        for term in [&mut source, &mut mirror] {
            term.vt_write(b"1mX\x07\x1b\\Y");
        }
        assert_eq!(source.viewport_text().unwrap(), mirror.viewport_text().unwrap(), "{prefix:?}");
        assert_eq!(snapshot_cells(&mut source), snapshot_cells(&mut mirror), "{prefix:?}");
    }
}

fn pending_after(prefix: &[u8]) -> Vec<u8> {
    let mut term = Terminal::new(20, 3, 0, Callbacks::default()).unwrap();
    term.vt_write(prefix);
    term.vt_replay_bounded_theme_portable_with_aliases(1024 * 1024).unwrap().pending_sequence
}

/// A pending sequence must hold only bytes the source parser has not acted
/// on, or the mirror acts on them a second time.
#[test]
fn pending_sequence_excludes_bytes_the_parser_already_acted_on() {
    // ESC ends an OSC, DCS or APC string: Ghostty dispatches it right there,
    // so only the ESC that may start the string terminator is pending.
    assert_eq!(pending_after(b"\x1b]52;c;aGk=\x1b"), b"\x1b");
    assert_eq!(pending_after(b"\x1b]0;title\x1b"), b"\x1b");
    assert_eq!(pending_after(b"\x1bPq#0\x1b"), b"\x1b");
    // A new introducer abandons the sequence before it.
    assert_eq!(pending_after(b"\x1b[3\x1b["), b"\x1b[");
    // C0 controls inside an escape or CSI sequence execute immediately.
    assert_eq!(pending_after(b"\x1b[3\n"), b"\x1b[3");
    assert_eq!(pending_after(b"\x1b[3\x07\r"), b"\x1b[3");
    // Strictly invalid UTF-8 prints U+FFFD at once; nothing is pending.
    for invalid in [&b"\xe0\x80"[..], b"\xed\xa0", b"\xf0\x80", b"\xf4\x90"] {
        assert_eq!(pending_after(invalid), b"", "{invalid:?}");
    }
    // A valid lead with its first valid continuation still waits.
    assert_eq!(pending_after(b"\xe0\xa0"), b"\xe0\xa0");
}

#[test]
fn replay_inside_a_csi_does_not_ring_the_bell_again() {
    let rings = Arc::new(Mutex::new(0));
    let callbacks = |rings: &Arc<Mutex<u32>>| {
        let rings = rings.clone();
        Callbacks {
            on_bell: Some(Box::new(move || *rings.lock().unwrap() += 1)),
            ..Callbacks::default()
        }
    };
    let source_rings = Arc::new(Mutex::new(0));
    let mut source = Terminal::new(20, 3, 0, callbacks(&source_rings)).unwrap();
    source.vt_write(b"\x1b[3\x07");
    assert_eq!(*source_rings.lock().unwrap(), 1);
    let replay = source.vt_replay_bounded_theme_portable(1024 * 1024).unwrap();
    let mut mirror = Terminal::new(20, 3, 0, callbacks(&rings)).unwrap();
    mirror.vt_write(&replay);
    assert_eq!(*rings.lock().unwrap(), 0, "the replayed pending sequence rang the bell again");
}

#[test]
fn oversized_pending_sequence_is_reported_as_not_resumable() {
    // An unterminated control string larger than the pending-sequence budget
    // cannot be carried in a replay. Callers must see that and fall back to a
    // fresh attachment instead of silently printing the rest as text.
    let mut term = Terminal::new(20, 2, 0, Callbacks::default()).unwrap();
    term.vt_write(b"\x1b]52;c;");
    assert!(term.vt_replay_resumes_stream());
    term.vt_write(&vec![b'A'; 4 * 1024 * 1024]);
    assert!(!term.vt_replay_resumes_stream());
    term.vt_write(b"\x07");
    assert!(term.vt_replay_resumes_stream());
}

#[test]
fn theme_portable_replay_preserves_pending_wrap() {
    for (label, prefix) in [
        ("narrow", &b"abcde"[..]),
        ("space", &b"abcd "[..]),
        ("wide", "abc界".as_bytes()),
        ("styled", &b"abc\x1b[31mde\x1b[32m"[..]),
        ("alternate-screen", &b"\x1b[?1049habcde"[..]),
        ("right-margin", &b"\x1b[?69h\x1b[1;4sabcd"[..]),
    ] {
        let mut source = Terminal::new(5, 3, 0, Callbacks::default()).unwrap();
        source.vt_write(prefix);
        assert!(source.vt_stream_is_ground(), "{label}");

        let replay = source.vt_replay_bounded_theme_portable(8 * 1024 * 1024).unwrap();
        let mut mirror = Terminal::new(5, 3, 0, Callbacks::default()).unwrap();
        mirror.vt_write(&replay);

        source.vt_write(b"X");
        mirror.vt_write(b"X");
        assert_eq!(snapshot_cells(&mut source), snapshot_cells(&mut mirror), "{label}");
        assert_eq!(source.cursor_position(), mirror.cursor_position(), "{label}");
        assert_eq!(source.viewport_text().unwrap(), mirror.viewport_text().unwrap(), "{label}");
    }
}

#[test]
fn pending_wrap_replay_preserves_cursor_with_origin_mode() {
    let mut source = Terminal::new(5, 5, 0, Callbacks::default()).unwrap();
    source.vt_write(b"\x1b[2;4r\x1b[?6h\x1b[2;1Habcde");
    assert!(source.mode(6, false));

    let replay = source.vt_replay_bounded_theme_portable(8 * 1024 * 1024).unwrap();
    let mut mirror = Terminal::new(5, 5, 0, Callbacks::default()).unwrap();
    mirror.vt_write(&replay);

    source.vt_write(b"X");
    mirror.vt_write(b"X");
    assert_eq!(snapshot_cells(&mut source), snapshot_cells(&mut mirror));
    assert_eq!(source.cursor_position(), mirror.cursor_position());
    assert_eq!(source.viewport_text().unwrap(), mirror.viewport_text().unwrap());
}

#[test]
fn pending_wrap_replay_uses_the_active_area_while_viewport_is_scrolled() {
    let mut source = Terminal::new(5, 3, 100, Callbacks::default()).unwrap();
    for line in [b"old-a\r\n", b"old-b\r\n", b"old-c\r\n", b"old-d\r\n"] {
        source.vt_write(line);
    }
    source.vt_write(b"abcde");
    source.scroll_delta(-2);
    assert!(source.scrollbar().unwrap().scrolled_back());

    let replay = source.vt_replay_bounded_theme_portable(8 * 1024 * 1024).unwrap();
    let mut mirror = Terminal::new(5, 3, 100, Callbacks::default()).unwrap();
    mirror.vt_write(&replay);

    source.vt_write(b"X");
    mirror.vt_write(b"X");
    source.scroll_to_bottom();
    assert_eq!(snapshot_cells(&mut source), snapshot_cells(&mut mirror));
    assert_eq!(source.cursor_position(), mirror.cursor_position());
}

#[test]
fn snapshot_boundary_tracks_raw_c1_normalizer_across_writes() {
    let mut term = Terminal::new(20, 2, 0, Callbacks::default()).unwrap();
    assert_eq!(term.vt_write_with_normalized(&[0xc2]).as_ref(), &[0xc2]);
    assert!(!term.vt_stream_is_ground());

    // 0x9d completes UTF-8 U+009D, so the wrapper must not rewrite it as a
    // standalone C1 OSC opener.
    assert_eq!(term.vt_write_with_normalized(&[0x9d]).as_ref(), &[0x9d]);
    assert!(term.vt_stream_is_ground());

    assert_eq!(term.vt_write_with_normalized(&[0x9d]).as_ref(), b"\x1b]");
    assert!(!term.vt_stream_is_ground());
    term.vt_write(b"0;raw-c1");

    // A standalone raw C1 ST is normalized to its 7-bit ESC form and closes
    // the control string, returning both parsers to a snapshot boundary.
    assert_eq!(term.vt_write_with_normalized(&[0x9c]).as_ref(), b"\x1b\\");
    assert!(term.vt_stream_is_ground());
}

#[test]
fn plain_text_dump() {
    let mut term = Terminal::new(40, 5, 0, Callbacks::default()).unwrap();
    term.vt_write(b"alpha\r\nbeta");
    let text = term.plain_text().unwrap();
    assert!(text.contains("alpha"), "dump was {text:?}");
    assert!(text.contains("beta"));
}

#[test]
fn viewport_text_does_not_clear_render_dirty_state() {
    let mut term = Terminal::new(40, 5, 1000, Callbacks::default()).unwrap();
    let mut rs = RenderState::new().unwrap();

    rs.update(&mut term).unwrap();
    rs.set_clean();

    term.vt_write(b"alpha\r\nbeta");
    let text = term.viewport_text().unwrap();
    assert!(text.contains("alpha"), "viewport was {text:?}");
    assert!(text.contains("beta"), "viewport was {text:?}");

    rs.update(&mut term).unwrap();
    assert_ne!(rs.dirty(), Dirty::Clean);
}

#[test]
fn selection_text_extracts_range() {
    let mut term = Terminal::new(40, 5, 0, Callbacks::default()).unwrap();
    term.vt_write(b"hello world\r\nsecond line");
    // "world" on row 0, columns 6..=10.
    let text = term.selection_text((6, 0), (10, 0)).unwrap();
    assert_eq!(text.trim_end(), "world");
    // Multi-row selection spans the line break.
    let text = term.selection_text((6, 0), (5, 1)).unwrap();
    assert!(text.contains("world"), "{text:?}");
    assert!(text.contains("second"), "{text:?}");
    // Out-of-bounds endpoint is None, not a panic.
    assert!(term.selection_text((0, 0), (0, 200)).is_none());
}

#[test]
fn selection_text_absolute_preserves_soft_wraps() {
    let mut term = Terminal::new(10, 3, 1000, Callbacks::default()).unwrap();
    term.vt_write(b"abcdefghijklmno");

    let text = term.selection_text_absolute((0, 0), (4, 1)).unwrap();
    assert_eq!(text.trim_end(), "abcdefghijklmno");
}

#[test]
fn vt_replay_preserves_a_hyperlink_across_soft_wrapped_rows() {
    let url = "http://10.16.0.7:8000/probe/B?encoded=a%2Fb&duplicate=1&duplicate=2#frag-B";
    let bytes = format!("\x1b]8;;{url}\x1b\\{url}\x1b]8;;\x1b\\");
    let mut source = Terminal::new(20, 8, 1000, Callbacks::default()).unwrap();
    source.vt_write(bytes.as_bytes());

    // The source text is a single logical link even though its display spans
    // several physical rows. A replay must retain every query item and the
    // fragment, rather than stopping at the first soft-wrap boundary.
    let source_text = source.selection_text_absolute((0, 0), (19, 7)).unwrap();
    assert!(source_text.contains("duplicate=2"), "source text was {source_text:?}");
    assert!(source_text.contains("#frag-B"), "source text was {source_text:?}");

    let replay = source.vt_replay_bounded_bytes(1024 * 1024).unwrap();
    assert!(replay.windows(url.len()).any(|window| window == url.as_bytes()));

    let mut target = Terminal::new(20, 8, 1000, Callbacks::default()).unwrap();
    target.vt_write(&replay);
    let target_text = target.selection_text_absolute((0, 0), (19, 7)).unwrap();
    assert_eq!(target_text, source_text, "replayed soft-wrap text changed");
    assert!(target_text.contains("duplicate=2"), "target text was {target_text:?}");
    assert!(target_text.contains("#frag-B"), "target text was {target_text:?}");
}

#[test]
fn vt_replay_preserves_plain_url_text_across_soft_wrapped_rows() {
    let url = b"http://0.0.0.0:8000/probe/B?encoded=a%2Fb&duplicate=1&duplicate=2#frag-B";
    let mut source = Terminal::new(20, 8, 1000, Callbacks::default()).unwrap();
    source.vt_write(url);

    let source_text = source.selection_text_absolute((0, 0), (19, 7)).unwrap();
    assert_eq!(source_text.trim_end(), String::from_utf8_lossy(url));

    let replay = source.vt_replay_bounded_bytes(1024 * 1024).unwrap();
    let mut target = Terminal::new(20, 8, 1000, Callbacks::default()).unwrap();
    target.vt_write(&replay);
    let target_text = target.selection_text_absolute((0, 0), (19, 7)).unwrap();
    assert_eq!(target_text, source_text, "replayed plain URL text changed");
    assert!(target_text.contains("duplicate=2"), "target text was {target_text:?}");
    assert!(target_text.contains("#frag-B"), "target text was {target_text:?}");
}

/// Source terminal with history: numbered short lines, a long line that
/// soft-wraps at the source width, and enough lines after it that the long
/// line is in the scrollback.
fn terminal_with_wrapped_history(cols: u16, long: &str) -> Terminal {
    let mut source = Terminal::new(cols, 6, 1000, Callbacks::default()).unwrap();
    for i in 0..30 {
        source.vt_write(format!("before-{i:02}\r\n").as_bytes());
    }
    source.vt_write(long.as_bytes());
    source.vt_write(b"\r\n");
    for i in 0..20 {
        source.vt_write(format!("after-{i:02}\r\n").as_bytes());
    }
    source.vt_write(b"$ ");
    source
}

fn long_line(len: usize) -> String {
    (0..len).map(|i| char::from(b'a' + (i % 26) as u8)).collect()
}

#[test]
fn history_replay_keeps_soft_wraps_so_the_line_reflows_at_a_new_width() {
    // A 60-character line soft-wrapped at 54 columns (54 + 6), restored from
    // a replay and then shown at 48 columns, must re-flow to 48 + 12 as the
    // live terminal does, not stay split where the old width wrapped it.
    let long = long_line(60);
    let mut source = terminal_with_wrapped_history(54, &long);
    assert!(source.history_rows() > 0, "the long line must be in the history");

    let replay = source.vt_replay_bounded_bytes(1024 * 1024).unwrap();
    let mut target = Terminal::new(54, 6, 1000, Callbacks::default()).unwrap();
    target.vt_write(&replay);
    assert_eq!(target.plain_text().unwrap(), source.plain_text().unwrap());
    assert_eq!(target.history_rows(), source.history_rows(), "physical rows moved");
    assert_eq!(target.cursor_position(), source.cursor_position());

    source.resize(48, 6, 8, 16).unwrap();
    target.resize(48, 6, 8, 16).unwrap();
    let source_text = source.plain_text().unwrap();
    let target_text = target.plain_text().unwrap();
    let expected = format!("\n{}\n{}\n", &long[..48], &long[48..]);
    assert!(source_text.contains(&expected), "{source_text:?}");
    assert_eq!(target_text, source_text, "the restored line did not re-flow");
}

#[test]
fn history_replay_keeps_rows_where_a_wrap_cannot_be_reprinted() {
    // A wrapped row whose continuation was erased at its start cannot be
    // re-created by printing on; the replay keeps that row's break and every
    // physical row in place.
    let long = format!("{}\x1b[1K", long_line(30));
    let mut source = terminal_with_wrapped_history(20, &long);
    let replay = source.vt_replay_bounded_bytes(1024 * 1024).unwrap();
    let mut target = Terminal::new(20, 6, 1000, Callbacks::default()).unwrap();
    target.vt_write(&replay);
    assert_eq!(target.plain_text().unwrap(), source.plain_text().unwrap());
    assert_eq!(target.history_rows(), source.history_rows(), "physical rows moved");
    assert_eq!(target.cursor_position(), source.cursor_position());
}

#[test]
fn history_replay_keeps_a_wide_character_soft_wrap() {
    // 5 + 32 cells at 20 columns: the first row ends in the spacer a wide
    // character leaves when it wraps.
    let wide = format!("wide {}", "中文".repeat(8));
    let mut source = terminal_with_wrapped_history(20, &wide);
    let replay = source.vt_replay_bounded_bytes(1024 * 1024).unwrap();
    let mut target = Terminal::new(20, 6, 1000, Callbacks::default()).unwrap();
    target.vt_write(&replay);
    assert_eq!(target.plain_text().unwrap(), source.plain_text().unwrap());
    assert_eq!(target.history_rows(), source.history_rows(), "physical rows moved");

    source.resize(26, 6, 8, 16).unwrap();
    target.resize(26, 6, 8, 16).unwrap();
    assert_eq!(target.plain_text().unwrap(), source.plain_text().unwrap());
}

#[test]
fn selection_text_absolute_spans_scrolled_out_rows() {
    let mut term = Terminal::new(20, 3, 1000, Callbacks::default()).unwrap();
    for i in 0..8 {
        term.vt_write(format!("line{i:02}\r\n").as_bytes());
    }
    let sb = term.scrollbar().unwrap();
    assert!(sb.scrolled_back() || sb.offset > 0, "{sb:?}");

    let text = term.selection_text_absolute((0, 0), (5, 1)).unwrap();
    assert!(text.contains("line00"), "{text:?}");
    assert!(text.contains("line01"), "{text:?}");
}

#[test]
fn scrollbar_tracks_scrollback() {
    let mut term = Terminal::new(20, 4, 1000, Callbacks::default()).unwrap();
    for i in 0..20 {
        term.vt_write(format!("line{i}\r\n").as_bytes());
    }
    let sb = term.scrollbar().unwrap();
    assert_eq!(sb.len, 4);
    assert!(sb.total > sb.len, "{sb:?}");
    assert!(!sb.scrolled_back(), "{sb:?}");
    term.scroll_delta(-5);
    let sb = term.scrollbar().unwrap();
    assert!(sb.scrolled_back(), "{sb:?}");
}

#[test]
fn wide_chars_have_spacer_cells() {
    let mut term = Terminal::new(10, 2, 0, Callbacks::default()).unwrap();
    term.vt_write("世界".as_bytes());
    let mut rs = RenderState::new().unwrap();
    rs.update(&mut term).unwrap();
    rs.walk_rows(|row, _, cells| {
        if row == 0 {
            assert_eq!(cells[0].text, "世");
            assert_eq!(cells[1].text, "");
            assert_eq!(cells[2].text, "界");
        }
    })
    .unwrap();
}

#[test]
fn cell_colors_preserve_palette_specs() {
    let mut term = Terminal::new(10, 2, 0, Callbacks::default()).unwrap();
    term.vt_write(b"\x1b[31mA\x1b[38;5;196mB\x1b[48;5;236m \x1b[38;2;1;2;3mC\x1b[0m");

    let rows = snapshot_cells(&mut term);
    let row = &rows[0];
    assert_eq!(row[0].text, "A");
    assert_eq!(row[0].fg, ColorSpec::Palette(1));
    assert_eq!(row[0].bg, ColorSpec::Default);
    assert_eq!(row[1].text, "B");
    assert_eq!(row[1].fg, ColorSpec::Palette(196));
    assert_eq!(row[1].bg, ColorSpec::Default);
    assert_eq!(row[2].text, " ");
    assert_eq!(row[2].fg, ColorSpec::Palette(196));
    assert_eq!(row[2].bg, ColorSpec::Palette(236));
    assert_eq!(row[3].text, "C");
    assert_eq!(row[3].fg, ColorSpec::Rgb(Rgb { r: 1, g: 2, b: 3 }));
    assert_eq!(row[3].bg, ColorSpec::Palette(236));
    assert_eq!(row[4].fg, ColorSpec::Default);
    assert_eq!(row[4].bg, ColorSpec::Default);
}

#[test]
fn erased_cells_preserve_indexed_and_rgb_background_specs() {
    let mut indexed = Terminal::new(5, 1, 0, Callbacks::default()).unwrap();
    indexed.vt_write(b"\x1b[48;5;100m\x1b[K");
    let rows = snapshot_cells(&mut indexed);
    assert!(rows[0].iter().all(|cell| cell.text.is_empty()));
    assert!(rows[0].iter().all(|cell| cell.bg == ColorSpec::Palette(100)));

    let mut rgb = Terminal::new(5, 1, 0, Callbacks::default()).unwrap();
    rgb.vt_write(b"\x1b[48;2;1;2;3m\x1b[K");
    let rows = snapshot_cells(&mut rgb);
    assert!(rows[0].iter().all(|cell| cell.text.is_empty()));
    assert!(rows[0].iter().all(|cell| cell.bg == ColorSpec::Rgb(Rgb { r: 1, g: 2, b: 3 })));
}

#[test]
fn render_state_reports_palette_overrides() {
    let mut term = Terminal::new(5, 1, 0, Callbacks::default()).unwrap();
    term.vt_write(b"\x1b]4;1;#010203\x07");

    let mut rs = RenderState::new().unwrap();
    rs.update(&mut term).unwrap();
    assert!(rs.palette_overridden(1));
    assert_eq!(rs.palette_color(1), Rgb { r: 1, g: 2, b: 3 });
    assert!(!rs.palette_overridden(2));
}

#[test]
fn terminal_tracks_same_valued_osc_palette_overrides_and_resets() {
    let mut term = Terminal::new(5, 1, 0, Callbacks::default()).unwrap();
    let mut defaults = [None; 256];
    defaults[1] = Some(Rgb { r: 0x44, g: 0x55, b: 0x66 });
    term.set_default_palette(&defaults);

    assert!(!term.palette_overridden(1));
    term.vt_write(b"\x1b]4;1;#445566\x07");
    assert!(term.palette_overridden(1));

    let mut state = RenderState::new().unwrap();
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(1), Rgb { r: 0x44, g: 0x55, b: 0x66 });
    assert!(!state.palette_overridden(1), "value equality cannot identify authored state");

    term.vt_write(b"\x1b]4;2;rgb:01/");
    term.vt_write(b"02/03\x1b\\");
    assert!(term.palette_overridden(2));
    term.vt_write(b"\x1b]4;5;#050505;;6;#060606\x1b\\");
    assert!(term.palette_overridden(5));
    assert!(term.palette_overridden(6));
    term.vt_write(b"\x1b]4;3;?\x07");
    assert!(!term.palette_overridden(3));

    term.vt_write(b"\x1b]21;7=#070707;8=rgb:08/08/08;foreground=#ffffff\x1b\\");
    assert!(term.palette_overridden(7));
    assert!(term.palette_overridden(8));
    term.vt_write(b"\x1b]21;7=;8=?\x1b\\");
    assert!(!term.palette_overridden(7));
    assert!(term.palette_overridden(8), "query must not alter authored state");

    // Protocol integers are plain ASCII decimal (ghostty-next lib/parse_int):
    // no digit separators and no sign.
    let default_eighteen = state.palette_color(18);
    term.vt_write(b"\x1b]21;1_8=#112233;_19=#ffffff;20_=#ffffff\x1b\\");
    assert!(!term.palette_overridden(18), "OSC 21 keys take no digit separators");
    assert!(!term.palette_overridden(19), "OSC 21 must reject a leading underscore");
    assert!(!term.palette_overridden(20), "OSC 21 must reject a trailing underscore");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(18), default_eighteen);

    term.vt_write(b"\x1b]4;+19;#223344;-0;#001122;20_;#ffffff\x1b\\");
    assert!(!term.palette_overridden(19), "OSC 4 indices take no sign");
    assert!(!term.palette_overridden(0), "OSC 4 indices take no sign");
    assert!(!term.palette_overridden(20), "OSC 4 must reject a trailing underscore");
    term.vt_write(b"\x1b]4;19;#223344;0;#001122\x1b\\");
    assert!(term.palette_overridden(19));
    assert!(term.palette_overridden(0));
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(19), Rgb { r: 0x22, g: 0x33, b: 0x44 });
    assert_eq!(state.palette_color(0), Rgb { r: 0x00, g: 0x11, b: 0x22 });
    let original_nine = state.palette_color(9);
    term.vt_write(b"\x9d4;9;#090909\x07");
    assert!(term.palette_overridden(9), "standalone C1 OSC is normalized before dispatch");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(9), Rgb { r: 9, g: 9, b: 9 });
    term.vt_write(b"\x1b]104;9\x07");
    assert!(!term.palette_overridden(9));
    term.vt_write(b"\xc2\x9d4;9;#090909\x07");
    assert!(!term.palette_overridden(9), "UTF-8 C1 is printable text, not an OSC opener");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(9), original_nine);

    term.vt_write(b"\x1bPab\x18\x1b]4;10;#0a0a0a\x07");
    assert!(term.palette_overridden(10), "CAN must abort a non-OSC control string");
    term.vt_write(b"\x1bPab\x1b\x1a\x1b]4;11;#0b0b0b\x07");
    assert!(term.palette_overridden(11), "SUB must abort after an escape in a control string");
    term.vt_write(b"\x1b]4;12;#0c0c0c\x1b");
    assert!(term.palette_overridden(12), "OSC must commit at a split ST's ESC boundary");
    term.vt_write(b"\\");
    assert!(term.palette_overridden(12));
    term.vt_write(b"\x1b]4;13;#0d\x000d0d\x07");
    assert!(term.palette_overridden(13), "OSC must ignore embedded C0 bytes like Ghostty");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(13), Rgb { r: 13, g: 13, b: 13 });

    term.vt_write(b"\x1b\x07]4;14;#0e0e0e\x07");
    assert!(term.palette_overridden(14), "C0 controls must preserve Ghostty's ESC state");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(14), Rgb { r: 14, g: 14, b: 14 });

    let mut oversized = b"\x1b]4;16;#101010".to_vec();
    oversized.extend(std::iter::repeat_n(b';', 2048));
    oversized.push(0x07);
    term.vt_write(&oversized);
    assert!(!term.palette_overridden(16), "Ghostty rejects fixed OSC capture overflow");
    state.update(&mut term).unwrap();
    assert_ne!(state.palette_color(16), Rgb { r: 16, g: 16, b: 16 });

    term.vt_write(b"\x1b]4;15;#0f0f0f;bad;#010101\x07");
    assert!(term.palette_overridden(15), "valid OSC 4 prefix must survive a malformed pair");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(15), Rgb { r: 15, g: 15, b: 15 });

    term.vt_write(b"\x1b]4;21;#212121\x07");
    term.vt_write(b"\x1b]104;21\x9d4;22;#222222\x07");
    assert!(!term.palette_overridden(21), "normalized C1 OSC commits the preceding reset");
    assert!(term.palette_overridden(22), "normalized C1 OSC begins the following override");
    term.vt_write(b"\x1bPq\x9d4;22;#222222\x07");
    assert!(term.palette_overridden(22), "C1 OSC must leave DCS and begin an OSC");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(22), Rgb { r: 0x22, g: 0x22, b: 0x22 });

    term.vt_write(b"\x1b]4;23;#232323\x07");
    term.vt_write(b"\x1b]21;23=\xff\x07");
    assert!(term.palette_overridden(23), "invalid UTF-8 Kitty values must not become resets");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(23), Rgb { r: 0x23, g: 0x23, b: 0x23 });

    term.vt_write(b"\x1b]4;0;#101010\x07");
    let mut too_many_kitty_requests = b"\x1b]21;".to_vec();
    for request in 0..527 {
        if request > 0 {
            too_many_kitty_requests.push(b';');
        }
        too_many_kitty_requests.extend_from_slice(b"0=");
    }
    too_many_kitty_requests.extend_from_slice(b"\x1b\\");
    term.vt_write(&too_many_kitty_requests);
    assert!(term.palette_overridden(0), "Ghostty rejects OSC 21 beyond 526 requests");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(0), Rgb { r: 0x10, g: 0x10, b: 0x10 });

    let default_sixteen = state.palette_color(16);
    term.vt_write(b"\x1b]4;16;#161616\x18");
    assert!(!term.palette_overridden(16), "CAN cancels the OSC (ghostty-next)");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(16), default_sixteen);
    term.vt_write(b"\x1bPab\x1b]4;17;#171717\x07");
    assert!(term.palette_overridden(17), "ESC must leave DCS before the next OSC");
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(17), Rgb { r: 0x17, g: 0x17, b: 0x17 });

    term.vt_write(b"\x1b]104;1\x1b\\");
    assert!(!term.palette_overridden(1));
    assert!(term.palette_overridden(2));
    term.vt_write(b"\x1b]104\x07");
    assert!(!term.palette_overridden(2));

    term.vt_write(b"\x1b]4;4;#010203\x07");
    assert!(term.palette_overridden(4));
    term.vt_write(b"\x1b]104;260\x1b\\");
    assert!(
        term.palette_overridden(4),
        "resetting Ghostty's italic special color must not clear palette overrides"
    );
    let revision_before_ris = term.color_revision();
    let reapply_before_ris = term.color_reapply_revision();
    let default_four = {
        let mut fresh = Terminal::new(80, 2, 0, Callbacks::default()).unwrap();
        let mut fresh_state = RenderState::new().unwrap();
        fresh_state.update(&mut fresh).unwrap();
        fresh_state.palette_color(4)
    };
    term.vt_write(b"\x1bc");
    assert!(!term.palette_overridden(4), "RIS resets palette overrides (ghostty-next)");
    assert_ne!(term.color_revision(), revision_before_ris, "RIS must trigger frontend reapply");
    assert_ne!(
        term.color_reapply_revision(),
        reapply_before_ris,
        "RIS must advance the forced palette-reapply revision"
    );
    state.update(&mut term).unwrap();
    assert_eq!(state.palette_color(4), default_four);
}

#[test]
fn vt_write_returns_the_exact_normalized_stream_across_split_utf8_and_c1_controls() {
    let mut term = Terminal::new(80, 2, 0, Callbacks::default()).unwrap();
    let chunks: &[&[u8]] = &[
        b"\xc2",
        b"\x9fUTF8-continued ",
        b"\x9fignored",
        b"\x9c",
        b"\x9d4;9;#090909",
        b"\x9c",
        b"VISIBLE",
    ];
    let mut emitted = Vec::new();
    for chunk in chunks {
        emitted.extend_from_slice(term.vt_write_with_normalized(chunk).as_ref());
    }

    assert_eq!(emitted, b"\xc2\x9fUTF8-continued \x1b_ignored\x1b\\\x1b]4;9;#090909\x1b\\VISIBLE");
    assert!(term.palette_overridden(9));
    assert!(term.viewport_text().unwrap().contains("VISIBLE"));
}

#[test]
fn color_overrides_are_sparse_and_resets_return_to_embedder_defaults() {
    let mut term = Terminal::new(5, 1, 0, Callbacks::default()).unwrap();
    term.set_default_colors(
        Some(Rgb { r: 220, g: 221, b: 222 }),
        Some(Rgb { r: 10, g: 11, b: 12 }),
        Some(Rgb { r: 30, g: 31, b: 32 }),
    );
    let mut palette = [None; 256];
    palette[3] = Some(Rgb { r: 40, g: 41, b: 42 });
    term.set_default_palette(&palette);
    assert_no_dynamic_color_overrides(&term.color_overrides());

    term.vt_write(b"\x1b]4;3;#010203\x07\x1b]10;#111213\x07\x1b]11;#212223\x07\x1b]12;#313233\x07");
    let colors = term.color_overrides();
    assert_eq!(colors.palette[3], Some(Rgb { r: 1, g: 2, b: 3 }));
    assert_eq!(colors.foreground, Some(Rgb { r: 17, g: 18, b: 19 }));
    assert_eq!(colors.background, Some(Rgb { r: 33, g: 34, b: 35 }));
    assert_eq!(colors.cursor, Some(Rgb { r: 49, g: 50, b: 51 }));

    term.vt_write(b"\x1b]104;3\x07\x1b]110\x07\x1b]111\x07\x1b]112\x07");
    assert_no_dynamic_color_overrides(&term.color_overrides());
}

#[test]
fn color_override_authorship_survives_equal_defaults_fragmentation_and_queries() {
    let foreground = Rgb { r: 17, g: 18, b: 19 };
    let palette_color = Rgb { r: 1, g: 2, b: 3 };
    let mut term = Terminal::new(5, 1, 0, Callbacks::default()).unwrap();
    term.set_default_colors(Some(foreground), None, None);
    let mut palette = [None; 256];
    palette[3] = Some(palette_color);
    term.set_default_palette(&palette);

    // Queries do not author state, even when split across writes.
    term.vt_write(b"\x1b]10;");
    term.vt_write(b"?\x1b\\\x1b]4;3;?\x07");
    assert_no_dynamic_color_overrides(&term.color_overrides());

    // Setting exactly the embedder default is still application-authored.
    term.vt_write(b"\x1b]10;#111213\x1b");
    term.vt_write(b"\\\x1b]4;3;#010203");
    term.vt_write(b"\x07");
    let colors = term.color_overrides();
    assert_eq!(colors.foreground, Some(foreground));
    assert_eq!(colors.palette[3], Some(palette_color));

    term.vt_write(b"\x1b]110\x1b\\\x1b]104;3\x07");
    assert_no_dynamic_color_overrides(&term.color_overrides());
}

#[test]
fn color_override_tracker_handles_c1_osc_and_st_without_misreading_utf8() {
    let mut term = Terminal::new(5, 1, 0, Callbacks::default()).unwrap();
    term.vt_write("❝👍".as_bytes());
    assert_no_dynamic_color_overrides(&term.color_overrides());

    term.vt_write(b"\x9d10;#010203");
    term.vt_write(b"\x9c\x1b]4;7;#040506");
    term.vt_write(b"\x9c");
    let colors = term.color_overrides();
    assert_eq!(colors.foreground, Some(Rgb { r: 1, g: 2, b: 3 }));
    assert_eq!(colors.palette[7], Some(Rgb { r: 4, g: 5, b: 6 }));

    term.vt_write(b"\x9d110\x9c\x9d104;7\x9c");
    assert_no_dynamic_color_overrides(&term.color_overrides());
}

#[test]
fn theme_portable_replay_omits_terminal_color_osc_state() {
    let mut source = Terminal::new(20, 2, 100, Callbacks::default()).unwrap();
    source.vt_write(
        b"\x1b]4;3;#010203\x07\x1b]10;#111213\x07\x1b]11;#212223\x07\
          \x1b]12;#313233\x07hello",
    );
    let portable = source.vt_replay_bounded_theme_portable(1024 * 1024).unwrap();
    let replay_text = String::from_utf8_lossy(&portable);
    for color_osc in ["\x1b]4;", "\x1b]10;", "\x1b]11;", "\x1b]12;"] {
        assert!(!replay_text.contains(color_osc), "portable replay leaked {color_osc:?}");
    }

    let mut target = Terminal::new(20, 2, 100, Callbacks::default()).unwrap();
    target.set_default_colors(
        Some(Rgb { r: 240, g: 241, b: 242 }),
        Some(Rgb { r: 4, g: 5, b: 6 }),
        Some(Rgb { r: 7, g: 8, b: 9 }),
    );
    target.vt_write(&portable);
    assert_no_dynamic_color_overrides(&target.color_overrides());
    assert!(target.viewport_text().unwrap().contains("hello"));
}

/// zsh PROMPT_SP pads a partial line past the right edge so the terminal
/// wraps, returns to column 0 and starts the prompt there (OSC 133;A). A
/// resize must not reflow the prompt onto the padded row: the shell redraws
/// it from column 0, so a joined prompt leaves a stale copy on screen.
/// ghostty-next 59a70ffc6 (OSC 133 prompts start their own logical line).
#[test]
fn osc133_prompt_after_padded_partial_line_stays_on_its_own_line_across_resize() {
    let mut term = Terminal::new(10, 5, 1000, Callbacks::default()).unwrap();
    term.vt_write(b"ab%        \r \r");
    term.vt_write(b"\x1b]133;A;redraw=0\x07$ \x1b]133;B\x07ls");

    term.resize(20, 5, 8, 16).unwrap();
    let mut rs = RenderState::new().unwrap();
    rs.update(&mut term).unwrap();
    let lines = rs.text_lines().unwrap();
    assert_eq!(lines[0], "ab%", "padded row after widening: {lines:?}");
    assert_eq!(lines[1], "$ ls", "prompt row after widening: {lines:?}");

    term.resize(6, 5, 8, 16).unwrap();
    rs.update(&mut term).unwrap();
    let lines = rs.text_lines().unwrap();
    assert!(lines.iter().any(|line| line == "$ ls"), "prompt row after narrowing: {lines:?}");
    assert!(
        !lines.iter().any(|line| line.contains('%') && line.contains('$')),
        "prompt joined the padded row: {lines:?}"
    );
}

#[test]
fn empty_kitty_graphics_probe_keeps_checkpoint_replay_readable() {
    let mut term = Terminal::new(20, 4, 100, Callbacks::default()).unwrap();
    let accepted = term.vt_write_with_normalized(b"ready\x1b_G\x1b\\");
    assert_eq!(accepted.as_ref(), b"ready".as_slice());
    assert!(term.vt_stream_is_ground());
    term.vt_replay_bounded(1024 * 1024)
        .expect("an empty Kitty capability probe must not poison replay capture");
}

#[test]
fn oversized_kitty_upload_is_not_resumable() {
    let mut term = Terminal::new(20, 4, 100, Callbacks::default()).unwrap();
    term.set_kitty_inflight_storage_limit(64);
    let mut upload = b"\x1b_Ga=t,t=d,f=24,i=197,s=1,v=1,m=1,q=2;".to_vec();
    upload.resize(1024, b'A');
    term.vt_write(&upload);

    assert!(term.discard_unreplayable_replay().is_some());
    assert!(term.vt_replay_resumes_stream());
}

#[test]
fn completed_oversized_kitty_chunk_is_not_can_recoverable() {
    let mut term = Terminal::new(20, 4, 100, Callbacks::default()).unwrap();
    term.set_kitty_inflight_storage_limit(64);
    let mut chunk = b"\x1b_Ga=t,t=d,f=24,i=197,s=1,v=1,m=1,q=2;".to_vec();
    chunk.resize(1024, b'A');
    chunk.extend_from_slice(b"\x1b\\");
    term.vt_write(&chunk);

    assert!(term.vt_replay_resumes_stream());
    assert!(term.discard_unreplayable_replay().is_none());
}

#[test]
fn completed_kitty_overflow_blocks_later_control_string_recovery() {
    for size in [1024, 1_048_577] {
        for header in [b"\x1b_Gm=0;".as_slice(), b"\x1b]2;"] {
            let mut term = Terminal::new(20, 4, 100, Callbacks::default()).unwrap();
            term.set_kitty_inflight_storage_limit(64);
            let mut first = b"\x1b_Ga=t,t=d,f=24,i=197,s=1,v=1,m=1,q=2;".to_vec();
            first.resize(1024, b'A');
            first.extend_from_slice(b"\x1b\\");
            term.vt_write(&first);

            let mut active = header.to_vec();
            active.resize(size, b'B');
            term.vt_write(&active);

            assert!(
                term.discard_unreplayable_replay().is_none(),
                "CAN cannot recover a lost completed prefix: header={header:?}, size={size}"
            );
            assert!(matches!(term.vt_replay_bounded(2 * 1024 * 1024), Err(Error::OutOfSpace)));
        }
    }
}

/// The Mac viewer loads a Ghostty config, whose default
/// `grapheme-width-method = unicode` turns DEC mode 2027 on. The host grid
/// must measure graphemes the same way, or the viewer and the daemon put
/// the cursor in different columns after an emoji (and reflow differently on
/// resize). It must also survive a full reset, as Ghostty's default does.
#[test]
fn grapheme_clustering_is_on_by_default_like_the_ghostty_viewer() {
    let mut term = Terminal::new(20, 4, 1000, Callbacks::default()).unwrap();
    assert!(term.mode(2027, false), "mode 2027 must default on");
    term.vt_write("\u{2764}\u{fe0f}x".as_bytes());
    assert_eq!(term.cursor_position(), Some((3, 0)), "VS16 emoji is two columns wide");
    term.vt_write(b"\x1bc");
    assert!(term.mode(2027, false), "a full reset keeps the default");
    term.vt_write(b"\x1b[?2027l");
    assert!(!term.mode(2027, false), "programs may still turn it off");
}

// Resize audit item 7: a cell-pixel-only resize keeps the history rows, so
// it must not make frontends read the history pages again.
#[test]
fn resize_audit_cell_pixel_only_resize_keeps_the_history_epoch() {
    let mut term = Terminal::new(10, 4, 1000, Callbacks::default()).unwrap();
    term.resize(10, 4, 8, 16).unwrap();
    for line in 0..20 {
        term.vt_write(format!("line {line}\r\n").as_bytes());
    }
    let epoch = term.history_epoch();
    term.resize(10, 4, 9, 18).unwrap();
    assert_eq!(term.history_epoch(), epoch, "pixel-only resize");
    term.resize(12, 4, 9, 18).unwrap();
    assert_ne!(term.history_epoch(), epoch, "a grid resize reflows the history");
}

/// The screen text with trailing blanks and trailing empty rows removed.
fn trimmed_text(term: &mut Terminal) -> String {
    let text = term.plain_text().unwrap();
    let lines: Vec<&str> = text.lines().map(str::trim_end).collect();
    let end = lines.iter().rposition(|line| !line.is_empty()).map_or(0, |i| i + 1);
    lines[..end].join("\n")
}

/// manaflow-ai/cmux#21341: a Powerlevel10k "lean, 2 lines" prompt under
/// Ghostty's zsh integration. Each narrowing step must let zsh's SIGWINCH
/// redraw replace the whole prompt, not leave a copy of line 1 above it.
/// libghostty-vt clears a prompt on resize only after the shell opts in
/// with `133;A;redraw=1` (the C API defaults to no redraw), so the prompt
/// here opts in.
#[test]
fn resize_narrowing_a_padded_two_line_prompt_leaves_no_copy_of_line_one() {
    // zsh draws the prompt: line 1 padded close to the width, then line 2.
    // p10k owns PS1, so the integration marks it again at zle-line-init
    // with 133;P;k=i and 133;B, on line 2.
    fn prompt(line_one: &str) -> Vec<u8> {
        format!(
            "\x1b]133;A;cl=line;redraw=1\x07{line_one}\r\n> \x1b]133;B\x07\x1b]133;P;k=i\x07\x1b]133;B\x07"
        )
        .into_bytes()
    }
    // zsh's redraw after SIGWINCH: it knows the prompt had two rows, so it
    // moves up one row, erases below and draws the prompt for the new width.
    fn redraw(line_one: &str) -> Vec<u8> {
        let mut out = b"\r\x1b[1A\x1b[J".to_vec();
        out.extend(prompt(line_one));
        out
    }

    let mut term = Terminal::new(10, 6, 1000, Callbacks::default()).unwrap();
    term.vt_write(b"out\r\n");
    term.vt_write(&prompt("abcdefghi"));
    for (cols, line_one) in [(8u16, "abcdefg"), (6, "abcde")] {
        term.resize(cols, 6, 8, 16).unwrap();
        term.vt_write(&redraw(line_one));
        assert_eq!(
            trimmed_text(&mut term),
            format!("out\n{line_one}\n>"),
            "after narrowing to {cols} columns"
        );
    }
}

/// `pwd_is` answers what comparing `pwd()` would, without building a
/// `String`: before any OSC 7, after one, after a change, and for a pwd that
/// is not valid UTF-8 (never equal; the caller then reads `pwd`).
#[test]
fn pwd_is_matches_pwd_without_allocating() {
    let mut term = Terminal::new(40, 4, 100, Callbacks::default()).unwrap();
    assert_eq!(term.pwd(), None);
    assert!(term.pwd_is(None));
    assert!(!term.pwd_is(Some("/tmp")));
    for path in ["/tmp", "/Users/someone/src/project", "/tmp"] {
        term.vt_write(format!("\x1b]7;file://host{path}\x07").as_bytes());
        let pwd = term.pwd();
        assert!(term.pwd_is(pwd.as_deref()), "pwd_is disagrees with pwd {pwd:?}");
        assert!(!term.pwd_is(None));
        assert!(!term.pwd_is(Some("/elsewhere")));
    }
    term.vt_write(b"\x1b]7;file://host/bad\xff\x07");
    if let Some(pwd) = term.pwd()
        && pwd.contains('\u{fffd}')
    {
        assert!(!term.pwd_is(Some(&pwd)));
    }
}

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
