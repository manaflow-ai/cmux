//! 2000 Claessen & Hughes QuickCheck-style stateful property-based differential oracle
//! with delta-debugging minimal-counterexample shrinking for `cmux-terminal-prediction`.
//!
//! Runs deterministically in <2 s across thousands of randomized seeds covering:
//! 1. `TerminalOutputScanner::skim()` vs `scan()` differential equivalence (return value + post-state)
//! 2. `TerminalOutputScanner` chunk-boundary invariance (whole vs random splits vs 1-byte chunks)
//! 3. `TerminalPredictionEngine` + `PredictionOverlayLayout` stateful invariant oracle
//! 4. `TerminalPredictionEngine::observed_output()` chunk-split differential equivalence
//! 5. Self-test verifying the minimal-counterexample shrinker reduces injected faults to 1-2 steps

use cmux_terminal_prediction::{
    OutputSignal, OutputSkim, PredictedGlyph, PredictionConfiguration, PredictionOverlayLayout,
    Standing, Status, TerminalOutputScanner, TerminalPredictionEngine,
};
use std::collections::BTreeSet;
use std::time::Duration;

/// Deterministic SplitMix64 PRNG (zero external dependencies, reproducible from a single u64 seed).
#[derive(Clone, Debug)]
struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed ^ 0x9E37_79B9_7F4A_7C15)
    }

    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn usize(&mut self, bound: usize) -> usize {
        if bound <= 1 { 0 } else { (self.next_u64() as usize) % bound }
    }

    fn bool(&mut self, pct: usize) -> bool {
        self.usize(100) < pct
    }

    fn choose<T: Copy>(&mut self, items: &[T]) -> T {
        items[self.usize(items.len())]
    }
}

/// Delta-debugging (ddmin) minimal-counterexample shrinker for any sequence `Vec<T>`.
///
/// Given a predicate `fails(&[T]) -> bool` that returns `true` on the original counterexample,
/// shrinks the sequence down to a 1-minimal failing subsequence (removing half-chunks, then
/// progressively smaller chunks, then single elements) with an optional element-level shrinker.
fn shrink_seq<T: Clone>(
    initial: &[T],
    fails: &impl Fn(&[T]) -> bool,
    shrink_elem: &impl Fn(&T) -> Vec<T>,
) -> Vec<T> {
    let mut best = initial.to_vec();
    if best.len() <= 1 || !fails(&best) {
        return best;
    }

    // Phase 1: Zeller's ddmin chunk removal (O(log N) for small minimal counterexamples).
    let mut gran = 2usize;
    while best.len() > 1 {
        let len = best.len();
        let chunk = len.div_ceil(gran);
        let mut reduced = false;
        let mut start = 0;
        while start < len {
            let end = (start + chunk).min(len);
            // Try the complement (removing [start..end]).
            let mut candidate = Vec::with_capacity(len - (end - start));
            candidate.extend_from_slice(&best[..start]);
            candidate.extend_from_slice(&best[end..]);
            if !candidate.is_empty() && fails(&candidate) {
                best = candidate;
                gran = (gran - 1).max(2);
                reduced = true;
                break;
            }
            // Try just the slice [start..end] itself.
            if end - start < len && fails(&best[start..end]) {
                best = best[start..end].to_vec();
                gran = 2;
                reduced = true;
                break;
            }
            start = end;
        }
        if !reduced {
            if gran >= len {
                break;
            }
            gran = (gran * 2).min(len);
        }
    }

    // Phase 2: Element-level shrinking (e.g., shorter byte payloads, smaller deltas).
    let mut improved = true;
    while improved {
        improved = false;
        for idx in 0..best.len() {
            for smaller in shrink_elem(&best[idx]) {
                let mut candidate = best.clone();
                candidate[idx] = smaller;
                if fails(&candidate) {
                    best = candidate;
                    improved = true;
                    break;
                }
            }
        }
    }

    best
}

