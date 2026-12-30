//! What each byte of remote output means for a prediction.
//!
//! This is not a terminal emulator. Ghostty stays the only thing that renders
//! the screen; the scanner answers one question about each byte the remote
//! sent: does it confirm what the user typed, leave the grid alone, or move the
//! cursor somewhere a prediction cannot follow?

#[path = "scanner_fast.rs"]
mod fast;

use fast::{
    ConcealStack, ModeScan, SgrScan, classify_control_sequence, eval_sgr_slice, find_osc_stop,
    find_other_string_stop,
};
pub(crate) use fast::{count_printable_ascii, count_row_ground_bytes};

/// The classification of remote output that prediction depends on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OutputSignal {
    /// A byte that prints at the cursor and advances it one cell.
    Printable(u8),
    /// Changes styling or host state but no grid content: SGR, and the string
    /// sequences (OSC, DCS, APC, PM, SOS) whatever their payload.
    Ignorable,
    /// Entered (`true`) or left (`false`) the alternate screen. A full reset
    /// (`ESC c`) leaves it too: the terminal is back on a cleared primary screen.
    AlternateScreen(bool),
    /// Turned concealed text (SGR 8) on (`true`) or off (`false`: SGR 0 or 28,
    /// or a full reset). Concealed cells print nothing visible, so a glyph drawn
    /// over one would show what the remote is hiding.
    Concealed(bool),
    /// Moved the cursor exactly one cell left: BS, `CSI D` or `CSI 1 D`.
    /// Disruptive unless the engine waits for the erase of a glyph the user
    /// backspaced over; this is the first half of every common form.
    CursorLeft,
    /// Moved the cursor left by more than one cell: `CSI n D`, n > 1. Line
    /// editors do this to rewrite text they already echoed (zsh recolouring a
    /// word), which only the engine's model of the line tells apart from a redraw.
    CursorLeftBy(usize),
    /// Cleared the cell under the cursor without moving it: `CSI K`, `CSI 0 K`,
    /// `CSI P` or `CSI 1 P`. The same caveat as `CursorLeft`.
    ClearAtCursor,
    /// Anything else: cursor motion, erases, newlines, unknown escapes, and
    /// images (kitty graphics, sixel), which move the cursor past them.
    Disruptive,
}

/// What a chunk did, as far as a surface with nothing in flight cares.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct OutputSkim {
    /// Whether anything but styling and host state went by.
    pub touched_the_screen: bool,
    /// The last alternate-screen switch, if any.
    pub alternate_screen: Option<bool>,
}

/// The string sequences: a payload of arbitrary bytes, none of which reach the
/// grid, running to a terminator.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ControlString {
    /// OSC, which also ends at BEL.
    OperatingSystemCommand,
    /// DCS, SOS, PM and APC (`ESC P`, `ESC X`, `ESC ^`, `ESC _`), which end at
    /// ST, at any other ESC, or at a C1 byte. Ghostty passes BEL through as
    /// payload here, so ending on it would read the rest of, say, a sixel
    /// image as printed text.
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
    Ground,
    Escape,
    /// After `ESC` and at least one intermediate byte (0x20..=0x2F), final byte
    /// pending. Holds the intermediate when there was exactly one, 0x20 when
    /// there were more.
    EscapeIntermediate(u8),
    /// Inside a CSI sequence, final byte pending; its bytes are in `parameters`.
    ControlSequence,
    /// Inside a string sequence, terminator pending.
    ControlString(ControlString),
    /// Saw ESC inside a string sequence: the next byte decides whether it was ST.
    ControlStringEscape,
}

const MAXIMUM_DETOUR_BYTES: usize = 4_096;
const MAXIMUM_PARAMETER_BYTES: usize = 16;

