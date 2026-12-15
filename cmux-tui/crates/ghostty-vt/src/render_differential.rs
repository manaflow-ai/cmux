//! Differential property for the fast frame path (#84069): for any terminal
//! program, [`RenderState::build_frame`] and [`RenderState::walk_rows`]
//! (bulk `GhosttyCellsView` decode, per-row style-id cache, next-dirty
//! partial frames) produce exactly what the pre-#84069 per-cell path
//! ([`RenderState::build_frame_reference`]) produces, frame after frame, and
//! every frame equals a full read by a fresh render state.
//!
//! One byte format drives the in-crate proptest, the cargo-fuzz target
//! `fuzz/fuzz_targets/render_frame_diff.rs`, and the crash replay over
//! `tests/fuzz_regressions/render_frame_diff/`: [`decode_program`] turns any
//! bytes into a [`RenderProgram`] (VT writes built from a vocabulary of SGR,
//! cursor, erase, scroll, palette, alt-screen and Unicode tokens, plus frame,
//! walk, resize, viewport-scroll and set-clean steps), and [`check_program`]
//! runs it.
//!
//! Each render state gets its own twin terminal fed the same program, because
//! `ghostty_render_state_update` consumes the terminal's dirty flags.

use std::fmt::Write as _;

use crate::render::{Cell, RenderFrame, RenderState};
use crate::terminal::{Callbacks, Rgb, Terminal};

const WHITE: Rgb = Rgb { r: 255, g: 255, b: 255 };
const BLACK: Rgb = Rgb { r: 0, g: 0, b: 0 };
/// Bounds keep one program fast enough for 100k proptest cases.
const MAX_STEPS: usize = 256;
const MAX_WRITE_BYTES: usize = 64 * 1024;

/// One step of a [`RenderProgram`], applied to every twin terminal or state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RenderStep {
    /// Feed bytes to the terminals.
    Write(Vec<u8>),
    /// Update every state and compare the built frames.
    Frame,
    /// Update every state and compare `walk_rows` output.
    Walk,
    /// `RenderState::set_clean` on the long-lived states.
    SetClean,
    Resize(u16, u16),
    /// Move the viewport into (negative) or out of scrollback.
    Scroll(isize),
    Bottom,
    DefaultColors(Rgb, Rgb),
}

/// A terminal size, scrollback limit, and the steps to run on it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderProgram {
    pub cols: u16,
    pub rows: u16,
    pub scrollback: usize,
    pub steps: Vec<RenderStep>,
}

struct ByteSource<'a> {
    data: &'a [u8],
    at: usize,
}

impl ByteSource<'_> {
    fn done(&self) -> bool {
        self.at >= self.data.len()
    }

    fn u8(&mut self) -> u8 {
        let byte = self.data.get(self.at).copied().unwrap_or(0);
        self.at = self.at.saturating_add(1);
        byte
    }

    fn below(&mut self, n: u8) -> u8 {
        if n == 0 { 0 } else { self.u8() % n }
    }

    fn rgb(&mut self) -> Rgb {
        Rgb { r: self.u8(), g: self.u8(), b: self.u8() }
    }
}

const UNICODE: &[&str] = &[
    "日本語",
    "e\u{301}",
    "👨\u{200d}👩\u{200d}👧\u{200d}👦",
    "漢",
    "\u{1F600}",
    "a\u{20DD}",
    "ｱ",
    "\u{2764}\u{FE0F}",
    "🇺🇸",
    "x\u{308}\u{301}\u{323}",
    "\u{200B}",
    "\u{FFFD}",
    "Ω≈ç√",
    "한글",
    "\u{0E01}\u{0E33}",
];