/// Generates an adversarial VT100/ANSI/CSI/OSC/DCS/APC/SGR/UTF-8/C0/C1 byte stream.
fn gen_vt_bytes(rng: &mut Rng, max_tokens: usize) -> Vec<u8> {
    const TOKENS: &[&[u8]] = &[
        b"a",
        b"Z",
        b" ",
        b"\x08",                 // BS
        b"\x08 \x08",            // BS SP BS erase
        b"\r",                   // CR
        b"\n",                   // LF
        b"\x07",                 // BEL
        b"\t",                   // TAB
        b"\x1b",                 // bare ESC
        b"\x1b\\",               // ST
        b"\x1b7",                // DECSC
        b"\x1b8",                // DECRC
        b"\x1bc",                // RIS full reset
        b"\x1b(B",               // charset intermediate
        b"\x1b[K",               // EL
        b"\x1b[P",               // DCH
        b"\x1b[D",               // CUB
        b"\x1b[1D",              // CUB 1
        b"\x1b[2D",              // CUB 2
        b"\x1b[C",               // CUF
        b"\x1b[H",               // CUP home
        b"\x1b[2;5H",            // CUP row 2 col 5
        b"\x1b[0m",              // SGR reset
        b"\x1b[8m",              // SGR conceal on
        b"\x1b[28m",             // SGR conceal off
        b"\x1b[1;8;31m",         // compound SGR conceal on
        b"\x1b[0;32m",           // compound SGR reset
        b"\x1b[38;5;8m",         // 256-color fg (8 must NOT trigger conceal!)
        b"\x1b[38:5:8m",         // colon-subparam 256-color fg
        b"\x1b[48;2;8;8;8m",     // RGB bg (8 must NOT trigger conceal!)
        b"\x1b[#p",              // XTPUSHSGR
        b"\x1b[#q",              // XTPOPSGR
        b"\x1b[?1049h",          // enter alt screen
        b"\x1b[?1049l",          // leave alt screen
        b"\x1b[?47h",            // legacy alt screen on
        b"\x1b[?47l",            // legacy alt screen off
        b"\x1b[?1047h",          // alt screen 1047 on
        b"\x1b[?1047l",          // alt screen 1047 off
        b"\x1b[?25l",            // hide cursor
        b"\x1b[?25h",            // show cursor
        b"\x1b[?2004h",          // bracketed paste on
        b"\x1b[?2004l",          // bracketed paste off
        b"\x1b[?2026h",          // sync output begin
        b"\x1b[?2026l",          // sync output end
        b"\x1b]0;title\x07",     // OSC title BEL
        b"\x1b]133;A\x1b\\",     // OSC 133 ST
        b"\x1b_Ga=t;AAAA\x1b\\", // Kitty APC image
        b"\x1b_Xother\x1b\\",    // non-Kitty APC
        b"\x1bP0;1q#0\x1b\\",    // Sixel DCS image
        b"\x1bP+q\x1b\\",        // non-image DCS
        b"\x1b^pm\x1b\\",        // PM string
        b"\x1bXsos\x1b\\",       // SOS string
        b"\x18",                 // CAN
        b"\x1a",                 // SUB
        b"\x9b8m",               // C1 8-bit CSI
        b"\x9d0;t\x9c",          // C1 8-bit OSC + ST
        b"\xc3\xa9",             // UTF-8 e-acute
        b"\xf0\x9f\x98\x80",     // UTF-8 emoji
        b"\xff\xfe",             // malformed UTF-8
    ];

    let count = 1 + rng.usize(max_tokens);
    let mut out = Vec::with_capacity(count * 6);
    for _ in 0..count {
        if rng.bool(82) {
            out.extend_from_slice(rng.choose(TOKENS));
        } else if rng.bool(50) {
            // Raw random byte
            out.push((rng.next_u64() & 0xFF) as u8);
        } else {
            // Truncated prefix of a structured token (tests incomplete escapes & resync)
            let tok = rng.choose(TOKENS);
            let cut = 1 + rng.usize(tok.len());
            out.extend_from_slice(&tok[..cut]);
        }
    }
    out
}

/// Splits `bytes` into random non-empty (plus occasional empty) chunks.
fn gen_chunks(rng: &mut Rng, bytes: &[u8]) -> Vec<Vec<u8>> {
    let mut chunks = Vec::new();
    let mut pos = 0;
    while pos < bytes.len() {
        if rng.bool(10) {
            chunks.push(Vec::new());
        }
        let remain = bytes.len() - pos;
        let step = if rng.bool(40) { 1 + rng.usize(3.min(remain)) } else { 1 + rng.usize(remain) };
        chunks.push(bytes[pos..pos + step].to_vec());
        pos += step;
    }
    if rng.bool(10) {
        chunks.push(Vec::new());
    }
    chunks
}