/// Incremental byte classifier for the output tee. Output comes in arbitrary
/// chunks, so escape sequences split across calls; the parse state is kept
/// between chunks, because a sequence cut in half must not read as two
/// disruptive events and withdraw a correct prediction.
#[derive(Clone, Debug)]
pub struct TerminalOutputScanner {
    state: State,
    /// The byte after `ESC` that opened the current string sequence, and
    /// whether its header is still being read. A kitty graphics command
    /// (`ESC _ G`) or a sixel image (`ESC P ... q`) places an image and moves
    /// the cursor past it, so it ends as `Disruptive`, not `Ignorable`.
    string_introducer: u8,
    is_reading_string_header: bool,
    string_is_image: bool,
    /// Between a cursor save (`ESC 7`, `CSI s`) and its restore, whatever is
    /// drawn happens somewhere else: a status line or clock repainting. The
    /// restore puts the cursor back, so none of it is disruptive. Bounded, in
    /// case a save is never restored.
    detour_bytes: Option<usize>,
    /// Parameter and intermediate bytes of the current CSI sequence, up to
    /// `MAXIMUM_PARAMETER_BYTES`. The remote controls how long a sequence is,
    /// and classification only compares against short mode numbers, so bytes
    /// past the cap count as overflow rather than being stored.
    parameters: [u8; MAXIMUM_PARAMETER_BYTES],
    parameters_len: u8,
    parameters_overflowed: bool,
    /// Whether printed text is concealed (SGR 8), read from every SGR whatever
    /// its length.
    is_concealed: bool,
    /// The conceal state each screen's cursor save holds (primary, alternate):
    /// the terminal keeps one saved cursor, attributes included, per screen.
    saved_concealed: [bool; 2],
    /// Which screen saves and restores act on, and whether that is known: after
    /// missed output it is not until a seed or a switch says.
    is_on_alternate_screen: bool,
    is_screen_known: bool,
    /// XTPUSHSGR's stack, as far as conceal goes (bounded like xterm's).
    pushed_concealed: ConcealStack,
    sgr: SgrScan,
    modes: ModeScan,
}

impl Default for TerminalOutputScanner {
    fn default() -> Self {
        Self::new()
    }
}

impl TerminalOutputScanner {
    pub fn new() -> Self {
        Self {
            state: State::Ground,
            string_introducer: 0,
            is_reading_string_header: false,
            string_is_image: false,
            detour_bytes: None,
            parameters: [0; MAXIMUM_PARAMETER_BYTES],
            parameters_len: 0,
            parameters_overflowed: false,
            is_concealed: false,
            saved_concealed: [false; 2],
            is_on_alternate_screen: false,
            is_screen_known: true,
            pushed_concealed: ConcealStack::default(),
            sgr: SgrScan::default(),
            modes: ModeScan::default(),
        }
    }

    #[inline]
    fn parameters_slice(&self) -> &[u8] {
        self.parameters.get(..usize::from(self.parameters_len)).unwrap_or_default()
    }

    /// Whether text the remote prints now is concealed (SGR 8).
    pub fn is_concealed(&self) -> bool {
        self.is_concealed
    }

    /// A fresh parse state that keeps the conceal state and the copy a cursor
    /// save holds: output went missing (a resize, a replaced screen), the
    /// terminal kept both, and only output the scanner reads can change them.
    ///
    /// The missed output may have saved a concealing pen, or switched screens,
    /// unseen, so until a save is seen each saved pen counts as concealing, and
    /// the screen is unknown until [`Self::seed_screen`] or a switch.
    pub fn restarted(&self) -> Self {
        Self {
            is_concealed: self.is_concealed,
            saved_concealed: [true; 2],
            is_on_alternate_screen: self.is_on_alternate_screen,
            is_screen_known: false,
            pushed_concealed: self.pushed_concealed.restarted(),
            ..Self::new()
        }
    }

    /// The host read which screen the terminal shows.
    pub fn seed_screen(&mut self, is_alternate: bool) {
        self.is_on_alternate_screen = is_alternate;
        self.is_screen_known = true;
    }

