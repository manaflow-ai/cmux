//! The cases of the resize-equivalence test (`parity.rs`,
//! `projection_matches_a_real_resize_cell_by_cell`): a byte stream, the
//! program's own redraw after a resize, and the phone grids it goes through.

use super::{recorded, s, synthetic};

/// A named run of phone grids.
pub(super) type Sequence = (&'static str, &'static [(usize, usize)]);

/// Sizes the phone's terminal takes at 12 pt (a 7.2 by 15.6 pt cell, 6 pt
/// side padding): iPhone portrait 52x38, its keyboard up 52x20, landscape
/// 112x17, its keyboard up 112x7, a small phone 43x33, the largest text
/// 33x30, and a grid wider than the Mac's (an iPad) 140x50.
const SEQUENCES: [Sequence; 3] = [
    ("rotate+keyboard", &[(52, 38), (52, 20), (52, 38), (112, 17), (112, 7), (52, 38)]),
    ("small+large text", &[(43, 33), (33, 30), (43, 33)]),
    ("wider than the Mac", &[(140, 50), (52, 38)]),
];

pub(super) type Redraw = Box<dyn Fn(usize, usize) -> Vec<u8>>;

pub(super) struct ResizeCase {
    pub(super) name: String,
    pub(super) host: (usize, usize),
    pub(super) before: Vec<u8>,
    /// The program's own bytes after a resize to (cols, rows).
    pub(super) redraw: Redraw,
    /// Width-independent bytes after the last resize.
    pub(super) after: Vec<u8>,
    /// The phone grids it goes through ([`SEQUENCES`], or its own where
    /// the first grid must be smaller than a later one).
    pub(super) sequences: &'static [Sequence],
    pub(super) note: &'static str,
}

fn no_redraw() -> Redraw {
    Box::new(|_, _| Vec::new())
}

/// A shell's redraw of its prompt line on SIGWINCH, the way a correct line
/// editor does it: back to the start of the line at the new width, clear to
/// the end of the screen, reprint prompt and buffer.
fn prompt_redraw(line: &'static str) -> Redraw {
    Box::new(move |cols, _| {
        let width = unicode_width::UnicodeWidthStr::width(line);
        let up = width.saturating_sub(1) / cols.max(1);
        let mut out = String::from("\r");
        if up > 0 {
            out += &format!("\x1b[{up}A");
        }
        out += "\x1b[J";
        out += line;
        out.into_bytes()
    })
}

/// What an inline TUI leaves on the primary screen: `lines` numbered rows
/// and two status rows, with the cursor two rows above the last one (its
/// input line), so rows with text are below the cursor's row.
fn inline_frame(lines: usize) -> String {
    let mut out = String::new();
    for line in 1..=lines {
        out += &format!("line {line}\r\n");
    }
    out + "status a\r\nstatus b\x1b[2A\r"
}

/// A full-screen TUI that lays itself out for its grid.
fn tui_frame(cols: usize, rows: usize) -> Vec<u8> {
    let mut out = String::from("\x1b[H\x1b[2J");
    let title = format!(" PID USER %CPU COMMAND {cols}x{rows} ");
    out += &format!("\x1b[1;1H\x1b[7m{title:<cols$}\x1b[0m");
    for i in 0..rows.saturating_sub(2) {
        let cmd = format!("process-{i} ✔ 中文");
        let line = format!("{:5} user {:4.1} ", 1000 + i, (i * 7 % 100) as f32);
        out += &format!("\x1b[{};1H{line}\x1b[32m{cmd}\x1b[0m", i + 2);
    }
    out += &format!("\x1b[{rows};1H\x1b[44m status 👍 \x1b[K\x1b[0m\x1b[2;1H");
    out.into_bytes()
}