/// Turns arbitrary bytes into a terminal program. Total: every input decodes.
pub fn decode_program(data: &[u8]) -> RenderProgram {
    let mut src = ByteSource { data, at: 0 };
    let cols = 2 + u16::from(src.below(98));
    let rows = 1 + u16::from(src.below(40));
    // Retained scrollback storage in bytes (0 to ~1 MiB).
    let scrollback = usize::from(src.u8()) * 4096;
    let mut steps = Vec::new();
    let mut written = 0usize;
    while !src.done() && steps.len() < MAX_STEPS {
        let step = match src.below(20) {
            0..=7 => RenderStep::Write(vt_token(&mut src)),
            8 => {
                let len = usize::from(src.below(64));
                RenderStep::Write((0..len).map(|_| src.u8()).collect())
            }
            9..=11 | 19 => RenderStep::Frame,
            12 => RenderStep::Walk,
            13 => RenderStep::SetClean,
            14 => RenderStep::Resize(1 + u16::from(src.below(120)), 1 + u16::from(src.below(48))),
            15 => RenderStep::Scroll(isize::from(src.u8() as i8)),
            16 => RenderStep::Bottom,
            17 => RenderStep::DefaultColors(src.rgb(), src.rgb()),
            _ => RenderStep::Write(style_flood(&mut src)),
        };
        if let RenderStep::Write(bytes) = &step {
            written = written.saturating_add(bytes.len());
            if written > MAX_WRITE_BYTES {
                break;
            }
        }
        steps.push(step);
    }
    steps.push(RenderStep::Frame);
    RenderProgram { cols, rows, scrollback, steps }
}

fn sgr_param(src: &mut ByteSource<'_>, out: &mut String) {
    let _ = match src.below(16) {
        0 => write!(out, "0"),
        1 => write!(out, "1"),
        2 => write!(out, "2"),
        3 => write!(out, "3"),
        4 => write!(out, "4:{}", src.below(6)),
        5 => write!(out, "5"),
        6 => write!(out, "7"),
        7 => write!(out, "8"),
        8 => write!(out, "9"),
        9 => write!(out, "38;5;{}", src.u8()),
        10 => write!(out, "48;5;{}", src.u8()),
        11 => write!(out, "38;2;{};{};{}", src.u8(), src.u8(), src.u8()),
        12 => write!(out, "48;2;{};{};{}", src.u8(), src.u8(), src.u8()),
        13 => write!(out, "{}", [30, 90][usize::from(src.below(2))] + src.below(8)),
        14 => write!(out, "{}", [40, 100][usize::from(src.below(2))] + src.below(8)),
        _ => write!(
            out,
            "{}",
            ["22", "23", "24", "25", "27", "28", "29", "39", "49", "21"]
                [usize::from(src.below(10))]
        ),
    };
}

