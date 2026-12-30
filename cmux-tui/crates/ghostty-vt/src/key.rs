use std::ptr;

use ghostty_vt_sys as sys;

use crate::terminal::Terminal;
use crate::{Result, check};

/// Key press/release/repeat.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyAction {
    Press,
    Release,
    Repeat,
}

/// Modifier bitmask (GHOSTTY_MODS_*).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Mods(pub u16);

impl Mods {
    const fn from_sys(raw: u32) -> Mods {
        let [lo, hi, _, _] = raw.to_le_bytes();
        Mods(u16::from_le_bytes([lo, hi]))
    }

    pub const SHIFT: Mods = Self::from_sys(sys::GHOSTTY_MODS_SHIFT);
    pub const CTRL: Mods = Self::from_sys(sys::GHOSTTY_MODS_CTRL);
    pub const ALT: Mods = Self::from_sys(sys::GHOSTTY_MODS_ALT);
    pub const SUPER: Mods = Self::from_sys(sys::GHOSTTY_MODS_SUPER);
    pub const CAPS_LOCK: Mods = Self::from_sys(sys::GHOSTTY_MODS_CAPS_LOCK);
    pub const NUM_LOCK: Mods = Self::from_sys(sys::GHOSTTY_MODS_NUM_LOCK);

    pub fn contains(self, other: Mods) -> bool {
        self.0 & other.0 == other.0
    }
}

impl std::ops::BitOr for Mods {
    type Output = Mods;
    fn bitor(self, rhs: Mods) -> Mods {
        Mods(self.0 | rhs.0)
    }
}

fn physical_key_for_char(c: char) -> sys::GhosttyKey {
    match c.to_ascii_lowercase() {
        'a' => sys::GHOSTTY_KEY_A,
        'b' => sys::GHOSTTY_KEY_B,
        'c' => sys::GHOSTTY_KEY_C,
        'd' => sys::GHOSTTY_KEY_D,
        'e' => sys::GHOSTTY_KEY_E,
        'f' => sys::GHOSTTY_KEY_F,
        'g' => sys::GHOSTTY_KEY_G,
        'h' => sys::GHOSTTY_KEY_H,
        'i' => sys::GHOSTTY_KEY_I,
        'j' => sys::GHOSTTY_KEY_J,
        'k' => sys::GHOSTTY_KEY_K,
        'l' => sys::GHOSTTY_KEY_L,
        'm' => sys::GHOSTTY_KEY_M,
        'n' => sys::GHOSTTY_KEY_N,
        'o' => sys::GHOSTTY_KEY_O,
        'p' => sys::GHOSTTY_KEY_P,
        'q' => sys::GHOSTTY_KEY_Q,
        'r' => sys::GHOSTTY_KEY_R,
        's' => sys::GHOSTTY_KEY_S,
        't' => sys::GHOSTTY_KEY_T,
        'u' => sys::GHOSTTY_KEY_U,
        'v' => sys::GHOSTTY_KEY_V,
        'w' => sys::GHOSTTY_KEY_W,
        'x' => sys::GHOSTTY_KEY_X,
        'y' => sys::GHOSTTY_KEY_Y,
        'z' => sys::GHOSTTY_KEY_Z,
        '0' => sys::GHOSTTY_KEY_DIGIT_0,
        '1' => sys::GHOSTTY_KEY_DIGIT_1,
        '2' => sys::GHOSTTY_KEY_DIGIT_2,
        '3' => sys::GHOSTTY_KEY_DIGIT_3,
        '4' => sys::GHOSTTY_KEY_DIGIT_4,
        '5' => sys::GHOSTTY_KEY_DIGIT_5,
        '6' => sys::GHOSTTY_KEY_DIGIT_6,
        '7' => sys::GHOSTTY_KEY_DIGIT_7,
        '8' => sys::GHOSTTY_KEY_DIGIT_8,
        '9' => sys::GHOSTTY_KEY_DIGIT_9,
        ' ' => sys::GHOSTTY_KEY_SPACE,
        '`' => sys::GHOSTTY_KEY_BACKQUOTE,
        '\\' => sys::GHOSTTY_KEY_BACKSLASH,
        '[' => sys::GHOSTTY_KEY_BRACKET_LEFT,
        ']' => sys::GHOSTTY_KEY_BRACKET_RIGHT,
        ',' => sys::GHOSTTY_KEY_COMMA,
        '=' => sys::GHOSTTY_KEY_EQUAL,
        '-' => sys::GHOSTTY_KEY_MINUS,
        '.' => sys::GHOSTTY_KEY_PERIOD,
        '\'' => sys::GHOSTTY_KEY_QUOTE,
        ';' => sys::GHOSTTY_KEY_SEMICOLON,
        '/' => sys::GHOSTTY_KEY_SLASH,
        _ => sys::GHOSTTY_KEY_UNIDENTIFIED,
    }
}

