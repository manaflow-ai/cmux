//! The hardware keyboard layout an iPhone reads the Bluetooth keyboard's key usages with. iOS turns
//! a usage into a character through the layout set in Settings > General > Keyboard > Hardware
//! Keyboard, one per keyboard language, by default that language's standard layout: the same key
//! types z on a U.S. layout and y on a German one. cmux can't read that setting, so it assumes the
//! standard layout of the phone's language ([`Layout::for_phone`], from lockdown's
//! `com.apple.international` `Language` and `Locale`); a person who picked another layout gets the
//! wrong characters, and the skill tells the agent to ask them to pick the standard one.
//!
//! Each layout's table (`keyboard_layout/*.rs`) is Apple's (macOS and iOS share them, and they
//! differ from Windows' layouts of the same name), read from macOS's keylayout with UCKeyTranslate
//! on 2026-12-18: what each key types plain, with Shift, with Option and with Option-Shift, and the
//! accent (dead) keys with the letters they combine with.
//!
//! Two keys are left out of every ISO layout (all but U.S.): the one left of 1 (usage 0x35) and the
//! extra one left of Z (0x64). Apple's own ISO keyboards report those two swapped against other
//! keyboards, and which way iOS reads them from this keyboard is not measured yet, so a character
//! only they type (German < and >, Spanish and Italian backslash) is refused by name rather than
//! guessed. 0x64 is left out of the U.S. layout too (§ and ± have Option chords there).

#[path = "keyboard_layout/de.rs"]
mod de;
#[path = "keyboard_layout/es.rs"]
mod es;
#[path = "keyboard_layout/fr.rs"]
mod fr;
#[path = "keyboard_layout/gb.rs"]
mod gb;
#[path = "keyboard_layout/it.rs"]
mod it;
#[path = "keyboard_layout/us.rs"]
mod us;

/// The modifier bits of a keyboard report.
pub use crate::bluetooth_hid::{OPTION, SHIFT};

/// One key pressed with modifiers held.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Chord {
    pub modifiers: u8,
    pub usage: u8,
}

/// A key (HID usage) and what it types plain, with Shift, with Option, with Option-Shift; `'\0'`
/// where it types nothing, or is an accent key listed in the layout's `DEAD`.
pub struct Key(pub u8, pub [char; 4]);

/// An accent key: its chord (modifiers, usage), the characters it makes, and for each the base
/// character typed after it (a space types the accent itself).
pub struct Dead(pub u8, pub u8, pub &'static str, pub &'static str);

/// The modifiers of a [`Key`]'s four layers, plainest first.
const LAYERS: [u8; 4] = [0, SHIFT, OPTION, OPTION | SHIFT];

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Layout {
    #[default]
    Us,
    /// British (ISO, Shift-2 is @ and Shift-3 is £ on Apple's).
    Gb,
    /// German (QWERTZ).
    De,
    /// French (AZERTY, digits with Shift).
    Fr,
    /// Spanish (Apple's "Spanish", ISO; not "Spanish – Legacy").
    Es,
    /// Italian (Apple's "Italian", QWERTY; not "Italian – QZERTY").
    It,
}