fn vt_token(src: &mut ByteSource<'_>) -> Vec<u8> {
    let mut out = String::new();
    let _ = match src.below(12) {
        0 => {
            let n = 1 + src.below(48);
            for _ in 0..n {
                out.push(char::from(b' ' + src.below(95)));
            }
            Ok(())
        }
        1 => {
            out.push_str("\x1b[");
            let n = 1 + src.below(4);
            for i in 0..n {
                if i > 0 {
                    out.push(';');
                }
                sgr_param(src, &mut out);
            }
            out.push('m');
            Ok(())
        }
        2 => write!(out, "\x1b[{};{}H", 1 + src.below(48), 1 + src.below(120)),
        3 if src.below(4) == 0 => {
            // One cluster past the fast path's 64-byte UTF-8 stack buffer.
            out.push(char::from(b'a' + src.below(26)));
            for i in 0..1 + u32::from(src.below(48)) {
                out.push(char::from_u32(0x300 + i % 0x70).unwrap_or('\u{301}'));
            }
            Ok(())
        }
        3 => {
            let n = 1 + src.below(6);
            for _ in 0..n {
                out.push_str(UNICODE[usize::from(src.below(UNICODE.len() as u8))]);
            }
            Ok(())
        }
        4 => write!(
            out,
            "{}",
            ["\x1b[K", "\x1b[1K", "\x1b[2K", "\x1b[J", "\x1b[1J", "\x1b[2J", "\x1b[5X", "\x1b[3J"]
                [usize::from(src.below(8))]
        ),
        5 => match src.below(3) {
            0 => write!(
                out,
                "\x1b]4;{};rgb:{:02x}/{:02x}/{:02x}\x07",
                src.u8(),
                src.u8(),
                src.u8(),
                src.u8()
            ),
            1 => write!(out, "\x1b]104;{}\x07", src.u8()),
            _ => write!(out, "\x1b]104\x07"),
        },
        6 => {
            for _ in 0..1 + src.below(8) {
                out.push_str("\r\n");
            }
            Ok(())
        }
        7 => {
            let n = 1 + src.below(5);
            match src.below(8) {
                0 => write!(out, "\x1b[{n}L"),
                1 => write!(out, "\x1b[{n}M"),
                2 => write!(out, "\x1b[{n}@"),
                3 => write!(out, "\x1b[{n}P"),
                4 => write!(out, "\x1b[{n}S"),
                5 => write!(out, "\x1b[{n}T"),
                6 => write!(out, "\x1b[{};{}r", 1 + src.below(20), 1 + src.below(48)),
                _ => write!(out, "\x1b[r"),
            }
        }
        8 => write!(
            out,
            "{}",
            ["\x1b[?1049h", "\x1b[?1049l", "\x1b[?47h", "\x1b[?47l"][usize::from(src.below(4))]
        ),
        9 => match src.below(4) {
            0 => write!(out, "\x1b]10;rgb:{:02x}/{:02x}/{:02x}\x07", src.u8(), src.u8(), src.u8()),
            1 => write!(out, "\x1b]11;rgb:{:02x}/{:02x}/{:02x}\x07", src.u8(), src.u8(), src.u8()),
            2 => write!(out, "\x1b]110\x07"),
            _ => write!(out, "\x1b]111\x07"),
        },
        10 => write!(
            out,
            "{}",
            ["\t", "\x08", "\r", "\x1b[?7l", "\x1b[?7h", "\x1b[?5h", "\x1b[?5l", "\x1bD", "\x1bM"]
                [usize::from(src.below(9))]
        ),
        _ => write!(out, "\x1b]8;;https://e.x/{}\x07link\x1b]8;;\x07", src.u8()),
    };
    out.into_bytes()
}

/// Many cells, each with its own 24-bit fg/bg: more distinct styles in one
/// row than the fast path's 32-slot style cache holds, so slots collide.
fn style_flood(src: &mut ByteSource<'_>) -> Vec<u8> {
    let seed = src.u8();
    let n = 1 + usize::from(src.below(160));
    let mut out = String::new();
    for i in 0..n {
        let v = (i as u32).wrapping_mul(2_654_435_761).wrapping_add(u32::from(seed));
        let [a, b, c, d] = v.to_le_bytes();
        let _ = write!(
            out,
            "\x1b[{};38;2;{a};{b};{c};48;5;{d}m{}",
            1 + (i % 9),
            char::from(b'A' + (i % 26) as u8)
        );
    }
    out.push_str("\x1b[0m");
    out.into_bytes()
}

fn configured_terminal(program: &RenderProgram) -> Result<Terminal, String> {
    let mut term =
        Terminal::new(program.cols, program.rows, program.scrollback, Callbacks::default())
            .map_err(|e| format!("Terminal::new: {e}"))?;
    // Every cmux terminal has configured default colors (see render_row_reuse.rs).
    term.set_default_colors(Some(WHITE), Some(BLACK), None);
    Ok(term)
}

fn apply_to_terminal(step: &RenderStep, term: &mut Terminal) -> Result<(), String> {
    match step {
        RenderStep::Write(bytes) => term.vt_write(bytes),
        RenderStep::Resize(cols, rows) => {
            term.resize(*cols, *rows, 8, 16).map_err(|e| format!("resize: {e}"))?;
        }
        RenderStep::Scroll(delta) => term.scroll_delta(*delta),
        RenderStep::Bottom => term.scroll_to_bottom(),
        RenderStep::DefaultColors(fg, bg) => term.set_default_colors(Some(*fg), Some(*bg), None),
        RenderStep::Frame | RenderStep::Walk | RenderStep::SetClean => {}
    }
    Ok(())
}