    fn switch_screen(&mut self, is_alternate: bool) {
        self.is_on_alternate_screen = is_alternate;
        self.is_screen_known = true;
    }

    fn saved_slot(&self) -> usize {
        usize::from(self.is_on_alternate_screen)
    }

    fn save_cursor(&mut self) {
        if !self.is_screen_known {
            // Either screen's save: neither may count as revealing for it.
            for saved in &mut self.saved_concealed {
                *saved |= self.is_concealed;
            }
            return;
        }
        let slot = self.saved_slot();
        if let Some(saved) = self.saved_concealed.get_mut(slot) {
            *saved = self.is_concealed;
        }
    }

    fn restore_cursor(&mut self) -> OutputSignal {
        let saved = if self.is_screen_known {
            self.saved_concealed.get(self.saved_slot()).copied().unwrap_or(true)
        } else {
            self.saved_concealed.iter().any(|&saved| saved)
        };
        self.set_concealed(saved)
    }

    fn apply_tracked_modes(
        &mut self,
        modes: &[u16],
        is_lost: bool,
        lost_switch: bool,
        final_byte: u8,
    ) -> Option<bool> {
        if final_byte != b'h' && final_byte != b'l' {
            return None;
        }
        let set = final_byte == b'h';
        let mut switched = None;
        for &mode in modes {
            match (mode, set) {
                (1049, true) => {
                    self.save_cursor();
                    self.switch_screen(true);
                }
                (1049, false) => {
                    self.switch_screen(false);
                    let _ = self.restore_cursor();
                }
                (1048, true) => self.save_cursor(),
                (1048, false) => {
                    let _ = self.restore_cursor();
                }
                _ => self.switch_screen(set),
            }
            if mode != 1048 {
                switched = Some(set);
            }
        }
        if is_lost {
            // Saves and restores past the tracked ones, in an unknown order.
            if set {
                for saved in &mut self.saved_concealed {
                    *saved |= self.is_concealed;
                }
            } else {
                self.is_concealed |= self.saved_concealed.iter().any(|&saved| saved);
            }
            if lost_switch {
                self.switch_screen(set);
                switched = Some(set);
            }
        }
        switched
    }

    fn apply_xtpush_sgr(&mut self, final_byte: u8) {
        match final_byte {
            b'{' | b'p' => self.pushed_concealed.push(self.is_concealed),
            b'}' | b'q' => {
                if let Some(pushed) = self.pushed_concealed.pop() {
                    self.is_concealed |= pushed;
                }
            }
            _ => {}
        }
    }

    /// The other sequences that save, restore or switch the pen. In a private
    /// mode list (`CSI ? a ; b h`) each mode applies in order: `1049` saves the
    /// cursor and enters the alternate screen on `h`, and leaves it and
    /// restores on `l`; `1048` saves or restores on the current screen; `47`
    /// and `1047` switch screens. XTPUSHSGR / XTPOPSGR (`CSI # {` / `CSI # }`,
    /// or `p` / `q`) keep a stack, and a pop never reveals, in case the
    /// terminal ignored the push.
    fn track_attribute_saves(&mut self, final_byte: u8) -> Option<bool> {
        let modes = std::mem::take(&mut self.modes).finish();
        if let Some((modes, modes_len, is_lost, lost_switch)) = modes {
            let slice = modes.get(..usize::from(modes_len)).unwrap_or_default();
            return self.apply_tracked_modes(slice, is_lost, lost_switch, final_byte);
        }
        if self.parameters_overflowed || self.parameters_slice().last() != Some(&b'#') {
            return None;
        }
        self.apply_xtpush_sgr(final_byte);
        None
    }