/// Reference oracle for `TerminalOutputScanner::skim()` derived purely from `scan()`.
fn reference_skim_via_scan(scanner: &mut TerminalOutputScanner, bytes: &[u8]) -> OutputSkim {
    let mut skim = OutputSkim::default();
    for signal in scanner.scan(bytes) {
        match signal {
            OutputSignal::Ignorable | OutputSignal::Concealed(_) => {}
            OutputSignal::AlternateScreen(entered) => {
                skim.alternate_screen = Some(entered);
                skim.touched_the_screen = true;
            }
            _ => skim.touched_the_screen = true,
        }
    }
    skim
}

/// Rich state-probing suffix that surfaces any hidden divergence in scanner state
/// (Escape, ControlSequence, ControlString, detour counter, concealed flag, SGR stack,
/// DECSC/DECRC saved conceal, or alternate screen tracking).
const STATE_PROBE: &[u8] = concat!(
    "ab\x1b\\",    // closes any open control string / escape
    "\x07",        // closes any open OSC
    "cd",          // printable probes
    "\x1b8",       // DECRC reveals saved_concealed divergence
    "\x1b[#q",     // XTPOPSGR reveals pushed_concealed stack divergence
    "\x1b[8m",     // reveals current is_concealed divergence
    "\x1b[28m",    // resets conceal
    "\x1b[?1049h", // alt screen probe
    "\x1b[?1049l", // primary screen probe
    "\x1b[0m",     // clean SGR
    "ef"
)
.as_bytes();

fn check_skim_vs_scan(chunks: &[Vec<u8>]) -> Result<(), String> {
    let mut fast = TerminalOutputScanner::new();
    let mut oracle = TerminalOutputScanner::new();

    for (idx, chunk) in chunks.iter().enumerate() {
        let got = fast.skim(chunk);
        let expected = reference_skim_via_scan(&mut oracle, chunk);
        if got != expected {
            return Err(format!(
                "chunk {idx} ({chunk:?}): skim()={got:?} != reference scan()={expected:?}"
            ));
        }
        if fast.is_concealed() != oracle.is_concealed() {
            return Err(format!(
                "chunk {idx} ({chunk:?}): is_concealed fast={} != oracle={}",
                fast.is_concealed(),
                oracle.is_concealed()
            ));
        }
    }

    // Verify full hidden parser state equivalence via diagnostic probe suffix.
    let fast_probe = fast.scan(STATE_PROBE);
    let oracle_probe = oracle.scan(STATE_PROBE);
    if fast_probe != oracle_probe || fast.is_concealed() != oracle.is_concealed() {
        return Err(format!(
            "post-skim state diverged on probe: fast={fast_probe:?} (concealed={}) vs oracle={oracle_probe:?} (concealed={})",
            fast.is_concealed(),
            oracle.is_concealed()
        ));
    }
    Ok(())
}

fn shrink_byte_chunk(chunk: &[u8]) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    if chunk.len() > 1 {
        let mid = chunk.len() / 2;
        out.push(chunk[..mid].to_vec());
        out.push(chunk[mid..].to_vec());
        out.push(chunk[..chunk.len() - 1].to_vec());
        out.push(chunk[1..].to_vec());
    }
    out
}

#[test]
fn quickcheck_scanner_skim_matches_scan_differential_oracle() {
    for seed in 0..1_500u64 {
        let mut rng = Rng::new(seed.wrapping_mul(0x517C_C1B7) ^ 0x1111);
        let stream = gen_vt_bytes(&mut rng, 28);
        let chunks = gen_chunks(&mut rng, &stream);
        if let Err(err) = check_skim_vs_scan(&chunks) {
            let minimal =
                shrink_seq(&chunks, &|c| check_skim_vs_scan(c).is_err(), &|c: &Vec<u8>| {
                    shrink_byte_chunk(c)
                });
            let min_err = check_skim_vs_scan(&minimal).unwrap_err();
            panic!(
                "skim vs scan oracle failed (seed={seed}, orig_chunks={}, shrunk_chunks={}):\n  minimal_chunks={minimal:?}\n  orig_err={err}\n  min_err={min_err}",
                chunks.len(),
                minimal.len()
            );
        }
    }
}