fn first_row_difference(
    what: &str,
    got: &[impl AsRef<[Cell]>],
    want: &[impl AsRef<[Cell]>],
) -> Option<String> {
    if got.len() != want.len() {
        return Some(format!("{what}: {} rows vs {} rows", got.len(), want.len()));
    }
    for (y, (g, w)) in got.iter().zip(want).enumerate() {
        let (g, w) = (g.as_ref(), w.as_ref());
        if g == w {
            continue;
        }
        if g.len() != w.len() {
            return Some(format!("{what}: row {y} has {} cells vs {}", g.len(), w.len()));
        }
        for (x, (gc, wc)) in g.iter().zip(w).enumerate() {
            if gc != wc {
                return Some(format!("{what}: row {y} col {x}:\n  fast: {gc:?}\n  ref:  {wc:?}"));
            }
        }
    }
    None
}

/// The fresh-read comparison ignores one known libghostty dirty-tracking gap:
/// overwriting a wrapped wide char turns the previous row's blank spacer head
/// narrow without dirtying that row, so a long-lived render state keeps the
/// `SpacerHead` width (both the fast and the reference path; a blank either
/// way). Fixed in manaflow-ai/ghostty-next#105; drop this once the
/// ghostty-next pin includes it and un-ignore
/// `tests::stale_spacer_head_after_overwriting_a_wrapped_wide_char`.
fn without_known_dirty_gaps(rows: &[crate::render::RenderRow]) -> Vec<Vec<Cell>> {
    rows.iter()
        .map(|row| {
            row.iter()
                .map(|cell| {
                    let mut cell = cell.clone();
                    if cell.width == crate::render::CellWidth::SpacerHead && cell.text.is_empty() {
                        cell.width = crate::render::CellWidth::Narrow;
                    }
                    cell
                })
                .collect()
        })
        .collect()
}

fn compare_frames(
    fast: &RenderFrame,
    reference: &RenderFrame,
    fresh: &RenderFrame,
) -> Option<String> {
    if fast.dirty != reference.dirty {
        return Some(format!("dirty: fast {:?} ref {:?}", fast.dirty, reference.dirty));
    }
    if fast.size != reference.size {
        return Some(format!("size: fast {:?} ref {:?}", fast.size, reference.size));
    }
    if fast.dirty_rows != reference.dirty_rows {
        return Some(format!(
            "dirty_rows: fast {:?} ref {:?}",
            fast.dirty_rows, reference.dirty_rows
        ));
    }
    if fast.cursor != reference.cursor || fast.default_colors != reference.default_colors {
        return Some("cursor or default colors differ".to_string());
    }
    first_row_difference("fast vs reference frame", fast.styled_rows(), reference.styled_rows())
        .or_else(|| {
            first_row_difference(
                "fast vs fresh full read",
                &without_known_dirty_gaps(fast.styled_rows()),
                &without_known_dirty_gaps(fresh.styled_rows()),
            )
        })
}

type Walked = Vec<(usize, bool, Vec<Cell>)>;