/// Parse a lower-case socket/CLI key chord into a Ghostty encoder input.
pub fn key_input_from_chord(chord: &str) -> Option<KeyInput> {
    let mut mods = Mods::default();
    let mut key_name = None;
    for part in chord.split('+') {
        match part {
            "ctrl" | "control" => mods = mods | Mods::CTRL,
            "alt" | "option" => mods = mods | Mods::ALT,
            "shift" => mods = mods | Mods::SHIFT,
            // Command on macOS: a Kitty-protocol program reads Cmd-C, Cmd-Z, Cmd-A
            // (legacy encoding sends nothing for it, as Ghostty does).
            "super" | "cmd" | "command" => mods = mods | Mods::SUPER,
            "" => return None,
            other => {
                if key_name.is_some() {
                    return None;
                }
                key_name = Some(other);
            }
        }
    }
    let key_name = key_name?;
    let mut input = KeyInput { mods, action: Some(KeyAction::Press), ..Default::default() };
    match key_name {
        "enter" | "return" => input.key = sys::GHOSTTY_KEY_ENTER,
        "tab" => input.key = sys::GHOSTTY_KEY_TAB,
        "backtab" => {
            input.key = sys::GHOSTTY_KEY_TAB;
            input.mods = input.mods | Mods::SHIFT;
        }
        "escape" | "esc" => input.key = sys::GHOSTTY_KEY_ESCAPE,
        "backspace" => input.key = sys::GHOSTTY_KEY_BACKSPACE,
        "delete" => input.key = sys::GHOSTTY_KEY_DELETE,
        "insert" => input.key = sys::GHOSTTY_KEY_INSERT,
        "up" => input.key = sys::GHOSTTY_KEY_ARROW_UP,
        "down" => input.key = sys::GHOSTTY_KEY_ARROW_DOWN,
        "left" => input.key = sys::GHOSTTY_KEY_ARROW_LEFT,
        "right" => input.key = sys::GHOSTTY_KEY_ARROW_RIGHT,
        "home" => input.key = sys::GHOSTTY_KEY_HOME,
        "end" => input.key = sys::GHOSTTY_KEY_END,
        "pageup" => input.key = sys::GHOSTTY_KEY_PAGE_UP,
        "pagedown" => input.key = sys::GHOSTTY_KEY_PAGE_DOWN,
        "space" => {
            input.key = sys::GHOSTTY_KEY_SPACE;
            input.unshifted_codepoint = ' ' as u32;
            if !mods.contains(Mods::CTRL) {
                input.utf8 = " ".to_string();
            }
        }
        name if name.len() == 1 => {
            let c = name.chars().next()?;
            input.key = physical_key_for_char(c);
            if input.key == sys::GHOSTTY_KEY_UNIDENTIFIED {
                return None;
            }
            input.unshifted_codepoint = c.to_ascii_lowercase() as u32;
            if !mods.contains(Mods::CTRL) {
                input.utf8 = c.to_string();
                if mods.contains(Mods::SHIFT) {
                    input.consumed_mods = Mods::SHIFT;
                }
            }
        }
        name if name.starts_with('f') => {
            let n = name.strip_prefix('f')?.parse::<u32>().ok()?;
            if !(1..=24).contains(&n) {
                return None;
            }
            let offset = sys::GhosttyKey::try_from(n.saturating_sub(1)).ok()?;
            input.key = sys::GHOSTTY_KEY_F1.saturating_add(offset);
        }
        _ => return None,
    }
    Some(input)
}