fn check_scanner_chunk_invariance(chunks: &[Vec<u8>]) -> Result<(), String> {
    let whole: Vec<u8> = chunks.iter().flat_map(|c| c.iter().copied()).collect();

    let mut whole_scanner = TerminalOutputScanner::new();
    let whole_signals = whole_scanner.scan(&whole);

    let mut chunk_scanner = TerminalOutputScanner::new();
    let mut chunk_signals = Vec::new();
    for chunk in chunks {
        chunk_signals.extend(chunk_scanner.scan(chunk));
    }

    let mut byte_scanner = TerminalOutputScanner::new();
    let mut byte_signals = Vec::new();
    for &b in &whole {
        if let Some(sig) = byte_scanner.next(b) {
            byte_signals.push(sig);
        }
    }

    if whole_signals != chunk_signals || whole_signals != byte_signals {
        return Err(format!(
            "scan signals diverged: whole={} chunk={} byte={}",
            whole_signals.len(),
            chunk_signals.len(),
            byte_signals.len()
        ));
    }
    if whole_scanner.is_concealed() != chunk_scanner.is_concealed()
        || whole_scanner.is_concealed() != byte_scanner.is_concealed()
    {
        return Err("is_concealed diverged across chunking".into());
    }

    // Check skim fold equivalence: whole skim vs chunk-by-chunk skim fold.
    let mut whole_skim_scanner = TerminalOutputScanner::new();
    let whole_skim = whole_skim_scanner.skim(&whole);

    let mut chunk_skim_scanner = TerminalOutputScanner::new();
    let mut folded = OutputSkim::default();
    for chunk in chunks {
        let part = chunk_skim_scanner.skim(chunk);
        folded.touched_the_screen |= part.touched_the_screen;
        if part.alternate_screen.is_some() {
            folded.alternate_screen = part.alternate_screen;
        }
    }
    if whole_skim != folded {
        return Err(format!("skim fold diverged: whole={whole_skim:?} != folded={folded:?}"));
    }
    if whole_skim_scanner.scan(STATE_PROBE) != chunk_skim_scanner.scan(STATE_PROBE) {
        return Err("post-skim probe diverged across chunking".into());
    }
    Ok(())
}

#[test]
fn quickcheck_scanner_chunk_boundary_invariance() {
    for seed in 0..1_500u64 {
        let mut rng = Rng::new(seed.wrapping_mul(0xD1B5_4A32) ^ 0x2222);
        let stream = gen_vt_bytes(&mut rng, 28);
        let chunks = gen_chunks(&mut rng, &stream);
        if let Err(err) = check_scanner_chunk_invariance(&chunks) {
            let minimal = shrink_seq(
                &chunks,
                &|c| check_scanner_chunk_invariance(c).is_err(),
                &|c: &Vec<u8>| shrink_byte_chunk(c),
            );
            let min_err = check_scanner_chunk_invariance(&minimal).unwrap_err();
            panic!(
                "scanner chunk-invariance failed (seed={seed}, orig_chunks={}, shrunk_chunks={}):\n  minimal_chunks={minimal:?}\n  orig_err={err}\n  min_err={min_err}",
                chunks.len(),
                minimal.len()
            );
        }
    }
}

/// Stateful command language driving `TerminalPredictionEngine`.
#[derive(Clone, Debug)]
enum EngineOp {
    AdvanceMs(u64),
    Typed(Option<u8>),
    TypedNothing,
    TypedBackspace,
    TypedLineErase,
    Sent(Vec<u8>),
    SentUntracked,
    ObservedOutput(Vec<u8>),
    MissedOutput,
    LayoutChanged,
    PresentedFrame,
    Tick,
    SetFullScreen(bool),
    SeedAlternate(bool),
    CheckLayout { cursor_col: i32, columns: i32 },
}