/// Runs a program; `Err` names the first divergence (or a panic-free FFI
/// failure that hit one path and not the other).
pub fn check_program(program: &RenderProgram) -> Result<(), String> {
    let mut fast_term = configured_terminal(program)?;
    let mut ref_term = configured_terminal(program)?;
    let mut fresh_term = configured_terminal(program)?;
    let new_state = || RenderState::new().map_err(|e| format!("RenderState::new: {e}"));
    let mut fast = new_state()?;
    let mut reference = new_state()?;

    for (index, step) in program.steps.iter().enumerate() {
        let at = |msg: String| format!("step {index} ({step:?}): {msg}");
        let results = [
            apply_to_terminal(step, &mut fast_term),
            apply_to_terminal(step, &mut ref_term),
            apply_to_terminal(step, &mut fresh_term),
        ];
        if results.iter().any(Result::is_err) {
            if results.iter().all(Result::is_err) {
                continue;
            }
            return Err(at(format!("twin terminals disagree: {results:?}")));
        }
        match step {
            RenderStep::Frame => {
                let f = fast.update(&mut fast_term).and_then(|()| fast.build_frame());
                let r = reference
                    .update(&mut ref_term)
                    .and_then(|()| reference.build_frame_reference());
                let mut fresh_state = new_state()?;
                let t = fresh_state
                    .update(&mut fresh_term)
                    .and_then(|()| fresh_state.build_frame_reference());
                match (f, r, t) {
                    (Ok(f), Ok(r), Ok(t)) => {
                        if let Some(diff) = compare_frames(&f, &r, &t) {
                            return Err(at(diff));
                        }
                    }
                    (f, r, t) => {
                        let (f, r, t) = (f.is_ok(), r.is_ok(), t.is_ok());
                        if f != r || f != t {
                            return Err(at(format!("frame ok: fast {f} ref {r} fresh {t}")));
                        }
                    }
                }
            }
            RenderStep::Walk => {
                let mut got: Walked = Vec::new();
                let mut want: Walked = Vec::new();
                let f = fast.update(&mut fast_term).and_then(|()| {
                    fast.walk_rows(|y, dirty, cells| {
                        got.push((y, dirty, cells.to_vec()));
                    })
                });
                let r = reference.update(&mut ref_term).and_then(|()| {
                    reference.walk_rows_reference(|y, dirty, cells| {
                        want.push((y, dirty, cells.to_vec()));
                    })
                });
                // A fresh terminal read keeps the third twin in step.
                let mut fresh_state = new_state()?;
                let _ = fresh_state.update(&mut fresh_term);
                if f.is_ok() != r.is_ok() {
                    return Err(at(format!("walk ok: fast {} ref {}", f.is_ok(), r.is_ok())));
                }
                let flags = |w: &Walked| w.iter().map(|(y, d, _)| (*y, *d)).collect::<Vec<_>>();
                if flags(&got) != flags(&want) {
                    return Err(at(format!(
                        "walk dirty flags: fast {:?} ref {:?}",
                        flags(&got),
                        flags(&want)
                    )));
                }
                let rows = |w: &Walked| w.iter().map(|(_, _, c)| c.clone()).collect::<Vec<_>>();
                if let Some(diff) = first_row_difference("walk_rows", &rows(&got), &rows(&want)) {
                    return Err(at(diff));
                }
            }
            RenderStep::SetClean => {
                fast.set_clean();
                reference.set_clean();
            }
            _ => {}
        }
    }
    Ok(())
}

/// [`decode_program`] then [`check_program`]: the fuzz/replay entry point.
pub fn check_bytes(data: &[u8]) -> Result<(), String> {
    check_program(&decode_program(data))
}

/// Shrinks a failing program for crash triage (ddmin over steps, then over
/// each write's bytes, at most `MINIMIZE_TRIALS` runs): the result still
/// fails [`check_program`].
pub fn minimize_program(program: &RenderProgram) -> RenderProgram {
    let mut trials = 0usize;
    let mut fails = |p: &RenderProgram| {
        trials += 1;
        trials <= MINIMIZE_TRIALS && check_program(p).is_err()
    };
    let mut best = program.clone();
    if !fails(&best) {
        return best;
    }
    let steps = ddmin(best.steps.clone(), |steps| {
        fails(&RenderProgram { steps: steps.to_vec(), ..best.clone() })
    });
    best.steps = steps;
    for index in 0..best.steps.len() {
        let Some(RenderStep::Write(bytes)) = best.steps.get(index).cloned() else { continue };
        let shrunk = ddmin(bytes, |bytes| {
            let mut trial = best.clone();
            if let Some(step) = trial.steps.get_mut(index) {
                *step = RenderStep::Write(bytes.to_vec());
            }
            fails(&trial)
        });
        if let Some(step) = best.steps.get_mut(index) {
            *step = RenderStep::Write(shrunk);
        }
    }
    best
}

const MINIMIZE_TRIALS: usize = 4000;

/// Zeller's ddmin, complement-only: drop chunks while `fails` holds.
fn ddmin<T: Clone>(mut items: Vec<T>, mut fails: impl FnMut(&[T]) -> bool) -> Vec<T> {
    let mut chunks = 2usize;
    while items.len() >= 2 {
        let size = items.len().div_ceil(chunks);
        let mut reduced = false;
        let mut start = 0;
        while start < items.len() {
            let end = (start + size).min(items.len());
            let mut trial = items.clone();
            trial.drain(start..end);
            if fails(&trial) {
                items = trial;
                chunks = (chunks - 1).max(2);
                reduced = true;
                break;
            }
            start = end;
        }
        if !reduced {
            if chunks >= items.len() {
                break;
            }
            chunks = (chunks * 2).min(items.len());
        }
    }
    if items.len() == 1 && fails(&[]) {
        items.clear();
    }
    items
}

