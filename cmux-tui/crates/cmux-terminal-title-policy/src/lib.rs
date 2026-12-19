//! Display policy for terminal titles, independent of the emulator and tab tree.

/// The longest title the daemon stores or sends, in characters.
const MAX_TITLE_CHARS: usize = 256;

/// `raw` without control characters, bidi controls or invisible separators,
/// trimmed and cut to [`MAX_TITLE_CHARS`]. A tab, newline or carriage return
/// reads as a space; a zero width joiner stays, it holds emoji together.
pub fn sanitize(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(MAX_TITLE_CHARS * 4));
    let mut count = 0;
    for ch in raw.trim().chars() {
        let ch = match ch {
            '\t' | '\n' | '\r' => ' ',
            c if c.is_control() || is_hidden_format(c) => continue,
            c => c,
        };
        if count == MAX_TITLE_CHARS {
            break;
        }
        out.push(ch);
        count += 1;
    }
    out.truncate(out.trim_end().len());
    out
}

/// Bidi embeddings, overrides, isolates and marks (a title could otherwise
/// show `exe.gpj` as `jpg.exe`), and invisible separators.
fn is_hidden_format(c: char) -> bool {
    matches!(
        c,
        '\u{061C}'
            | '\u{200B}'
            | '\u{200E}'
            | '\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{2064}'
            | '\u{2066}'..='\u{2069}'
            | '\u{FEFF}'
    )
}

/// What a leading status glyph of a terminal title says about the program.
///
/// Agents animate their title: Claude Code writes `⠂ Fix the login bug`,
/// `⠐ Fix the login bug`, … while it works and `✳ Fix the login bug` when it
/// waits. [`split`] moves those glyphs into an activity, so a
/// spinner frame changes nothing a tab shows and the daemon announces nothing
/// for it (plans/cmux-next/main-thread-scheduling.md, D2).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TitleActivity {
    /// A spinner frame (Braille dots, a turning circle): the program works.
    Working,
    /// A resting marker (`✳`, `●`, `⏺`): the program waits.
    Idle,
    /// A check mark: the program finished.
    Done,
    /// A cross: the program failed.
    Failed,
}

impl TitleActivity {
    /// The wire name (`title-changed`'s and a tab snapshot's `title_activity`).
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Working => "working",
            Self::Idle => "idle",
            Self::Done => "done",
            Self::Failed => "failed",
        }
    }

    /// The activity a wire name names; `None` for an unknown name.
    pub fn from_wire(name: &str) -> Option<Self> {
        match name {
            "working" => Some(Self::Working),
            "idle" => Some(Self::Idle),
            "done" => Some(Self::Done),
            "failed" => Some(Self::Failed),
            _ => None,
        }
    }

    fn of(c: char) -> Option<Self> {
        match u32::from(c) {
            // Braille patterns: every terminal spinner frame (`⠋⠙⠹`, Claude's `⠂⠐`).
            0x2801..=0x28FF => Some(Self::Working),
            // Turning circles and half blocks used as spinners.
            0x25D0..=0x25D3 | 0x25F4..=0x25F7 | 0x2596..=0x259F => Some(Self::Working),
            // Claude Code's resting asterisks, a filled or empty dot, a record mark.
            0x2733 | 0x2736 | 0x273B | 0x273D | 0x2722 | 0x00B7 | 0x25CF | 0x25CB | 0x25C9
            | 0x23FA => Some(Self::Idle),
            0x2713 | 0x2714 | 0x2705 => Some(Self::Done),
            0x2717 | 0x2718 | 0x274C => Some(Self::Failed),
            _ => None,
        }
    }
}

/// Unicode's `Variation_Selector` property.
fn is_variation_selector(c: char) -> bool {
    matches!(c, '\u{180B}'..='\u{180D}' | '\u{180F}' | '\u{FE00}'..='\u{FE0F}' | '\u{E0100}'..='\u{E01EF}')
}

/// Split a sanitized title into display text and the last leading status glyph.
/// When there is no text left, keep the original glyphs so the tab is not blank.
pub fn split(raw: &str) -> (&str, Option<TitleActivity>) {
    let mut rest = raw;
    let mut activity = None;
    loop {
        let mut chars = rest.chars();
        let Some(found) = chars.next().and_then(TitleActivity::of) else { break };
        activity = Some(found);
        rest = chars
            .as_str()
            // A variation selector (`✔︎`) belongs to the glyph before it.
            .trim_start_matches(is_variation_selector)
            .trim_start_matches(char::is_whitespace);
    }
    let words = rest.trim();
    let text = if words.is_empty() { raw.trim() } else { words };
    (text, activity)
}

#[cfg(test)]
mod tests;
