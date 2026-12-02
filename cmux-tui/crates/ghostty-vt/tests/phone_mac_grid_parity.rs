//! The iOS terminal's golden behavior (docs/specs/ios-terminal-golden-behavior.md): the phone restores the Mac's
//! terminal as the Mac has it, and keeps following it.
//!
//! Leo, 2026-11-29: "well ios terminal still doesnt look restored". Leo, 2026-11-30: "the phone got the resized like
//! 59 or whatever 72 38 39 32 etc thing from the mac and then the mac itself was feeding that representation to the
//! phone".
//!
//! The Mac side is a ghostty-vt terminal at the Mac's grid, fed a recorded byte stream. The phone side is what the
//! phone's surface restores from: the Mac terminal's GHOSTSNP snapshot (READY), restored with
//! `Terminal::restore_snapshot_ready` (the decoder the phone's surface and the pair-e2e grid parity leg's
//! `phone_grid` read), then fed the same live bytes after it. Both draw with one theme. Each scenario asserts the
//! spec's rules: the same grid size (never the phone's own re-wrap), the same runs (text, resolved colors,
//! attributes, wide glyph spans) on every row, the same default colors, and the same after live output and a
//! Mac-side resize.
//!
//! The on-device leg (scripts/ci/ios_grid_parity.py, a `Pair-E2E-Grid-Parity: 1` trailer) checks the real phone
//! surface against a real Mac app; this file is the fast gate that runs on every change to the terminal code
//! (ci/steps.d/ios-terminal-parity.toml).

use ghostty_vt::{Callbacks, RenderState, Rgb, SnapshotPhase, StyledRun, Terminal};

const SCROLLBACK: usize = 1 << 20;
const FG: Rgb = Rgb {
    r: 0xd8,
    g: 0xd9,
    b: 0xda,
};
const BG: Rgb = Rgb {
    r: 0x13,
    g: 0x14,
    b: 0x15,
};

/// What a viewer shows: its grid size, default colors and every row's runs.
#[derive(Debug, PartialEq, Eq)]
struct Grid {
    cols: u16,
    rows: u16,
    default_fg: Rgb,
    default_bg: Rgb,
    runs: Vec<Vec<StyledRun>>,
}

fn theme(term: &mut Terminal) {
    let mut palette: [Option<Rgb>; 256] = [None; 256];
    palette[1] = Some(Rgb {
        r: 0xff,
        g: 0x55,
        b: 0x55,
    });
    term.set_default_palette(&palette);
    term.set_default_colors(Some(FG), Some(BG), None);
}

fn grid(term: &mut Terminal) -> Grid {
    let mut state = RenderState::new().expect("render state");
    state.update(term).expect("render state update");
    let frame = state.build_frame().expect("frame");
    let (cols, rows) = state.size();
    let (default_bg, default_fg) = state.default_colors();
    Grid {
        cols,
        rows,
        default_fg,
        default_bg,
        runs: frame.runs(),
    }
}

fn mac(cols: u16, rows: u16) -> Terminal {
    let mut term =
        Terminal::new(cols, rows, SCROLLBACK, Callbacks::default()).expect("mac terminal");
    theme(&mut term);
    term
}

/// The phone's terminal as it restores from the Mac's snapshot.
fn phone_restore(mac: &Terminal) -> Terminal {
    let snapshot = mac
        .encode_snapshot(SnapshotPhase::Complete)
        .expect("encode snapshot");
    let mut term = Terminal::restore_snapshot_ready(&snapshot, SCROLLBACK, Callbacks::default())
        .expect("restore READY");
    theme(&mut term);
    term
}

fn first_diff(mac: &Grid, phone: &Grid) -> String {
    for (row, (a, b)) in mac.runs.iter().zip(phone.runs.iter()).enumerate() {
        if a != b {
            return format!("row {row}: mac={a:?}\n phone={b:?}");
        }
    }
    format!("rows: mac={} phone={}", mac.runs.len(), phone.runs.len())
}

#[track_caller]
fn assert_parity(scenario: &str, mac: &mut Terminal, phone: &mut Terminal) {
    let (m, p) = (grid(mac), grid(phone));
    assert_eq!(
        (p.cols, p.rows),
        (m.cols, m.rows),
        "{scenario}: the phone's grid is the Mac's grid"
    );
    assert_eq!(
        (p.default_fg, p.default_bg),
        (m.default_fg, m.default_bg),
        "{scenario}: the phone's default colors are the Mac's"
    );
    assert!(
        m == p,
        "{scenario}: the phone shows the Mac's cells\n{}",
        first_diff(&m, &p)
    );
}

/// Restore, then the live bytes after it reach both, as the link sends them.
fn check(scenario: &str, cols: u16, rows: u16, before: &[u8], live: &[u8]) {
    let mut m = mac(cols, rows);
    m.vt_write(before);
    let mut p = phone_restore(&m);
    assert_parity(&format!("{scenario} (restored)"), &mut m, &mut p);
    if !live.is_empty() {
        m.vt_write(live);
        p.vt_write(live);
        assert_parity(&format!("{scenario} (live after restore)"), &mut m, &mut p);
    }
}

