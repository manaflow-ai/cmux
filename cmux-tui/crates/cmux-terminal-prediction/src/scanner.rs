//! What each byte of remote output means for a prediction.
//!
//! This is not a terminal emulator. Ghostty stays the only thing that renders
//! the screen; the scanner answers one question about each byte the remote
//! sent: does it confirm what the user typed, leave the grid alone, or move the
//! cursor somewhere a prediction cannot follow?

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
    parameters_len: usize,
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
    pushed_concealed: [bool; MAXIMUM_PUSHED_SGR],
    pushed_concealed_len: usize,
    sgr: SgrScan,
    modes: ModeScan,
}

/// Reads a private mode list (`CSI ? a ; b h`) as it arrives for the modes
/// that save, restore or switch the pen, in order and whatever its length.
#[derive(Clone, Copy, Debug, Default)]
struct ModeScan {
    value: Option<u16>,
    /// The first byte was `?`.
    is_private: bool,
    /// Any byte read yet.
    started: bool,
    /// Another marker, a colon or an intermediate: not a plain mode list.
    is_other: bool,
    /// 47, 1047, 1048 and 1049, in order, up to `MAXIMUM_TRACKED_MODES`.
    modes: [u16; MAXIMUM_TRACKED_MODES],
    modes_len: usize,
    /// More of those than fit: their order is unknown.
    is_lost: bool,
    /// A screen switch among those past the limit.
    lost_switch: bool,
}

const MAXIMUM_TRACKED_MODES: usize = 16;

impl ModeScan {
    fn byte(&mut self, byte: u8) {
        let first = !std::mem::replace(&mut self.started, true);
        if !first && !self.is_private {
            return;
        }
        match byte {
            b'?' if first => self.is_private = true,
            b'0'..=b'9' => {
                let digit = u16::from(byte - b'0');
                self.value = Some(self.value.unwrap_or(0).saturating_mul(10).saturating_add(digit));
            }
            b';' => self.end_mode(),
            _ => self.is_other = true,
        }
    }

    fn end_mode(&mut self) {
        if let Some(mode @ (47 | 1047 | 1048 | 1049)) = self.value.take() {
            if let Some(slot) = self.modes.get_mut(self.modes_len) {
                *slot = mode;
                self.modes_len += 1;
            } else {
                self.is_lost = true;
                self.lost_switch |= mode != 1048;
            }
        }
    }

    /// The modes the list named, or `None` when it is not a plain private list.
    fn finish(mut self) -> Option<([u16; MAXIMUM_TRACKED_MODES], usize, bool, bool)> {
        if !self.is_private || self.is_other {
            return None;
        }
        self.end_mode();
        Some((self.modes, self.modes_len, self.is_lost, self.lost_switch))
    }
}

const MAXIMUM_PUSHED_SGR: usize = 10;

/// Reads an SGR's parameters as they arrive for what they do to concealment,
/// so a long one (a truecolour prompt) is never cut off by the parameter cap.
/// Colour operands (`38;5;8`, `48;2;r;g;b`) and colon subparameters are
/// skipped, so a colour number 8 or 28 is not taken for conceal or reveal.
#[derive(Clone, Copy, Debug, Default)]
struct SgrScan {
    /// The current parameter's value, if it has digits yet.
    value: Option<u16>,
    /// Past a colon: the rest of the parameter is subparameters.
    in_subparameters: bool,
    /// A private marker or an intermediate: not a plain SGR.
    is_other: bool,
    /// Operands still to skip after `38`, `48` or `58`.
    colour: ColourOperands,
    /// The last conceal (`true`) or reveal (`false`) the sequence asks for.
    effect: Option<bool>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum ColourOperands {
    #[default]
    None,
    /// The next parameter says which form: 5 (one index) or 2 (three channels).
    Selector,
    Skip(u8),
}

impl SgrScan {
    fn byte(&mut self, byte: u8) {
        match byte {
            b'0'..=b'9' if !self.in_subparameters => {
                let digit = u16::from(byte - b'0');
                self.value = Some(self.value.unwrap_or(0).saturating_mul(10).saturating_add(digit));
            }
            b'0'..=b'9' => {}
            b':' => {
                // `38:5:8` and `4:3` carry their operands in the one parameter.
                if !self.in_subparameters && matches!(self.value, Some(38 | 48 | 58)) {
                    self.value = None;
                }
                self.in_subparameters = true;
            }
            b';' => self.end_parameter(),
            _ => self.is_other = true,
        }
    }