/// A single key event to encode.
#[derive(Debug, Clone)]
pub struct KeyInput {
    /// W3C-style physical key (GHOSTTY_KEY_*), or GHOSTTY_KEY_UNIDENTIFIED.
    pub key: sys::GhosttyKey,
    pub mods: Mods,
    /// Modifiers already consumed to produce `utf8` (e.g. shift for 'A').
    pub consumed_mods: Mods,
    /// Whether this key is part of an uncommitted composition sequence.
    pub composing: bool,
    /// Text the key produces on the current layout, before Ctrl/Meta
    /// transformations. Must not contain C0 controls.
    pub utf8: String,
    /// Codepoint of the key without shift applied, when known.
    pub unshifted_codepoint: u32,
    /// Shifted logical identity reported by an outer CSI-u terminal.
    pub shifted_codepoint: u32,
    /// Explicit PC-101 base-layout identity reported by an outer CSI-u
    /// terminal, or zero when no identity was reported.
    pub base_layout_codepoint: u32,
    pub action: Option<KeyAction>,
    /// Whether an Alt modifier is a logical terminal modifier. This is false
    /// when macOS Option was consumed to produce `utf8` for this event.
    pub macos_option_as_alt: bool,
}

impl Default for KeyInput {
    fn default() -> Self {
        Self {
            key: sys::GHOSTTY_KEY_UNIDENTIFIED,
            mods: Mods::default(),
            consumed_mods: Mods::default(),
            composing: false,
            utf8: String::new(),
            unshifted_codepoint: 0,
            shifted_codepoint: 0,
            base_layout_codepoint: 0,
            action: None,
            macos_option_as_alt: true,
        }
    }
}

/// Encodes key events into the byte sequences an application expects,
/// honoring the terminal's current keyboard modes (cursor-key application
/// mode, kitty keyboard protocol, ...).
pub struct KeyEncoder {
    encoder: sys::GhosttyKeyEncoder,
    event: sys::GhosttyKeyEvent,
}

unsafe impl Send for KeyEncoder {}

impl KeyEncoder {
    pub fn new() -> Result<Self> {
        let mut encoder: sys::GhosttyKeyEncoder = ptr::null_mut();
        check(unsafe { sys::ghostty_key_encoder_new(ptr::null(), &mut encoder) })?;
        let mut event: sys::GhosttyKeyEvent = ptr::null_mut();
        if let Err(e) = check(unsafe { sys::ghostty_key_event_new(ptr::null(), &mut event) }) {
            unsafe { sys::ghostty_key_encoder_free(encoder) };
            return Err(e);
        }
        Ok(KeyEncoder { encoder, event })
    }

    /// Sync encoder options (DECCKM, kitty flags, ...) from a terminal.
    pub fn sync_from_terminal(&mut self, terminal: &Terminal) {
        unsafe {
            sys::ghostty_key_encoder_set_from_terminal(self.encoder, terminal.raw());
        }
    }

    /// Encode `input` and append the resulting bytes to `out`.
    pub fn encode(&mut self, input: &KeyInput, out: &mut Vec<u8>) -> Result<()> {
        let action = match input.action.unwrap_or(KeyAction::Press) {
            KeyAction::Press => sys::GHOSTTY_KEY_ACTION_PRESS,
            KeyAction::Release => sys::GHOSTTY_KEY_ACTION_RELEASE,
            KeyAction::Repeat => sys::GHOSTTY_KEY_ACTION_REPEAT,
        };
        unsafe {
            let option_as_alt = if input.macos_option_as_alt {
                sys::GHOSTTY_OPTION_AS_ALT_TRUE
            } else {
                sys::GHOSTTY_OPTION_AS_ALT_FALSE
            };
            sys::ghostty_key_encoder_set(
                self.encoder,
                sys::GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT,
                ptr::from_ref(&option_as_alt).cast(),
            );
            sys::ghostty_key_event_set_action(self.event, action);
            sys::ghostty_key_event_set_key(self.event, input.key);
            sys::ghostty_key_event_set_mods(self.event, input.mods.0);
            sys::ghostty_key_event_set_consumed_mods(self.event, input.consumed_mods.0);
            sys::ghostty_key_event_set_composing(self.event, input.composing);
            sys::ghostty_key_event_set_unshifted_codepoint(self.event, input.unshifted_codepoint);
            // The event borrows the utf8 buffer; `input` outlives the
            // encode call below, so the borrow is valid for its lifetime.
            let utf8 = if input.utf8.is_empty() {
                sys::GhosttyString { ptr: ptr::null(), len: 0 }
            } else {
                sys::GhosttyString { ptr: input.utf8.as_ptr(), len: input.utf8.len() }
            };
            sys::ghostty_key_event_set_utf8(self.event, utf8);
        }

        let mut buf = [0u8; 256];
        let mut written: usize = 0;
        let result = unsafe {
            sys::ghostty_key_encoder_encode(
                self.encoder,
                self.event,
                buf.as_mut_ptr(),
                buf.len(),
                &mut written,
            )
        };
        if result == sys::GHOSTTY_OUT_OF_SPACE {
            let mut big = vec![0u8; written.max(buf.len().saturating_mul(2))];
            let mut written2: usize = 0;
            check(unsafe {
                sys::ghostty_key_encoder_encode(
                    self.encoder,
                    self.event,
                    big.as_mut_ptr(),
                    big.len(),
                    &mut written2,
                )
            })?;
            append_encoded_key(input, big.get(..written2).unwrap_or_default(), out);
            return Ok(());
        }
        check(result)?;
        append_encoded_key(input, buf.get(..written).unwrap_or_default(), out);
        Ok(())
    }
}