fn gen_engine_ops(rng: &mut Rng, len: usize) -> Vec<EngineOp> {
    let mut ops = Vec::with_capacity(len);
    for _ in 0..len {
        let op = match rng.usize(15) {
            0 => {
                let ms = match rng.usize(6) {
                    0 => 0,
                    1 => 1,
                    2 => 30,
                    3 => 150,
                    4 => 2_000,
                    _ => 35_000,
                };
                EngineOp::AdvanceMs(ms)
            }
            1 | 2 => {
                let byte = if rng.bool(85) {
                    Some(0x20 + (rng.usize(95) as u8))
                } else if rng.bool(50) {
                    Some((rng.next_u64() & 0xFF) as u8)
                } else {
                    None
                };
                EngineOp::Typed(byte)
            }
            3 => EngineOp::TypedNothing,
            4 => EngineOp::TypedBackspace,
            5 => EngineOp::TypedLineErase,
            6 => {
                let bytes = match rng.usize(5) {
                    0 => vec![0x20 + (rng.usize(95) as u8)],
                    1 => vec![0x7F], // DEL / backspace
                    2 => vec![0x15], // Ctrl-U
                    3 => vec![b'\r'],
                    _ => gen_vt_bytes(rng, 4),
                };
                EngineOp::Sent(bytes)
            }
            7 => EngineOp::SentUntracked,
            8 | 9 => EngineOp::ObservedOutput(gen_vt_bytes(rng, 8)),
            10 => EngineOp::MissedOutput,
            11 => EngineOp::LayoutChanged,
            12 => EngineOp::PresentedFrame,
            13 => EngineOp::Tick,
            _ => match rng.usize(3) {
                0 => EngineOp::SetFullScreen(rng.bool(50)),
                1 => EngineOp::SeedAlternate(rng.bool(50)),
                _ => {
                    let cols = match rng.usize(5) {
                        0 => 0,
                        1 => 1,
                        2 => 2,
                        3 => 10,
                        _ => 80,
                    };
                    let cursor = (rng.usize((cols + 3) as usize) as i32) - 1;
                    EngineOp::CheckLayout { cursor_col: cursor, columns: cols }
                }
            },
        };
        ops.push(op);
    }
    ops
}

fn shrink_engine_op(op: &EngineOp) -> Vec<EngineOp> {
    match op {
        EngineOp::ObservedOutput(bytes) if bytes.len() > 1 => {
            shrink_byte_chunk(bytes).into_iter().map(EngineOp::ObservedOutput).collect()
        }
        EngineOp::Sent(bytes) if bytes.len() > 1 => {
            shrink_byte_chunk(bytes).into_iter().map(EngineOp::Sent).collect()
        }
        _ => Vec::new(),
    }
}

fn verify_overlay_invariants(
    glyphs: &[PredictedGlyph],
    cursor_col: i32,
    columns: i32,
) -> Result<(), String> {
    let layout = PredictionOverlayLayout::new(glyphs, cursor_col, columns);
    if columns <= 0 || cursor_col < 0 || cursor_col >= columns - 1 {
        if layout.is_some() {
            return Err(format!(
                "expected None for out-of-range cursor={cursor_col} columns={columns}, got {layout:?}"
            ));
        }
        return Ok(());
    }
    let Some(layout) = layout else {
        return Ok(());
    };
    if layout.glyphs.is_empty() {
        return Err("PredictionOverlayLayout::new returned Some with empty glyphs".into());
    }
    if layout.cell_count < 1 {
        return Err(format!("cell_count {} < 1", layout.cell_count));
    }
    let mut seen_offsets = BTreeSet::new();
    let mut min_off = i32::MAX;
    let mut max_off = i32::MIN;
    for g in &layout.glyphs {
        let col = cursor_col + g.offset;
        if !(0..columns).contains(&col) {
            return Err(format!(
                "glyph offset {} at cursor {cursor_col} out of bounds 0..{columns}",
                g.offset
            ));
        }
        if !seen_offsets.insert(g.offset) {
            return Err(format!(
                "duplicate glyph offset {} in layout {:?}",
                g.offset, layout.glyphs
            ));
        }
        min_off = min_off.min(g.offset);
        max_off = max_off.max(g.offset);
    }
    if layout.leading_offset != min_off {
        return Err(format!(
            "leading_offset {} != min glyph offset {min_off}",
            layout.leading_offset
        ));
    }
    if let Some(caret) = layout.caret_offset {
        let caret_col = cursor_col + caret;
        if !(0..columns).contains(&caret_col) {
            return Err(format!(
                "caret_offset {caret} at cursor {cursor_col} out of bounds 0..{columns} (layout={layout:?}, input_glyphs={glyphs:?})"
            ));
        }
        if caret < layout.leading_offset || caret >= layout.leading_offset + layout.cell_count {
            return Err(format!(
                "caret_offset {caret} outside [{}..{}) (layout={layout:?})",
                layout.leading_offset,
                layout.leading_offset + layout.cell_count
            ));
        }
    }
    let span_end = cursor_col + layout.leading_offset + layout.cell_count;
    if cursor_col + layout.leading_offset < 0 || span_end > columns {
        return Err(format!(
            "layout span [{}..{span_end}) out of 0..{columns} (layout={layout:?})",
            cursor_col + layout.leading_offset
        ));
    }
    let expected_end = layout.caret_offset.map_or(max_off, |c| max_off.max(c));
    if layout.cell_count != expected_end - min_off + 1 {
        return Err(format!(
            "cell_count {} != expected {} (layout={layout:?})",
            layout.cell_count,
            expected_end - min_off + 1
        ));
    }
    Ok(())
}