/// The worst-case programs named in `scripts/measure/worst-case-inputs.md`.
pub fn worst_case_programs() -> Vec<(&'static str, RenderProgram)> {
    let full_rewrite = |cols: u16, rows: u16, distinct: bool| {
        let mut steps = Vec::new();
        for frame in 0..4u32 {
            let mut text = String::from("\x1b[H");
            for y in 0..rows {
                let _ = write!(text, "\x1b[{};1H", y + 1);
                for x in 0..cols {
                    let v = (u32::from(y) * u32::from(cols) + u32::from(x)) ^ (frame << 20);
                    let [a, b, c, _] = v.wrapping_mul(2_654_435_761).to_le_bytes();
                    if distinct {
                        let _ = write!(text, "\x1b[38;2;{a};{b};{c};48;2;{c};{a};{b}m");
                    } else if x % 10 == 0 {
                        let _ = write!(text, "\x1b[3{}m", (x / 10 + y) % 8);
                    }
                    text.push(char::from(b'!' + ((x + frame as u16) % 90) as u8));
                }
            }
            text.push_str("\x1b[0m");
            steps.push(RenderStep::Write(text.into_bytes()));
            steps.push(RenderStep::Frame);
        }
        steps.push(RenderStep::Walk);
        RenderProgram { cols, rows, scrollback: 1 << 20, steps }
    };
    let huge_scrollback = {
        let mut steps = Vec::new();
        let mut text = String::new();
        for i in 0..20_000u32 {
            let _ = write!(
                text,
                "\x1b[3{}mline {i} 漢字 e\u{301} \x1b[48;5;{}m bg \x1b[0m\r\n",
                i % 8,
                i % 256
            );
        }
        steps.push(RenderStep::Write(text.into_bytes()));
        steps.push(RenderStep::Frame);
        for delta in [-5_000isize, -7, 3, -12_000, 40] {
            steps.push(RenderStep::Scroll(delta));
            steps.push(RenderStep::Frame);
        }
        steps.push(RenderStep::Bottom);
        steps.push(RenderStep::Frame);
        RenderProgram { cols: 120, rows: 40, scrollback: 64 << 20, steps }
    };
    vec![
        ("full-screen-dirty", full_rewrite(200, 50, false)),
        ("every-cell-distinct-style", full_rewrite(200, 50, true)),
        ("huge-scrollback", huge_scrollback),
    ]
}

#[cfg(test)]
mod tests {
    use proptest::prelude::*;

    use super::*;

    fn assert_ok(result: Result<(), String>) {
        if let Err(diff) = result {
            panic!("fast frame path diverged from the pre-#84069 reference: {diff}");
        }
    }

    #[test]
    fn worst_case_programs_match_reference() {
        for (name, program) in worst_case_programs() {
            if let Err(diff) = check_program(&program) {
                panic!("{name}: {diff}");
            }
        }
    }

    #[test]
    fn style_change_between_frames_reaches_the_frame() {
        // Same cells, same text, only the style (and so, possibly, a reused
        // style id) changes between frames: the per-row cache must not carry
        // the old style into the next frame.
        let mut steps = Vec::new();
        for sgr in ["1;31", "4:3;38;5;196", "7;48;2;1;2;3", "0", "9;38;2;9;8;7", "1;31"] {
            steps.push(RenderStep::Write(format!("\x1b[H\x1b[{sgr}mabc\x1b[0m").into_bytes()));
            steps.push(RenderStep::Frame);
            steps.push(RenderStep::Write(
                format!("\x1b]4;196;rgb:{0:02x}/40/80\x07", sgr.len() * 20).into_bytes(),
            ));
            steps.push(RenderStep::Frame);
        }
        assert_ok(check_program(&RenderProgram { cols: 20, rows: 4, scrollback: 1 << 16, steps }));
    }