    fn end_parameter(&mut self) {
        // An empty parameter is 0, a reset.
        let value = self.value.take().unwrap_or(0);
        let had_subparameters = std::mem::take(&mut self.in_subparameters);
        match self.colour {
            ColourOperands::Selector => {
                self.colour = match value {
                    5 => ColourOperands::Skip(1),
                    2 => ColourOperands::Skip(3),
                    _ => ColourOperands::None,
                };
                return;
            }
            ColourOperands::Skip(count) => {
                self.colour =
                    if count > 1 { ColourOperands::Skip(count - 1) } else { ColourOperands::None };
                return;
            }
            ColourOperands::None => {}
        }
        if had_subparameters {
            // A colon colour carries its operands; `38:` with none read as 38.
            return;
        }
        match value {
            38 | 48 | 58 => self.colour = ColourOperands::Selector,
            0 | 28 => self.effect = Some(false),
            8 => self.effect = Some(true),
            _ => {}
        }
    }

    /// The conceal state after the SGR this scan read, given the state before.
    fn finish(mut self, before: bool) -> bool {
        self.end_parameter();
        if self.is_other { before } else { self.effect.unwrap_or(before) }
    }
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
            pushed_concealed: [false; MAXIMUM_PUSHED_SGR],
            pushed_concealed_len: 0,
            sgr: SgrScan::default(),
            modes: ModeScan::default(),
        }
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
            pushed_concealed: [true; MAXIMUM_PUSHED_SGR],
            pushed_concealed_len: self.pushed_concealed_len,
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