/// Ghostty's public key-event ABI accepts the physical key but not explicitly
/// reported CSI-u shifted or base-layout codepoints. Restore missing
/// alternates only on CSI-u output that already has alternate slots. Decimal
/// rendering stays on the stack and output is appended in one pass.
fn append_encoded_key(input: &KeyInput, encoded: &[u8], out: &mut Vec<u8>) {
    if input.shifted_codepoint == 0 && input.base_layout_codepoint == 0 {
        out.extend_from_slice(encoded);
        return;
    }
    if !encoded.starts_with(b"\x1b[") || !encoded.ends_with(b"u") {
        out.extend_from_slice(encoded);
        return;
    }
    let key_field_end =
        memchr::memchr(b';', encoded).unwrap_or_else(|| encoded.len().saturating_sub(1));
    let Some(key_field) = encoded.get(2..key_field_end) else {
        out.extend_from_slice(encoded);
        return;
    };
    let colon_count = key_field.iter().filter(|byte| **byte == b':').count();
    if !(1..=2).contains(&colon_count)
        || !key_field.iter().all(|byte| byte.is_ascii_digit() || *byte == b':')
    {
        out.extend_from_slice(encoded);
        return;
    }

    // colon_count >= 1 above, so the key field has a separator.
    let Some(shifted_separator) = memchr::memchr(b':', key_field) else {
        out.extend_from_slice(encoded);
        return;
    };
    let shifted_start = shifted_separator.saturating_add(1);
    let base_separator = key_field
        .get(shifted_start..)
        .and_then(|rest| memchr::memchr(b':', rest))
        .map(|index| shifted_start.saturating_add(index));
    let shifted_end = base_separator.unwrap_or(key_field.len());
    let reported_shifted = key_field.get(shifted_start..shifted_end).unwrap_or_default();
    let mut shifted_decimal = [0u8; 10];
    let shifted_digits = (reported_shifted.is_empty() && input.shifted_codepoint != 0)
        .then(|| decimal_u32(input.shifted_codepoint, &mut shifted_decimal));
    let mut base_decimal = [0u8; 10];
    let base_digits = (base_separator.is_none() && input.base_layout_codepoint != 0)
        .then(|| decimal_u32(input.base_layout_codepoint, &mut base_decimal));
    out.reserve(
        encoded
            .len()
            .saturating_add(shifted_digits.map_or(0, <[u8]>::len))
            .saturating_add(base_digits.map_or(0, |digits| digits.len().saturating_add(1))),
    );
    if let Some(prefix) = encoded.get(..shifted_start.saturating_add(2)) {
        out.extend_from_slice(prefix);
    }
    if let Some(digits) = shifted_digits {
        out.extend_from_slice(digits);
    } else {
        out.extend_from_slice(reported_shifted);
    }
    if let Some(separator) = base_separator {
        if let Some(rest) = key_field.get(separator..) {
            out.extend_from_slice(rest);
        }
    } else if let Some(digits) = base_digits {
        out.push(b':');
        out.extend_from_slice(digits);
    }
    if let Some(suffix) = encoded.get(key_field_end..) {
        out.extend_from_slice(suffix);
    }
}

fn decimal_u32(mut value: u32, buffer: &mut [u8; 10]) -> &[u8] {
    let mut start = buffer.len();
    loop {
        start = start.saturating_sub(1);
        let digit = u8::try_from(value % 10).unwrap_or(0);
        if let Some(slot) = buffer.get_mut(start) {
            *slot = b'0'.saturating_add(digit);
        }
        value /= 10;
        if value == 0 {
            return buffer.get(start..).unwrap_or_default();
        }
    }
}

impl Drop for KeyEncoder {
    fn drop(&mut self) {
        unsafe {
            sys::ghostty_key_event_free(self.event);
            sys::ghostty_key_encoder_free(self.encoder);
        }
    }
}