pub(super) fn resize_cases() -> Vec<ResizeCase> {
    let mut out = Vec::new();

    // Shell soft-wrap reflow: long soft-wrapped output, styled wraps, and a
    // prompt line short enough to fit every width.
    let mut sh = String::new();
    sh += "$ cat notes.txt\r\n";
    for i in 0..12 {
        sh += &format!(
            "{i:02} {}\r\n",
            "the quick brown fox jumps over the lazy dog ".repeat(i % 5 + 1)
        );
    }
    sh += "\x1b[1;31mred bold run that wraps across the phone's edge and on past the Mac's own edge as well, twice over\x1b[0m\r\n";
    sh += "hard\r\nlines\r\n";
    let line = "$ echo hi";
    sh += line;
    out.push(ResizeCase {
        name: "shell_soft_wrap_reflow".into(),
        host: (120, 40),
        before: sh.into_bytes(),
        redraw: prompt_redraw(line),
        after: s("\r\nhi\r\n$ "),
        sequences: &SEQUENCES,
        note: "",
    });

    // A typed command longer than the phone: the shell's prompt line wraps
    // at the phone's width and the shell redraws it there.
    let typed = "$ git commit -m 'projection keeps the Mac grid and rewraps it here'";
    out.push(ResizeCase {
        name: "shell_prompt_longer_than_phone".into(),
        host: (120, 40),
        before: format!("$ ls\r\nREADME.md  src\r\n{typed}").into_bytes(),
        redraw: prompt_redraw(typed),
        after: Vec::new(),
        sequences: &SEQUENCES,
        note: "",
    });

    // Wide chars, emoji, symbols, colors and attributes across the phone's
    // edges.
    let mut w = String::new();
    for cut in [31, 42, 51, 53, 111] {
        w += &"b".repeat(cut);
        w += "日本語のテキストと한국어 텍스트 中文\r\n";
    }
    w += "emoji 👍 👍🏽 👨‍👩‍👧‍👦 🏳️‍🌈 ❤️ 1️⃣ ";
    w += &"🙂".repeat(40);
    w += "\r\n";
    w += "symbols ✔ ✘ ⚠ → ← ⏺ ⎿ ● │ ─ ┌┐└┘ ╭╮╰╯  λ ∑ ≠ ≤ ∞ ";
    w += &"═".repeat(100);
    w += "\r\n";
    for (i, sgr) in [
        "1",
        "2",
        "3",
        "4",
        "4:3",
        "5",
        "7",
        "9",
        "38;5;208",
        "48;5;24",
        "38;2;255;128;0",
        "48;2;10;20;30;1",
    ]
    .iter()
    .enumerate()
    {
        w += &format!("\x1b[{sgr}m{} {}\x1b[0m\r\n", sgr, "styled ".repeat(4 + i * 2));
    }
    w += "$ ";
    out.push(ResizeCase {
        name: "wide_emoji_symbols_colors".into(),
        host: (120, 40),
        before: w.into_bytes(),
        redraw: prompt_redraw("$ "),
        after: Vec::new(),
        sequences: &SEQUENCES,
        note: "",
    });

    // Scrollback: many screens of every line length, styled.
    let mut sb = String::new();
    for i in 0..1500 {
        let len = (i * 37) % 300;
        sb += &format!("\x1b[3{}m{i:05}\x1b[0m {}\r\n", i % 8, "·".repeat(len));
    }
    sb += "$ ";
    out.push(ResizeCase {
        name: "scrollback".into(),
        host: (120, 40),
        before: sb.into_bytes(),
        redraw: prompt_redraw("$ "),
        after: Vec::new(),
        sequences: &SEQUENCES,
        note: "",
    });

    // A full-screen TUI on the alternate screen, resized while it runs, then
    // quit back to the shell.
    let mut t = s("$ for i in 1 2 3; do echo line $i of the output before the TUI opens; done\r\n");
    for i in 1..=3 {
        t.extend(s(&format!("line {i} of the output before the TUI opens\r\n")));
    }
    t.extend(s("$ top\r\n\x1b[?1049h"));
    t.extend(tui_frame(120, 40));
    out.push(ResizeCase {
        name: "full_screen_tui".into(),
        host: (120, 40),
        before: t,
        redraw: Box::new(tui_frame),
        after: s("\x1b[?1049l$ echo back\r\nback\r\n$ "),
        sequences: &SEQUENCES,
        note: "alternate screen: the phone shows the Mac's grid (scaled view); the shell it returns to is compared with the resize",
    });

    // An inline TUI with its cursor above its status rows, taller than
    // every phone grid: a change of rows keeps the picture's end at the
    // bottom. More rows bring its rows back out of the scrollback, where
    // the rules for a cursor above the last row added blank rows below.
    out.push(ResizeCase {
        name: "inline_frame_taller_than_the_phone".into(),
        host: (120, 40),
        before: inline_frame(70).into_bytes(),
        redraw: no_redraw(),
        after: Vec::new(),
        sequences: &SEQUENCES,
        note: "no redraw of its own: reflow of what it printed",
    });

    // The same below older output and a command line a shell marked (OSC
    // 133, in a shell's order: the line feed of Enter, then the start of
    // output), and shorter than the phone's larger grids: more rows bring
    // back the picture's own rows only, blank rows fill the rest, and fewer
    // rows then leave one blank row below it.
    let mut marked = String::new();
    for i in 1..=20 {
        marked += &format!("old {i}\r\n");
    }
    marked += "\x1b]133;A\x07$ \x1b]133;B\x07agent\r\n\x1b]133;C\x07";
    marked += &inline_frame(27);
    out.push(ResizeCase {
        name: "inline_frame_below_a_shell_prompt".into(),
        host: (120, 24),
        before: marked.into_bytes(),
        redraw: no_redraw(),
        after: Vec::new(),
        sequences: &[("keyboard first", &[(52, 20), (52, 38), (112, 17), (112, 7), (52, 38)])],
        note: "no redraw of its own: reflow of what it printed",
    });

    // A row below the cursor's that holds only a background color (a
    // program's erase in that color) has no text: it is no frame under the
    // cursor, so more rows are blank rows below it and nothing comes out of
    // the scrollback. The Mac's grid has the phone's rows at the first
    // step, so no row is trimmed before the rows grow.
    let mut shaded = String::new();
    for i in 1..=40 {
        shaded += &format!("line {i}\r\n");
    }
    shaded += "input\r\n\x1b[48;5;236m\x1b[K\x1b[0m\x1b[1A\r";
    out.push(ResizeCase {
        name: "background_row_below_the_cursor".into(),
        host: (120, 20),
        before: shaded.into_bytes(),
        redraw: no_redraw(),
        after: Vec::new(),
        sequences: &[("keyboard hides", &[(52, 20), (52, 38)])],
        note: "no redraw of its own: reflow of what it printed",
    });

    // Every parity corpus and recording, as a byte stream a resize reflows
    // with no redraw of its own (output already printed). The Claude Code
    // recordings are here: its own SIGWINCH redraw of the live region is not
    // recorded.
    for corpus in synthetic().into_iter().chain(recorded()) {
        let note = if corpus.name.contains("claude") {
            "the CLI's own redraw on resize is not recorded: reflow of what it printed"
        } else {
            ""
        };
        out.push(ResizeCase {
            name: corpus.name,
            host: corpus.host,
            before: corpus.bytes,
            redraw: no_redraw(),
            after: Vec::new(),
            sequences: &SEQUENCES,
            note,
        });
    }
    out
}