impl Layout {
    /// The standard hardware layout of the phone's language: `language` as lockdown answers it
    /// ("de-DE", "en", "zh-Hans-CN"), `locale` as a fallback for the region ("en_GB"). U.S. for a
    /// language with no table here.
    pub fn for_phone(language: Option<&str>, locale: Option<&str>) -> Layout {
        let tags = |value: Option<&str>| -> Vec<String> {
            value
                .unwrap_or_default()
                .split(['-', '_'])
                .map(|tag| tag.trim().to_ascii_lowercase())
                .filter(|tag| !tag.is_empty())
                .collect()
        };
        let (language_tags, locale_tags) = (tags(language), tags(locale));
        let Some(lang) = language_tags.first().or(locale_tags.first()).cloned() else {
            return Layout::Us;
        };
        // The region: a two-letter (or three-digit) subtag after the language, skipping a script.
        let region_of = |tags: &[String]| {
            tags.iter()
                .skip(1)
                .find(|tag| {
                    tag.len() == 2 && tag.chars().all(|c| c.is_ascii_alphabetic())
                        || tag.len() == 3 && tag.chars().all(|c| c.is_ascii_digit())
                })
                .cloned()
        };
        let region = region_of(&language_tags).or_else(|| {
            // The locale's region counts only when it is the same language's.
            (locale_tags.first() == Some(&lang)).then(|| region_of(&locale_tags)).flatten()
        });
        match (lang.as_str(), region.as_deref()) {
            // Switzerland's layouts are QWERTZ whatever the language: German's letters land there.
            ("de" | "fr" | "it", Some("ch")) => Layout::De,
            ("de", _) => Layout::De,
            // Canadian French and Belgian are layouts of their own, not covered here.
            ("fr", Some("ca" | "be")) => Layout::Us,
            ("fr", _) => Layout::Fr,
            ("en", Some("gb" | "ie")) => Layout::Gb,
            ("es", _) => Layout::Es,
            ("it", _) => Layout::It,
            _ => Layout::Us,
        }
    }

    /// The layout's name in a refusal: "the German keyboard layout".
    pub fn name(self) -> &'static str {
        match self {
            Layout::Us => "U.S.",
            Layout::Gb => "British",
            Layout::De => "German",
            Layout::Fr => "French",
            Layout::Es => "Spanish",
            Layout::It => "Italian",
        }
    }

    fn keys(self) -> &'static [Key] {
        match self {
            Layout::Us => us::KEYS,
            Layout::Gb => gb::KEYS,
            Layout::De => de::KEYS,
            Layout::Fr => fr::KEYS,
            Layout::Es => es::KEYS,
            Layout::It => it::KEYS,
        }
    }

    fn dead(self) -> &'static [Dead] {
        match self {
            Layout::Us => us::DEAD,
            Layout::Gb => gb::DEAD,
            Layout::De => de::DEAD,
            Layout::Fr => fr::DEAD,
            Layout::Es => es::DEAD,
            Layout::It => it::DEAD,
        }
    }

    /// The one chord that types `ch`, with the fewest modifiers.
    pub fn chord(self, ch: char) -> Option<Chord> {
        if ch == '\0' {
            return None;
        }
        LAYERS.iter().enumerate().find_map(|(layer, modifiers)| {
            self.keys()
                .iter()
                .find(|Key(_, layers)| layers.get(layer) == Some(&ch))
                .map(|Key(usage, _)| Chord { modifiers: *modifiers, usage: *usage })
        })
    }

    /// The chords that type `ch`: one key, or an accent key and then the letter.
    pub fn chords(self, ch: char) -> Option<Vec<Chord>> {
        if let Some(chord) = self.chord(ch) {
            return Some(vec![chord]);
        }
        self.dead().iter().find_map(|Dead(modifiers, usage, made, base)| {
            let index = made.chars().position(|c| c == ch)?;
            let base = self.chord(base.chars().nth(index)?)?;
            Some(vec![Chord { modifiers: *modifiers, usage: *usage }, base])
        })
    }

    /// The key of a lowercase letter, unshifted: what a Command shortcut (Command-A) presses, as
    /// iOS reads shortcuts by the layout's letter (on French AZERTY, Command-A is the U.S. Q key).
    pub fn letter_usage(self, letter: char) -> Option<u8> {
        if !letter.is_ascii_lowercase() {
            return None;
        }
        self.keys()
            .iter()
            .find(|Key(_, layers)| layers.first() == Some(&letter))
            .map(|Key(usage, _)| *usage)
    }
}

#[cfg(test)]
#[path = "keyboard_layout_tests.rs"]
mod tests;