    /// Completes a self-contained CSI (`params` in `0x20..=0x3F`, `final_byte`
    /// in `0x40..=0x7E`) without copying through the byte-by-byte buffers.
    #[inline]
    fn finish_complete_csi(&mut self, params: &[u8], final_byte: u8) -> Option<OutputSignal> {
        if params.is_empty() && final_byte == b's' {
            self.detour_bytes = Some(0);
            self.save_cursor();
            return None;
        }
        if params.is_empty() && final_byte == b'u' {
            self.detour_bytes = None;
            return Some(self.restore_cursor());
        }
        if final_byte == b'm' {
            let concealed = eval_sgr_slice(params, self.is_concealed);
            return Some(self.set_concealed(concealed));
        }
        let was_concealed = self.is_concealed;
        let overflowed = params.len() > MAXIMUM_PARAMETER_BYTES;
        let switched = if params.first() == Some(&b'?') {
            let mut mode_scan = ModeScan::default();
            for &byte in params {
                mode_scan.byte(byte);
            }
            if let Some((modes, modes_len, is_lost, lost_switch)) = mode_scan.finish() {
                let slice = modes.get(..usize::from(modes_len)).unwrap_or_default();
                self.apply_tracked_modes(slice, is_lost, lost_switch, final_byte)
            } else {
                if !overflowed && params.last() == Some(&b'#') {
                    self.apply_xtpush_sgr(final_byte);
                }
                None
            }
        } else {
            if !overflowed && params.last() == Some(&b'#') {
                self.apply_xtpush_sgr(final_byte);
            }
            None
        };
        if !overflowed && params == b"!" && final_byte == b'p' {
            // DECSTR, a soft reset, sets the rendition back to normal.
            self.is_concealed = false;
        }
        let capped = params.get(..params.len().min(MAXIMUM_PARAMETER_BYTES)).unwrap_or_default();
        let signal = classify_control_sequence(capped, overflowed, final_byte);
        Some(match switched {
            Some(entered) if signal == OutputSignal::Disruptive => {
                OutputSignal::AlternateScreen(entered)
            }
            _ if self.is_concealed
                && !was_concealed
                && !matches!(signal, OutputSignal::AlternateScreen(_)) =>
            {
                OutputSignal::Concealed(true)
            }
            _ => signal,
        })
    }

    #[inline]
    fn set_concealed(&mut self, concealed: bool) -> OutputSignal {
        if concealed == self.is_concealed {
            return OutputSignal::Ignorable;
        }
        self.is_concealed = concealed;
        OutputSignal::Concealed(concealed)
    }