    /// The other sequences that save, restore or switch the pen. In a private
    /// mode list (`CSI ? a ; b h`) each mode applies in order: `1049` saves the
    /// cursor and enters the alternate screen on `h`, and leaves it and
    /// restores on `l`; `1048` saves or restores on the current screen; `47`
    /// and `1047` switch screens. XTPUSHSGR / XTPOPSGR (`CSI # {` / `CSI # }`,
    /// or `p` / `q`) keep a stack, and a pop never reveals, in case the
    /// terminal ignored the push. Modes are read as they stream in,
    /// past the parameter cap; past `MAXIMUM_TRACKED_MODES` of them, saves
    /// mark every slot and restores conceal if any save might. Answers whether
    /// the list switched screens (entered or left). The sequences stay
    /// disruptive, which withdraws what is drawn.
    fn track_attribute_saves(&mut self, final_byte: u8) -> Option<bool> {
        let modes = std::mem::take(&mut self.modes).finish();
        if let Some((modes, modes_len, is_lost, lost_switch)) = modes {
            if final_byte != b'h' && final_byte != b'l' {
                return None;
            }
            let set = final_byte == b'h';
            let mut switched = None;
            for &mode in modes.get(..modes_len).unwrap_or_default() {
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
            return switched;
        }
        let params = self.parameters.get(..self.parameters_len).unwrap_or_default();
        if self.parameters_overflowed || params.last() != Some(&b'#') {
            return None;
        }
        match final_byte {
            b'{' | b'p' => {
                if self.pushed_concealed_len == MAXIMUM_PUSHED_SGR {
                    self.pushed_concealed.copy_within(1..MAXIMUM_PUSHED_SGR, 0);
                    self.pushed_concealed_len -= 1;
                }
                if let Some(slot) = self.pushed_concealed.get_mut(self.pushed_concealed_len) {
                    *slot = self.is_concealed;
                    self.pushed_concealed_len += 1;
                }
            }
            b'}' | b'q' => {
                if let Some(next_len) = self.pushed_concealed_len.checked_sub(1) {
                    self.pushed_concealed_len = next_len;
                    if let Some(&pushed) = self.pushed_concealed.get(next_len) {
                        self.is_concealed |= pushed;
                    }
                }
            }
            _ => {}
        }
        None
    }

    fn set_concealed(&mut self, concealed: bool) -> OutputSignal {
        if concealed == self.is_concealed {
            return OutputSignal::Ignorable;
        }
        self.is_concealed = concealed;
        OutputSignal::Concealed(concealed)
    }

    /// Classifies one chunk: one signal per byte-or-sequence, in order.
    pub fn scan(&mut self, bytes: &[u8]) -> Vec<OutputSignal> {
        bytes.iter().filter_map(|&byte| self.next(byte)).collect()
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
        self.detour_bytes = Some(bytes + 1);
        None
    }

    /// Reads a chunk only for what a surface with nothing in flight needs:
    /// whether it touched the screen, and alternate-screen switches. Keeps the
    /// parse state exactly as `scan` would, but jumps over plain text.
    pub fn skim(&mut self, bytes: &[u8]) -> OutputSkim {
        let mut skim = OutputSkim::default();
        let mut rest = bytes;
        loop {
            if self.detour_bytes.is_none() {
                match self.state {
                    State::Ground => {
                        if !skim.touched_the_screen {
                            match rest.first() {
                                None => break,
                                Some(&0x1B) => {}
                                Some(_) => {
                                    // Any non-ESC byte in Ground touches the screen
                                    // (Printable, CursorLeft, or Disruptive).
                                    skim.touched_the_screen = true;
                                    rest = rest.get(1..).unwrap_or_default();
                                }
                            }
                        }
                        if skim.touched_the_screen {
                            // Text, controls and newlines only touch the screen, which is
                            // already known; only an escape can switch screens or pen state.
                            match memchr::memchr(0x1B, rest) {
                                Some(found) => rest = rest.get(found..).unwrap_or_default(),
                                None => break,
                            }
                        }
                        // Fast path for complete CSI sequences with plain numeric parameters
                        // (`ESC [ [0-9;]* <final>`), the dominant sequence in colored logs and
                        // full-screen TUI repaints.
                        if rest.get(1) == Some(&b'[')
                            && let Some(consumed) = self.skim_plain_csi(rest, &mut skim)
                        {
                            rest = rest.get(consumed..).unwrap_or_default();
                            continue;
                        }
                    }
                    State::ControlString(kind) if !self.is_reading_string_header => {
                        let skip = match kind {
                            ControlString::OperatingSystemCommand => find_osc_control_end(rest),
                            ControlString::Other => find_other_string_end(rest),
                        };
                        if skip == rest.len() {
                            break;
                        }
                        if skip > 0 {
                            rest = rest.get(skip..).unwrap_or_default();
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

    /// Consumes a complete `ESC [ [0-9;]* <final>` sequence starting at `rest[0] == 0x1B`,
    /// `rest[1] == b'['`, when it needs no private-mode, cursor-save, or attribute-stack
    /// handling. Returns bytes consumed, or `None` to fall back to byte-by-byte parsing.
    #[inline]
    fn skim_plain_csi(&mut self, rest: &[u8], skim: &mut OutputSkim) -> Option<usize> {
        let mut idx = 2usize;
        let mut has_eight = false;
        while let Some(&b) = rest.get(idx) {
            if b.is_ascii_digit() {
                has_eight |= b == b'8';
                idx += 1;
                continue;
            }
            if b == b';' {
                idx += 1;
                continue;
            }
            if b == b'm' {
                if self.is_concealed || has_eight {
                    let mut sgr = SgrScan::default();
                    for &param in rest.get(2..idx).unwrap_or_default() {
                        sgr.byte(param);
                    }
                    self.is_concealed = sgr.finish(self.is_concealed);
                }
                return Some(idx + 1);
            }
            // A pure digit/semicolon CSI ending in any final byte other than `s`/`u`
            // (DECSC/DECRC) or `h`/`l` (modes) cannot save/restore cursor, switch screens,
            // or change conceal; it always moves/modifies the screen.
            if (0x40..=0x7E).contains(&b) && !matches!(b, b's' | b'u' | b'h' | b'l') {
                skim.touched_the_screen = true;
                return Some(idx + 1);
            }
            return None;
        }
        None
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
                    // `?1049l`. A mirror resets this way before it replays a
                    // snapshot, which may be of the primary screen.
                    self.state = State::Ground;
                    self.detour_bytes = None;
                    self.is_concealed = false;
                    self.saved_concealed = [false; 2];
                    self.switch_screen(false);
                    self.pushed_concealed_len = 0;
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
                // Designating ASCII into G0-G3 changes no cell. Any other set
                // (DEC line drawing, say) changes how later printables render.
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
                    if let Some(slot) = self.parameters.get_mut(self.parameters_len) {
                        *slot = byte;
                        self.parameters_len += 1;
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
                // Ghostty reads a bare `CSI s` / `CSI u` as DECSC / DECRC, which
                // save and restore the attributes too, conceal included.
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
                let params = self.parameters.get(..self.parameters_len).unwrap_or_default();
                if params == b"!" && byte == b'p' && !self.parameters_overflowed {
                    // DECSTR, a soft reset, sets the rendition back to normal.
                    self.is_concealed = false;
                }
                let signal = classify_control_sequence(params, self.parameters_overflowed, byte);
                Some(match switched {
                    // A list too long for the classifier still switched screens.
                    Some(entered) if signal == OutputSignal::Disruptive => {
                        OutputSignal::AlternateScreen(entered)
                    }
                    // A restore or pop that conceals says so, even inside a
                    // cursor-save detour, so what is drawn goes.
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
                    // CAN and SUB abort the sequence and are executed as controls.
                    self.state = State::Ground;
                    Some(OutputSignal::Disruptive)
                }
                0x1B => {
                    self.state = State::ControlStringEscape;
                    None
                }
                0x9C if kind == ControlString::Other => {
                    // The 8-bit string terminator.
                    self.state = State::Ground;
                    Some(self.end_of_string())
                }
                0x80..=0x9F if kind == ControlString::Other => {
                    // Ghostty leaves a DCS, APC, PM or SOS at any other C1 byte.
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
                    // Left for a new sequence, the image was still placed.
                    self.state = State::Escape;
                    let _ = self.consume(byte);
                    return Some(OutputSignal::Disruptive);
                }
                // Ghostty leaves the string at any ESC, not only at ST, and
                // parses the next byte as the start of a new sequence. Staying
                // in the string here would miss everything ghostty then applies.
                self.state = State::Escape;
                self.consume(byte)
            }
        }
    }
}

fn classify_control_sequence(parameters: &[u8], overflowed: bool, final_byte: u8) -> OutputSignal {
    // SGR only repaints existing cells, which is how shells colour the line
    // they are echoing. Treating it as disruptive would withdraw a correct
    // prediction on every syntax-highlighted keystroke.
    if final_byte == b'm' {
        return OutputSignal::Ignorable;
    }
    // The halves of a line editor erasing one character. Only the counts that
    // mean one cell qualify; anything wider is a redraw. An overflowed list
    // holds the capped bytes, so it never matches.
    let default_or_one = parameters.is_empty() || parameters == b"1";
    let default_or_zero = parameters.is_empty() || parameters == b"0";
    match final_byte {
        b'D' if default_or_one => return OutputSignal::CursorLeft,
        b'D' if !overflowed
            && parameters.len() <= 3
            && parameters.iter().all(u8::is_ascii_digit) =>
        {
            let count = parameters
                .iter()
                .fold(0usize, |count, digit| count * 10 + usize::from(digit - b'0'));
            return if count <= 1 {
                OutputSignal::CursorLeft
            } else {
                OutputSignal::CursorLeftBy(count)
            };
        }
        b'P' if default_or_one => return OutputSignal::ClearAtCursor,
        b'K' if default_or_zero => return OutputSignal::ClearAtCursor,
        _ => {}
    }
    if final_byte != b'h' && final_byte != b'l' {
        return OutputSignal::Disruptive;
    }
    // A truncated parameter list could spuriously match a mode below, and no
    // alternate-screen form is anywhere near the cap.
    if overflowed {
        return OutputSignal::Disruptive;
    }
    // 1049 is the modern alternate screen; 47 and 1047 are the older forms
    // still emitted by some remotes.
    if let Some(modes) = parameters.strip_prefix(b"?") {
        let switches_screen = modes
            .split(|&byte| byte == b';')
            .any(|mode| [b"1049".as_slice(), b"47", b"1047"].contains(&mode));
        if switches_screen {
            return OutputSignal::AlternateScreen(final_byte == b'h');
        }
    }
    // Any other private mode change (bracketed paste, mouse reporting,
    // application cursor keys) means the remote is switching input
    // conventions, so stop predicting what its echo will look like.
    OutputSignal::Disruptive
}

/// First byte in `bytes` that can end or abort an OSC body (`ESC`, `BEL`, `CAN`, `SUB`),
/// or `bytes.len()` when none is present.
#[inline]
fn find_osc_control_end(bytes: &[u8]) -> usize {
    let stop = memchr::memchr3(0x1B, 0x07, 0x18, bytes).unwrap_or(bytes.len());
    let prefix = bytes.get(..stop).unwrap_or_default();
    memchr::memchr(0x1A, prefix).unwrap_or(stop)
}

/// First byte in `bytes` that can end or abort a DCS/APC/PM/SOS body (`ESC`, `CAN`, `SUB`,
/// or a C1 control `0x80..=0x9F`), or `bytes.len()` when none is present.
#[inline]
fn find_other_string_end(bytes: &[u8]) -> usize {
    let stop = memchr::memchr3(0x1B, 0x18, 0x1A, bytes).unwrap_or(bytes.len());
    let prefix = bytes.get(..stop).unwrap_or_default();
    if prefix.is_ascii() {
        return stop;
    }
    prefix.iter().position(|&b| (0x80..=0x9F).contains(&b)).unwrap_or(stop)
}