fn check_engine_invariants(ops: &[EngineOp], full_screen_default: bool) -> Result<(), String> {
    let cfg = PredictionConfiguration {
        predict_in_full_screen_apps: full_screen_default,
        ..PredictionConfiguration::default()
    };
    let mut engine = TerminalPredictionEngine::new(cfg, true, true);
    let mut now = Duration::ZERO;
    let mut full_screen_on = full_screen_default;

    for (step, op) in ops.iter().enumerate() {
        match op {
            EngineOp::AdvanceMs(ms) => now = now.saturating_add(Duration::from_millis(*ms)),
            EngineOp::Typed(b) => {
                engine.typed(*b, now);
            }
            EngineOp::TypedNothing => {
                engine.typed_nothing(now);
            }
            EngineOp::TypedBackspace => {
                engine.typed_backspace(now);
            }
            EngineOp::TypedLineErase => {
                engine.typed_line_erase(now);
            }
            EngineOp::Sent(bytes) => {
                engine.sent(bytes, now);
            }
            EngineOp::SentUntracked => {
                engine.sent_untracked_input(now);
            }
            EngineOp::ObservedOutput(bytes) => {
                engine.observed_output(bytes, now);
            }
            EngineOp::MissedOutput => {
                engine.missed_output(now);
            }
            EngineOp::LayoutChanged => {
                engine.layout_changed(now);
            }
            EngineOp::PresentedFrame => {
                engine.presented_frame(now);
            }
            EngineOp::Tick => {
                engine.tick(now);
            }
            EngineOp::SetFullScreen(on) => {
                full_screen_on = *on;
                engine.set_predicts_in_full_screen_apps(*on);
            }
            EngineOp::SeedAlternate(alt) => {
                engine.seed_alternate_screen(*alt);
            }
            EngineOp::CheckLayout { cursor_col, columns } => {
                let glyphs = engine.glyphs();
                verify_overlay_invariants(&glyphs, *cursor_col, *columns)
                    .map_err(|e| format!("step {step} ({op:?}): {e}"))?;
            }
        }

        let glyphs = engine.glyphs();
        let status = engine.status(now);

        // Invariant 1: Bounded speculative count and valid glyph characters & unique offsets.
        let mut spec_count = 0usize;
        let mut offsets = BTreeSet::new();
        for g in &glyphs {
            if !offsets.insert(g.offset) {
                return Err(format!(
                    "step {step} ({op:?}): duplicate offset {} in {glyphs:?}",
                    g.offset
                ));
            }
            match g.standing {
                Standing::Speculative => {
                    spec_count += 1;
                    if !(0x20..=0x7E).contains(&g.character) {
                        return Err(format!(
                            "step {step} ({op:?}): non-printable speculative byte 0x{:02x}",
                            g.character
                        ));
                    }
                }
                Standing::Confirmed => {
                    if !(0x20..=0x7E).contains(&g.character) {
                        return Err(format!(
                            "step {step} ({op:?}): non-printable confirmed byte 0x{:02x}",
                            g.character
                        ));
                    }
                }
                Standing::Erased => {
                    if g.character != b' ' {
                        return Err(format!(
                            "step {step} ({op:?}): erased glyph byte 0x{:02x} != space",
                            g.character
                        ));
                    }
                }
            }
        }
        if spec_count > cfg.maximum_speculative_glyphs {
            return Err(format!(
                "step {step} ({op:?}): speculative glyph count {spec_count} > max {}",
                cfg.maximum_speculative_glyphs
            ));
        }

        // Invariant 2: Alternate screen with full-screen prediction disabled draws nothing.
        if status == Status::AlternateScreen && !full_screen_on && !glyphs.is_empty() {
            return Err(format!(
                "step {step} ({op:?}): drew {glyphs:?} while in AlternateScreen with full-screen off"
            ));
        }

        // Invariant 3: Overlay layout soundness at representative cursor/column geometries.
        for &(cursor, cols) in &[(0, 80), (5, 10), (78, 80), (79, 80)] {
            verify_overlay_invariants(&glyphs, cursor, cols)
                .map_err(|e| format!("step {step} ({op:?}): {e}"))?;
        }
    }

    // Invariant 4: Advancing past all deadlines via tick() drains predictions cleanly.
    let drain_at = now
        .saturating_add(cfg.speculative_lifetime)
        .saturating_add(cfg.confirmation_hold)
        .saturating_add(Duration::from_secs(2));
    engine.tick(drain_at);
    let remaining = engine.glyphs();
    if !remaining.is_empty() {
        return Err(format!("predictions did not drain after expiry tick: {remaining:?}"));
    }

    Ok(())
}