    /// Attempts to consume a complete CSI starting at `rest` (`rest[0] == 0x1B`,
    /// `rest[1] == b'['`) when in `Ground` with no detour active. Returns the
    /// signal (if any) and the remaining bytes after the CSI.
    #[inline]
    fn try_consume_ground_csi<'a>(
        &mut self,
        rest: &'a [u8],
    ) -> Option<(Option<OutputSignal>, &'a [u8])> {
        let after_csi = rest.get(2..)?;
        let mut pos = 0usize;
        for &byte in after_csi {
            if !(0x20..=0x3F).contains(&byte) {
                break;
            }
            pos = pos.saturating_add(1);
        }
        let &final_byte = after_csi.get(pos)?;
        if !(0x40..=0x7E).contains(&final_byte) {
            return None;
        }
        let params = after_csi.get(..pos).unwrap_or_default();
        let after_seq = after_csi.get(pos.saturating_add(1)..).unwrap_or_default();
        let signal = self.finish_complete_csi(params, final_byte);
        Some((signal, after_seq))
    }

    /// Classifies one chunk: one signal per byte-or-sequence, in order.
    pub fn scan(&mut self, bytes: &[u8]) -> Vec<OutputSignal> {
        let mut out = if self.state == State::Ground && self.detour_bytes.is_none() {
            Vec::with_capacity(bytes.len())
        } else {
            Vec::new()
        };
        let mut rest = bytes;
        while !rest.is_empty() {
            if self.detour_bytes.is_none() {
                match self.state {
                    State::Ground => {
                        let run = count_printable_ascii(rest);
                        if run > 0
                            && let Some((prefix, after)) = rest.split_at_checked(run)
                        {
                            out.extend(prefix.iter().map(|&byte| OutputSignal::Printable(byte)));
                            rest = after;
                            continue;
                        }
                        if rest.get(..2) == Some(&[0x1B, b'['])
                            && let Some((signal, after)) = self.try_consume_ground_csi(rest)
                        {
                            if let Some(signal) = signal {
                                out.push(signal);
                            }
                            rest = after;
                            continue;
                        }
                    }
                    State::ControlString(kind) if !self.is_reading_string_header => {
                        let found = match kind {
                            ControlString::OperatingSystemCommand => find_osc_stop(rest),
                            ControlString::Other => find_other_string_stop(rest),
                        };
                        match found {
                            Some(pos) => rest = rest.get(pos..).unwrap_or_default(),
                            None => break,
                        }
                    }
                    _ => {}
                }
            }
            let Some((&byte, after)) = rest.split_first() else { break };
            rest = after;
            if let Some(signal) = self.next(byte) {
                out.push(signal);
            }
        }
        out
    }

    /// Classifies one byte: the signal it completes, if any.
    pub fn next(&mut self, byte: u8) -> Option<OutputSignal> {
        let signal = self.consume(byte);
        let Some(bytes) = self.detour_bytes else { return signal };
        if let Some(OutputSignal::AlternateScreen(_) | OutputSignal::Concealed(_)) = signal {
            return signal;
        }
        if bytes >= MAXIMUM_DETOUR_BYTES {
            self.detour_bytes = None;
            return Some(OutputSignal::Disruptive);
        }
        self.detour_bytes = Some(bytes.saturating_add(1));
        None
    }

    /// Reads a chunk only for what a surface with nothing in flight needs:
    /// whether it touched the screen, and alternate-screen switches. Keeps the
    /// parse state exactly as `scan` would, but jumps over plain text.
    pub fn skim(&mut self, bytes: &[u8]) -> OutputSkim {
        let mut skim = OutputSkim::default();
        let mut rest = bytes;
        while !rest.is_empty() {
            if self.detour_bytes.is_none() {
                match self.state {
                    State::Ground => {
                        if !skim.touched_the_screen
                            && let Some((&first, after)) = rest.split_first()
                            && first != 0x1B
                        {
                            // Any non-ESC byte in Ground is Printable, CursorLeft, or
                            // Disruptive — all touch the screen and stay in Ground.
                            skim.touched_the_screen = true;
                            rest = after;
                        }
                        if skim.touched_the_screen {
                            // Steady-state hot loop: reuse one SIMD memchr iterator over the
                            // entire remaining slice so multiple escapes per cache line share
                            // one vector load, and fast-match common 0/1/2-digit SGRs inline.
                            let mut pos = 0usize;
                            let mut broke_at: Option<&[u8]> = None;
                            for found in memchr::memchr_iter(0x1B, rest) {
                                if found < pos {
                                    continue;
                                }
                                let from_esc = rest.get(found..).unwrap_or_default();
                                if from_esc.get(1) == Some(&b'[') {
                                    let after_csi = from_esc.get(2..).unwrap_or_default();
                                    match after_csi {
                                        [b'm', ..] => {
                                            self.is_concealed = false;
                                            pos = found.saturating_add(3);
                                            continue;
                                        }
                                        [b'0', b'm', ..] => {
                                            self.is_concealed = false;
                                            pos = found.saturating_add(4);
                                            continue;
                                        }
                                        [b'0', b'0', b'm', ..] | [b'2', b'8', b'm', ..] => {
                                            self.is_concealed = false;
                                            pos = found.saturating_add(5);
                                            continue;
                                        }
                                        [b'8', b'm', ..] => {
                                            self.is_concealed = true;
                                            pos = found.saturating_add(4);
                                            continue;
                                        }
                                        [b'0', b'8', b'm', ..] => {
                                            self.is_concealed = true;
                                            pos = found.saturating_add(5);
                                            continue;
                                        }
                                        [b'1'..=b'7' | b'9', b'm', ..] => {
                                            pos = found.saturating_add(4);
                                            continue;
                                        }
                                        [b'0'..=b'9', b'0'..=b'9', b'm', ..] => {
                                            pos = found.saturating_add(5);
                                            continue;
                                        }
                                        _ => {}
                                    }
                                    if let Some((signal, after)) =
                                        self.try_consume_ground_csi(from_esc)
                                    {
                                        if let Some(OutputSignal::AlternateScreen(entered)) = signal
                                        {
                                            skim.alternate_screen = Some(entered);
                                        }
                                        if self.detour_bytes.is_some() {
                                            broke_at = Some(after);
                                            break;
                                        }
                                        let consumed = from_esc.len().saturating_sub(after.len());
                                        pos = found.saturating_add(consumed);
                                        continue;
                                    }
                                } else if from_esc.get(1) == Some(&b']') {
                                    // Fast-skip complete OSC (`ESC ] ... BEL` or `ESC ] ... ESC \`)
                                    // without leaving the memchr iterator.
                                    let payload = from_esc.get(2..).unwrap_or_default();
                                    if let Some(stop) = find_osc_stop(payload) {
                                        let hit = payload.get(stop).copied();
                                        if hit == Some(0x07) {
                                            pos = found.saturating_add(3).saturating_add(stop);
                                            continue;
                                        }
                                        if hit == Some(0x1B)
                                            && payload.get(stop.saturating_add(1)) == Some(&b'\\')
                                        {
                                            pos = found.saturating_add(4).saturating_add(stop);
                                            continue;
                                        }
                                    }
                                } else if matches!(from_esc.get(1), Some(b'P' | b'X' | b'^' | b'_'))
                                {
                                    // Fast-skip complete non-OSC string (`ESC P/X/^/_ ... ESC \`)
                                    // in steady-state skim where `touched_the_screen` is already true.
                                    let payload = from_esc.get(2..).unwrap_or_default();
                                    if let Some(stop) = find_other_string_stop(payload)
                                        && payload.get(stop) == Some(&0x1B)
                                        && payload.get(stop.saturating_add(1)) == Some(&b'\\')
                                    {
                                        pos = found.saturating_add(4).saturating_add(stop);
                                        continue;
                                    }
                                }
                                broke_at = Some(from_esc);
                                break;
                            }
                            match broke_at {
                                Some(next_rest) => rest = next_rest,
                                None => return skim,
                            }
                        } else if rest.get(..2) == Some(&[0x1B, b'['])
                            && let Some((signal, after)) = self.try_consume_ground_csi(rest)
                        {
                            match signal {
                                None
                                | Some(OutputSignal::Ignorable | OutputSignal::Concealed(_)) => {}
                                Some(OutputSignal::AlternateScreen(entered)) => {
                                    skim.alternate_screen = Some(entered);
                                    skim.touched_the_screen = true;
                                }
                                Some(_) => skim.touched_the_screen = true,
                            }
                            rest = after;
                            continue;
                        }
                    }
                    State::ControlString(kind) if !self.is_reading_string_header => {
                        let found = match kind {
                            ControlString::OperatingSystemCommand => find_osc_stop(rest),
                            ControlString::Other => find_other_string_stop(rest),
                        };
                        match found {
                            Some(pos) => rest = rest.get(pos..).unwrap_or_default(),
                            None => break,
                        }
                    }
                    _ => {}
                }
            }
            let Some((&byte, after)) = rest.split_first() else { break };
            rest = after;
            match self.next(byte) {
                None | Some(OutputSignal::Ignorable | OutputSignal::Concealed(_)) => {}
                Some(OutputSignal::AlternateScreen(entered)) => {
                    skim.alternate_screen = Some(entered);
                    skim.touched_the_screen = true;
                }
                Some(_) => skim.touched_the_screen = true,
            }
        }
        skim
    }

    fn open_string(&mut self, introducer: u8) {
        self.string_introducer = introducer;
        self.is_reading_string_header = introducer == b'_' || introducer == b'P';
        self.string_is_image = false;
    }

    fn read_string_header(&mut self, byte: u8) {
        if self.string_introducer == b'_' {
            self.string_is_image = byte == b'G';
            self.is_reading_string_header = false;
        } else {
            // DCS parameters, then its final byte: `q` is sixel.
            if (0x30..=0x3B).contains(&byte) {
                return;
            }
            self.string_is_image = byte == b'q';
            self.is_reading_string_header = false;
        }
    }

    fn end_of_string(&self) -> OutputSignal {
        if self.string_is_image { OutputSignal::Disruptive } else { OutputSignal::Ignorable }
    }

    fn consume(&mut self, byte: u8) -> Option<OutputSignal> {
        match self.state {
            State::Ground => {
                if byte == 0x1B {
                    self.state = State::Escape;
                    return None;
                }
                if (0x20..=0x7E).contains(&byte) {
                    return Some(OutputSignal::Printable(byte));
                }
                if byte == 0x08 {
                    return Some(OutputSignal::CursorLeft);
                }
                // C1 and the rest of C0 (newline, carriage return, bell, tab)
                // all move the cursor or the screen.
                Some(OutputSignal::Disruptive)
            }
            State::Escape => match byte {
                b'[' => {
                    self.state = State::ControlSequence;
                    self.parameters_len = 0;
                    self.parameters_overflowed = false;
                    self.sgr = SgrScan::default();
                    self.modes = ModeScan::default();
                    None
                }
                b']' => {
                    self.state = State::ControlString(ControlString::OperatingSystemCommand);
                    self.open_string(byte);
                    None
                }
                b'P' | b'X' | b'^' | b'_' => {
                    self.state = State::ControlString(ControlString::Other);
                    self.open_string(byte);
                    None
                }
                b'7' => {
                    // DECSC saves the attributes with the cursor, conceal included.
                    self.state = State::Ground;
                    self.detour_bytes = Some(0);
                    self.save_cursor();
                    None
                }
                b'8' => {
                    self.state = State::Ground;
                    self.detour_bytes = None;
                    Some(self.restore_cursor())
                }
                b'c' => {
                    // RIS, a full reset: the terminal clears both screens and
                    // shows the primary one, whatever mode it was in, with no
                    // `?1049l`.
                    self.state = State::Ground;
                    self.detour_bytes = None;
                    self.is_concealed = false;
                    self.saved_concealed = [false; 2];
                    self.switch_screen(false);
                    self.pushed_concealed.clear();
                    Some(OutputSignal::AlternateScreen(false))
                }
                // Another ESC restarts the escape, as it does in ghostty.
                0x1B => None,
                b'\\' => {
                    // A string terminator with no string open changes nothing.
                    self.state = State::Ground;
                    Some(OutputSignal::Ignorable)
                }
                0x20..=0x2F => {
                    // Intermediates, as in `ESC ( B`, the start of xterm's sgr0.
                    self.state = State::EscapeIntermediate(byte);
                    None
                }
                _ => {
                    self.state = State::Ground;
                    Some(OutputSignal::Disruptive)
                }
            },
            State::EscapeIntermediate(intermediate) => {
                if (0x20..=0x2F).contains(&byte) {
                    self.state = State::EscapeIntermediate(0x20);
                    return None;
                }
                if byte == 0x1B {
                    self.state = State::Escape;
                    return None;
                }
                self.state = State::Ground;
                if !(0x30..=0x7E).contains(&byte) {
                    return Some(OutputSignal::Disruptive);
                }
                let designates_ascii = (0x28..=0x2B).contains(&intermediate) && byte == b'B';
                Some(if designates_ascii {
                    OutputSignal::Ignorable
                } else {
                    OutputSignal::Disruptive
                })
            }
            State::ControlSequence => {
                // Parameter and intermediate bytes accumulate; 0x40..=0x7E ends it.
                if (0x20..=0x3F).contains(&byte) {
                    self.sgr.byte(byte);
                    self.modes.byte(byte);
                    if let Some(slot) = self.parameters.get_mut(usize::from(self.parameters_len)) {
                        *slot = byte;
                        self.parameters_len = self.parameters_len.saturating_add(1);
                    } else {
                        self.parameters_overflowed = true;
                    }
                    return None;
                }
                match byte {
                    // ESC restarts the escape; CAN and SUB abort the sequence.
                    0x1B => {
                        self.state = State::Escape;
                        return None;
                    }
                    0x18 | 0x1A => {
                        self.state = State::Ground;
                        return Some(OutputSignal::Disruptive);
                    }
                    // DEL is ignored inside a sequence.
                    0x7F => return None,
                    // Any other C0 control runs where it stands (BEL, CR, LF)
                    // and the sequence goes on, as in Ghostty's parser.
                    0x00..=0x1F => return Some(OutputSignal::Disruptive),
                    _ => {}
                }
                self.state = State::Ground;
                if !(0x40..=0x7E).contains(&byte) {
                    return Some(OutputSignal::Disruptive);
                }
                if self.parameters_len == 0 && byte == b's' {
                    self.detour_bytes = Some(0);
                    self.save_cursor();
                    return None;
                }
                if self.parameters_len == 0 && byte == b'u' {
                    self.detour_bytes = None;
                    return Some(self.restore_cursor());
                }
                if byte == b'm' {
                    let concealed = std::mem::take(&mut self.sgr).finish(self.is_concealed);
                    return Some(self.set_concealed(concealed));
                }
                let was_concealed = self.is_concealed;
                let switched = self.track_attribute_saves(byte);
                if self.parameters_slice() == b"!" && byte == b'p' && !self.parameters_overflowed {
                    // DECSTR, a soft reset, sets the rendition back to normal.
                    self.is_concealed = false;
                }
                let signal = classify_control_sequence(
                    self.parameters_slice(),
                    self.parameters_overflowed,
                    byte,
                );
                Some(match switched {
                    Some(entered) if signal == OutputSignal::Disruptive => {
                        OutputSignal::AlternateScreen(entered)
                    }
                    _ if self.is_concealed
                        && !was_concealed
                        && !matches!(signal, OutputSignal::AlternateScreen(_)) =>
                    {
                        OutputSignal::Concealed(true)
                    }
                    _ => signal,
                })
            }
            State::ControlString(kind) => match byte {
                0x07 if kind == ControlString::OperatingSystemCommand => {
                    self.state = State::Ground;
                    Some(self.end_of_string())
                }
                0x18 | 0x1A => {
                    self.state = State::Ground;
                    Some(OutputSignal::Disruptive)
                }
                0x1B => {
                    self.state = State::ControlStringEscape;
                    None
                }
                0x9C if kind == ControlString::Other => {
                    self.state = State::Ground;
                    Some(self.end_of_string())
                }
                0x80..=0x9F if kind == ControlString::Other => {
                    self.state = State::Ground;
                    Some(OutputSignal::Disruptive)
                }
                _ => {
                    if self.is_reading_string_header {
                        self.read_string_header(byte);
                    }
                    None
                }
            },
            State::ControlStringEscape => {
                if byte == b'\\' {
                    self.state = State::Ground;
                    return Some(self.end_of_string());
                }
                if self.string_is_image {
                    self.state = State::Escape;
                    let _ = self.consume(byte);
                    return Some(OutputSignal::Disruptive);
                }
                self.state = State::Escape;
                self.consume(byte)
            }
        }
    }
}