    /// Minimal case of the divergence `fast_frames_match_reference` found
    /// (PROPTEST_CASES=20000): fast and reference agree, a fresh read differs.
    #[test]
    #[ignore = "libghostty dirty gap; un-ignore with the ghostty-next pin that has manaflow-ai/ghostty-next#105"]
    fn stale_spacer_head_after_overwriting_a_wrapped_wide_char() {
        let w = |s: &str| RenderStep::Write(s.as_bytes().to_vec());
        let steps = vec![
            w("\x1b[?1049h"),
            RenderStep::Frame,
            w("\x1b[K日本語日本語"),
            RenderStep::Frame,
            w("\x1b[5X\x1b[?7l"),
            RenderStep::Frame,
            w("\r "),
            RenderStep::Frame,
        ];
        let program = RenderProgram { cols: 3, rows: 3, scrollback: 0, steps };
        let mut term = configured_terminal(&program).unwrap();
        let mut state = RenderState::new().unwrap();
        for step in &program.steps {
            apply_to_terminal(step, &mut term).unwrap();
            if *step == RenderStep::Frame {
                state.update(&mut term).unwrap();
                let frame = state.build_frame().unwrap();
                let mut fresh = RenderState::new().unwrap();
                let mut twin = configured_terminal(&program).unwrap();
                for s in &program.steps {
                    apply_to_terminal(s, &mut twin).unwrap();
                    if std::ptr::eq(s, step) {
                        break;
                    }
                }
                fresh.update(&mut twin).unwrap();
                let want = fresh.build_frame().unwrap();
                assert_eq!(frame.styled_rows(), want.styled_rows());
            }
        }
    }

    #[test]
    fn decode_is_total_on_edge_inputs() {
        for data in [&[][..], &[0], &[255; 64], &[19; 300]] {
            assert_ok(check_bytes(data));
        }
    }

    /// Replays every crash the scheduled fuzz job committed, and the seed corpus.
    #[test]
    fn fuzz_regressions_replay() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        // Committed crashes, then the fuzz seed corpus.
        let dirs = ["tests/fuzz_regressions/render_frame_diff", "fuzz/corpus/render_frame_diff"];
        let entries = dirs.iter().filter_map(|dir| std::fs::read_dir(root.join(dir)).ok());
        for entry in entries.flatten().flatten() {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') || name.ends_with(".md") || !path.is_file() {
                continue;
            }
            let data = std::fs::read(&path).unwrap();
            if let Err(diff) = check_bytes(&data) {
                panic!("{}: {diff}", path.display());
            }
        }
    }

    /// Triage: `RENDER_DIFF_BYTES="[1, 2, ...]" cargo test -p ghostty-vt --lib
    /// minimize_render_divergence -- --ignored --nocapture` prints the
    /// minimal program for a failing proptest/fuzz input.
    #[test]
    #[ignore = "triage tool: set RENDER_DIFF_BYTES"]
    fn minimize_render_divergence() {
        let raw = std::env::var("RENDER_DIFF_BYTES").unwrap_or_default();
        let data: Vec<u8> = raw
            .split(|c: char| !c.is_ascii_digit())
            .filter(|s| !s.is_empty())
            .map(|s| s.parse().unwrap())
            .collect();
        let program = decode_program(&data);
        let minimal = minimize_program(&program);
        println!(
            "MINIMAL cols={} rows={} scrollback={}",
            minimal.cols, minimal.rows, minimal.scrollback
        );
        for step in &minimal.steps {
            match step {
                RenderStep::Write(bytes) => {
                    println!("MINIMAL Write({:?})", String::from_utf8_lossy(bytes));
                }
                other => println!("MINIMAL {other:?}"),
            }
        }
        println!("MINIMAL result: {:?}", check_program(&minimal));
    }

    proptest! {
        // PROPTEST_CASES overrides (256 by default; the scheduled job sets 100000).
        #![proptest_config(ProptestConfig {
            failure_persistence: None,
            ..ProptestConfig::default()
        })]

        #[test]
        fn fast_frames_match_reference(data in prop::collection::vec(any::<u8>(), 0..2048)) {
            let result = check_bytes(&data);
            prop_assert!(result.is_ok(), "{}", result.err().unwrap_or_default());
        }
    }
}