/// The pair-e2e grid parity leg's shell screen (ios_grid_parity.COLOR_SCRIPT's output): 16 colors, bold and dim, the
/// 256-color cube and true color.
fn color_screen() -> Vec<u8> {
    let mut out = b"\x1b[H\x1b[2J".to_vec();
    for i in 0..8 {
        out.extend(
            format!(
                "\x1b[3{i}mfg{i} \x1b[1mbold\x1b[22m \x1b[4{i}m bg \x1b[0m \x1b[9{i}mbright{i}\x1b[0m \x1b[2mdim\x1b[0m row {i:02}\r\n"
            )
            .bytes(),
        );
    }
    for i in [21u32, 46, 93, 160, 202, 226, 244, 250] {
        out.extend(
            format!("\x1b[38;5;{i}mc256-{i:03}\x1b[0m \x1b[48;5;{i}m   \x1b[0m \x1b[38;2;{i};100;200mrgb-{i:03}\x1b[0m\r\n")
                .bytes(),
        );
    }
    out.extend(b"GRID-PARITY-READY\r\n$ ");
    out
}

#[test]
fn a_color_shell_screen_restores_cell_for_cell() {
    check(
        "color screen",
        72,
        38,
        &color_screen(),
        b"echo \x1b[1;31mlive\x1b[0m\r\n$ ",
    );
}

#[test]
fn the_phone_keeps_the_macs_columns_and_never_rewraps() {
    // A line longer than the phone's own 45 columns: on the Mac's 72 it wraps once at 72, and so must the phone.
    let long: Vec<u8> = (0..130).map(|i| b'a' + (i % 26) as u8).collect();
    let mut before = long;
    before.extend(b"\r\n$ ");
    check("long line", 72, 38, &before, b"");
    let mut m = mac(72, 38);
    m.vt_write(&before);
    let p = phone_restore(&m);
    assert_eq!(
        (p.cols(), p.rows()),
        (72, 38),
        "the restored grid is the Mac's 72x38, not the phone's"
    );
}

#[test]
fn wide_glyphs_and_emoji_span_the_same_cells() {
    check(
        "wide glyphs",
        40,
        10,
        "界面 テスト 👍🏽 é\u{301} 🇯🇵 end\r\n\x1b[1m漢字\x1b[0m x\r\n".as_bytes(),
        "\u{1f600} live\r\n".as_bytes(),
    );
}

#[test]
fn a_full_screen_app_on_the_alternate_screen_restores_and_scrolls_one_row() {
    // less-like: the alternate screen, a scroll region, reverse-video status line.
    let mut before = b"$ less file\r\n\x1b[?1049h\x1b[H\x1b[2J".to_vec();
    for n in 1..=23 {
        before.extend(format!("line {n:04}\r\n").bytes());
    }
    before.extend(b"\x1b[7mfile lines 1-23\x1b[27m");
    // One row down: the Mac's app scrolls its region by one (what a one-row drag on the phone asks for).
    let live = b"\x1b[1;23r\x1b[23;1H\n\x1b[r\x1b[22;1Hline 0024\x1b[K\x1b[24;1H\x1b[7mfile lines 2-24\x1b[27m\x1b[K";
    check("alternate screen", 80, 24, &before, live);
    // Leaving the app brings the primary screen back on both.
    let mut m = mac(80, 24);
    m.vt_write(&before);
    let mut p = phone_restore(&m);
    m.vt_write(b"\x1b[?1049l$ ");
    p.vt_write(b"\x1b[?1049l$ ");
    assert_parity("alternate screen left", &mut m, &mut p);
}

#[test]
fn program_color_overrides_survive_the_restore() {
    // OSC 4 (palette entry), OSC 10/11 (default fg/bg) set by the program, not the theme.
    check(
        "osc color overrides",
        60,
        12,
        b"\x1b]4;2;rgb:12/34/56\x07\x1b]10;rgb:ee/dd/cc\x07\x1b]11;rgb:01/02/03\x07\x1b[32mgreen?\x1b[0m plain\r\n",
        b"\x1b[32mstill\x1b[0m\r\n",
    );
}

#[test]
fn a_busy_scrollback_restores_the_bottom_screen() {
    let mut before = Vec::new();
    for n in 0..400 {
        before.extend(format!("\x1b[3{}mline {n:04}\x1b[0m\r\n", n % 8).bytes());
    }
    check("scrollback", 72, 38, &before, b"tail\r\n");
}

#[test]
fn a_mac_side_resize_after_restore_reaches_the_phone_as_the_macs_new_grid() {
    // The Mac's grid changes (another viewer, a split): the phone follows the Mac's new size, it does not keep or
    // pick its own.
    let mut m = mac(72, 38);
    m.vt_write(&color_screen());
    let mut p = phone_restore(&m);
    for (cols, rows) in [(59, 38), (72, 39), (32, 20)] {
        m.resize(cols, rows, 8, 16).expect("mac resize");
        p.resize(cols, rows, 8, 16).expect("phone follows");
        assert_parity(&format!("resize to {cols}x{rows}"), &mut m, &mut p);
        let mut fresh = phone_restore(&m);
        assert_parity(&format!("restore at {cols}x{rows}"), &mut m, &mut fresh);
    }
}

#[test]
fn an_unfinished_escape_sequence_at_restore_completes_on_the_phone() {
    // The snapshot is taken mid-sequence; the rest arrives live after the restore.
    check(
        "split escape",
        40,
        6,
        b"plain \x1b[38;2;200;10",
        b"0;30mtruecolor\x1b[0m done\r\n",
    );
}