#[test]
fn quickcheck_engine_stateful_invariants_and_overlay_soundness() {
    for seed in 0..1_000u64 {
        let mut rng = Rng::new(seed.wrapping_mul(0x94D0_49BB) ^ 0x3333);
        let full_screen_default = rng.bool(35);
        let ops = gen_engine_ops(&mut rng, 60);
        if let Err(err) = check_engine_invariants(&ops, full_screen_default) {
            let minimal = shrink_seq(
                &ops,
                &|seq| check_engine_invariants(seq, full_screen_default).is_err(),
                &shrink_engine_op,
            );
            let min_err = check_engine_invariants(&minimal, full_screen_default).unwrap_err();
            panic!(
                "engine stateful oracle failed (seed={seed}, full_screen={full_screen_default}, orig_ops={}, shrunk_ops={}):\n  minimal_ops={minimal:?}\n  orig_err={err}\n  min_err={min_err}",
                ops.len(),
                minimal.len()
            );
        }
    }
}

/// Checks that feeding the same `observed_output` bytes whole vs randomly chunked at the
/// same timestamp keeps `TerminalPredictionEngine` completely equivalent.
fn check_engine_output_chunk_equivalence(ops: &[EngineOp], split_seed: u64) -> Result<(), String> {
    let cfg = PredictionConfiguration::default();
    let mut whole_engine = TerminalPredictionEngine::new(cfg, true, true);
    let mut chunk_engine = TerminalPredictionEngine::new(cfg, true, true);
    let mut rng = Rng::new(split_seed);
    let mut now = Duration::ZERO;

    for (step, op) in ops.iter().enumerate() {
        match op {
            EngineOp::AdvanceMs(ms) => now = now.saturating_add(Duration::from_millis(*ms)),
            EngineOp::Typed(b) => {
                whole_engine.typed(*b, now);
                chunk_engine.typed(*b, now);
            }
            EngineOp::TypedNothing => {
                whole_engine.typed_nothing(now);
                chunk_engine.typed_nothing(now);
            }
            EngineOp::TypedBackspace => {
                whole_engine.typed_backspace(now);
                chunk_engine.typed_backspace(now);
            }
            EngineOp::TypedLineErase => {
                whole_engine.typed_line_erase(now);
                chunk_engine.typed_line_erase(now);
            }
            EngineOp::Sent(bytes) => {
                whole_engine.sent(bytes, now);
                chunk_engine.sent(bytes, now);
            }
            EngineOp::SentUntracked => {
                whole_engine.sent_untracked_input(now);
                chunk_engine.sent_untracked_input(now);
            }
            EngineOp::ObservedOutput(bytes) => {
                whole_engine.observed_output(bytes, now);
                for sub in gen_chunks(&mut rng, bytes) {
                    chunk_engine.observed_output(&sub, now);
                }
            }
            EngineOp::MissedOutput => {
                whole_engine.missed_output(now);
                chunk_engine.missed_output(now);
            }
            EngineOp::LayoutChanged => {
                whole_engine.layout_changed(now);
                chunk_engine.layout_changed(now);
            }
            EngineOp::PresentedFrame => {
                whole_engine.presented_frame(now);
                chunk_engine.presented_frame(now);
            }
            EngineOp::Tick => {
                whole_engine.tick(now);
                chunk_engine.tick(now);
            }
            EngineOp::SetFullScreen(on) => {
                whole_engine.set_predicts_in_full_screen_apps(*on);
                chunk_engine.set_predicts_in_full_screen_apps(*on);
            }
            EngineOp::SeedAlternate(alt) => {
                whole_engine.seed_alternate_screen(*alt);
                chunk_engine.seed_alternate_screen(*alt);
            }
            EngineOp::CheckLayout { .. } => {}
        }

        if whole_engine.glyphs() != chunk_engine.glyphs()
            || whole_engine.status(now) != chunk_engine.status(now)
            || whole_engine.holds_layout_until_frame() != chunk_engine.holds_layout_until_frame()
            || whole_engine.next_expiry() != chunk_engine.next_expiry()
            || whole_engine.observed_echo_latency() != chunk_engine.observed_echo_latency()
        {
            return Err(format!(
                "step {step} ({op:?}) diverged under chunked observed_output:\n  whole: glyphs={:?} status={:?} hold={} expiry={:?} rtt={:?}\n  chunk: glyphs={:?} status={:?} hold={} expiry={:?} rtt={:?}",
                whole_engine.glyphs(),
                whole_engine.status(now),
                whole_engine.holds_layout_until_frame(),
                whole_engine.next_expiry(),
                whole_engine.observed_echo_latency(),
                chunk_engine.glyphs(),
                chunk_engine.status(now),
                chunk_engine.holds_layout_until_frame(),
                chunk_engine.next_expiry(),
                chunk_engine.observed_echo_latency(),
            ));
        }
    }
    Ok(())
}

