//! Named keys an agent presses on a phone (`phone.key`, `ip_press_key`): the
//! key names the wire and the catalog use, their modifiers, the HID usages a
//! simulator's hardware keyboard takes, and the Android key events.
use serde::{Deserialize, Serialize};

/// A named key (`phone.key`'s `key`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PhoneKey {
    Return,
    Delete,
    Escape,
    Tab,
    Space,
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
}

impl PhoneKey {
    pub const ALL: [PhoneKey; 11] = [
        PhoneKey::Return,
        PhoneKey::Delete,
        PhoneKey::Escape,
        PhoneKey::Tab,
        PhoneKey::Space,
        PhoneKey::Up,
        PhoneKey::Down,
        PhoneKey::Left,
        PhoneKey::Right,
        PhoneKey::Home,
        PhoneKey::End,
    ];

    /// The wire and catalog name (`return`, `up`).
    pub fn name(self) -> &'static str {
        match self {
            PhoneKey::Return => "return",
            PhoneKey::Delete => "delete",
            PhoneKey::Escape => "escape",
            PhoneKey::Tab => "tab",
            PhoneKey::Space => "space",
            PhoneKey::Up => "up",
            PhoneKey::Down => "down",
            PhoneKey::Left => "left",
            PhoneKey::Right => "right",
            PhoneKey::Home => "home",
            PhoneKey::End => "end",
        }
    }

    /// A key by its name, or a common other name for it (`enter`, `backspace`, `esc`).
    pub fn parse(text: &str) -> Option<Self> {
        let text = text.trim().to_ascii_lowercase();
        Some(match text.as_str() {
            "return" | "enter" => PhoneKey::Return,
            "delete" | "backspace" => PhoneKey::Delete,
            "escape" | "esc" => PhoneKey::Escape,
            "tab" => PhoneKey::Tab,
            "space" => PhoneKey::Space,
            "up" | "arrowup" | "up_arrow" => PhoneKey::Up,
            "down" | "arrowdown" | "down_arrow" => PhoneKey::Down,
            "left" | "arrowleft" | "left_arrow" => PhoneKey::Left,
            "right" | "arrowright" | "right_arrow" => PhoneKey::Right,
            "home" => PhoneKey::Home,
            "end" => PhoneKey::End,
            _ => return None,
        })
    }

    /// The HID keyboard usage (page 7) a simulator's hardware keyboard takes.
    pub fn usage(self) -> u32 {
        match self {
            PhoneKey::Return => 0x28,
            PhoneKey::Escape => 0x29,
            PhoneKey::Delete => 0x2A,
            PhoneKey::Tab => 0x2B,
            PhoneKey::Space => 0x2C,
            PhoneKey::Home => 0x4A,
            PhoneKey::End => 0x4D,
            PhoneKey::Right => 0x4F,
            PhoneKey::Left => 0x50,
            PhoneKey::Down => 0x51,
            PhoneKey::Up => 0x52,
        }
    }

    /// The Android key event (`adb shell input keyevent`).
    pub fn android_keycode(self) -> &'static str {
        match self {
            PhoneKey::Return => "KEYCODE_ENTER",
            PhoneKey::Delete => "KEYCODE_DEL",
            PhoneKey::Escape => "KEYCODE_ESCAPE",
            PhoneKey::Tab => "KEYCODE_TAB",
            PhoneKey::Space => "KEYCODE_SPACE",
            PhoneKey::Up => "KEYCODE_DPAD_UP",
            PhoneKey::Down => "KEYCODE_DPAD_DOWN",
            PhoneKey::Left => "KEYCODE_DPAD_LEFT",
            PhoneKey::Right => "KEYCODE_DPAD_RIGHT",
            PhoneKey::Home => "KEYCODE_MOVE_HOME",
            PhoneKey::End => "KEYCODE_MOVE_END",
        }
    }
}

/// A modifier held while a key is pressed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum KeyModifier {
    Shift,
    Control,
    Option,
    Command,
}

impl KeyModifier {
    pub fn name(self) -> &'static str {
        match self {
            KeyModifier::Shift => "shift",
            KeyModifier::Control => "control",
            KeyModifier::Option => "option",
            KeyModifier::Command => "command",
        }
    }

    /// A modifier by its name or a common other name (`ctrl`, `alt`, `cmd`).
    pub fn parse(text: &str) -> Option<Self> {
        Some(match text.trim().to_ascii_lowercase().as_str() {
            "shift" => KeyModifier::Shift,
            "control" | "ctrl" => KeyModifier::Control,
            "option" | "alt" | "opt" => KeyModifier::Option,
            "command" | "cmd" | "meta" | "super" => KeyModifier::Command,
            _ => return None,
        })
    }

    /// The HID usage of the left-hand modifier key.
    pub fn usage(self) -> u32 {
        match self {
            KeyModifier::Control => 0xE0,
            KeyModifier::Shift => 0xE1,
            KeyModifier::Option => 0xE2,
            KeyModifier::Command => 0xE3,
        }
    }
}

/// The most presses one `phone.key` sends.
pub const MAX_REPEAT: u32 = 100;

/// `phone.key`'s `modifiers` text (`"shift,command"`, spaces or `+` also
/// separate) as modifiers, sorted and without repeats; the first unknown word
/// otherwise.
pub fn parse_modifiers(text: &str) -> Result<Vec<KeyModifier>, String> {
    let mut modifiers = Vec::new();
    for word in text.split([',', '+', ' ']).map(str::trim).filter(|word| !word.is_empty()) {
        let modifier = KeyModifier::parse(word).ok_or_else(|| word.to_owned())?;
        if !modifiers.contains(&modifier) {
            modifiers.push(modifier);
        }
    }
    modifiers.sort();
    Ok(modifiers)
}

/// The HID usages of one key press: hold each modifier, press the key, let go.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct KeyUsages {
    pub key: u32,
    pub modifiers: Vec<u32>,
    pub repeat: u32,
}

/// What a simulator's hardware keyboard sends for `key` with `modifiers`,
/// `repeat` times (at least once, at most [`MAX_REPEAT`]).
pub fn usages(key: PhoneKey, modifiers: &[KeyModifier], repeat: u32) -> KeyUsages {
    KeyUsages {
        key: key.usage(),
        modifiers: modifiers.iter().map(|modifier| modifier.usage()).collect(),
        repeat: repeat.clamp(1, MAX_REPEAT),
    }
}

/// A key press as one short text (`command+shift+return x3`), for a recording's events.
pub fn describe(key: PhoneKey, modifiers: &[KeyModifier], repeat: u32) -> String {
    let mut words: Vec<&str> = modifiers.iter().map(|modifier| modifier.name()).collect();
    words.push(key.name());
    let mut text = words.join("+");
    if repeat > 1 {
        text.push_str(&format!(" x{repeat}"));
    }
    text
}