#[test]
fn quickcheck_engine_observed_output_chunk_split_equivalence() {
    for seed in 0..1_000u64 {
        let mut rng = Rng::new(seed.wrapping_mul(0xBF58_476D) ^ 0x4444);
        let ops = gen_engine_ops(&mut rng, 50);
        let split_seed = rng.next_u64();
        if let Err(err) = check_engine_output_chunk_equivalence(&ops, split_seed) {
            let minimal = shrink_seq(
                &ops,
                &|seq| check_engine_output_chunk_equivalence(seq, split_seed).is_err(),
                &shrink_engine_op,
            );
            let min_err = check_engine_output_chunk_equivalence(&minimal, split_seed).unwrap_err();
            panic!(
                "engine chunk-split oracle failed (seed={seed}, orig_ops={}, shrunk_ops={}):\n  minimal_ops={minimal:?}\n  orig_err={err}\n  min_err={min_err}",
                ops.len(),
                minimal.len()
            );
        }
    }
}

#[test]
fn quickcheck_minimal_counterexample_shrinker_reduces_injected_faults() {
    // Fault 1: a 2-step order-dependent fault buried inside 64 noisy operations.
    let mut seq: Vec<u32> = (0..64).map(|i| 100 + i).collect();
    seq[17] = 7;
    seq[49] = 42;
    let fails_pair =
        |s: &[u32]| s.iter().position(|&x| x == 7).is_some_and(|i| s[i + 1..].contains(&42));
    assert!(fails_pair(&seq));
    let shrunk = shrink_seq(&seq, &fails_pair, &|_| Vec::new());
    assert_eq!(shrunk, vec![7, 42]);

    // Fault 2: a 3-byte trigger buried in a 200-byte chunked stream shrinks to exact trigger bytes.
    let mut chunks: Vec<Vec<u8>> = (0..20).map(|i| vec![b'a' + (i % 26); 10]).collect();
    chunks[11] = b"zzz\x1b[8mqqq".to_vec();
    let has_conceal = |cs: &[Vec<u8>]| {
        let flat: Vec<u8> = cs.iter().flat_map(|c| c.iter().copied()).collect();
        flat.windows(4).any(|w| w == b"\x1b[8m")
    };
    assert!(has_conceal(&chunks));
    let shrunk_chunks = shrink_seq(&chunks, &has_conceal, &|c: &Vec<u8>| shrink_byte_chunk(c));
    assert_eq!(shrunk_chunks, vec![b"\x1b[8m".to_vec()]);
}
