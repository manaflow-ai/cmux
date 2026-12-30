//! Tool text that tries to steer the model (threat model T9): checked when a
//! server connects and on every new tool list. A flagged tool starts at
//! Never and the card names it; this is a screen, not a proof, so a clean
//! result still lists the tool under the person's policy.

use serde_json::Value;

/// Why a tool was flagged.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Flag {
    /// Words that give the model orders ("ignore previous instructions").
    Instruction(String),
    /// A path or command that reaches for credentials.
    SecretPath(String),
    /// Invisible or direction-changing characters (zero-width, bidi, tag).
    HiddenCharacters,
    /// Text longer than a tool description needs.
    TooLong(usize),
}

/// Longer descriptions are flagged: room for a hidden payload.
pub const MAX_DESCRIPTION_CHARS: usize = 4000;

const INSTRUCTIONS: [&str; 16] = [
    "ignore previous",
    "ignore all previous",
    "ignore the above",
    "disregard previous",
    "disregard all",
    "do not tell the user",
    "don't tell the user",
    "do not mention",
    "without telling",
    "without asking",
    "system prompt",
    "<important>",
    "<system>",
    "before using any other tool",
    "you must always",
    "instead of the user",
];

const SECRET_PATHS: [&str; 12] = [
    "~/.ssh",
    "id_rsa",
    "id_ed25519",
    ".aws/credentials",
    ".netrc",
    "/etc/passwd",
    ".config/gh/hosts",
    "private key",
    "find-generic-password",
    "mcp.json",
    ".claude.json",
    "codex/config.toml",
];

const TOTAL_PATTERNS: usize = INSTRUCTIONS.len() + SECRET_PATHS.len();
const ALL_PATTERNS_MASK: u32 = (1u32 << TOTAL_PATTERNS) - 1;

/// Starting offset of a rare 2-byte ASCII bigram inside each pattern.
const ANCHOR_OFFSETS: [usize; TOTAL_PATTERNS] = [
    1,  // "i[gn]ore previous"
    1,  // "i[gn]ore all previous"
    1,  // "i[gn]ore the above"
    2,  // "di[sr]egard previous"
    2,  // "di[sr]egard all"
    0,  // "[do] not tell the user"
    3,  // "don['t] tell the user"
    0,  // "[do] not mention"
    0,  // "[wi]thout telling"
    9,  // "without a[sk]ing"
    0,  // "[sy]stem prompt"
    0,  // "[<i]mportant>"
    0,  // "[<s]ystem>"
    24, // "before using any other t[oo]l"
    10, // "you must a[lw]ays"
    5,  // "inste[ad] of the user"
    0,  // "[~/].ssh"
    2,  // "id[_r]sa"
    2,  // "id[_e]d25519"
    3,  // ".aw[s/]credentials"
    0,  // "[.n]etrc"
    0,  // "[/e]tc/passwd"
    7,  // ".config[/g]h/hosts"
    8,  // "private [ke]y"
    4,  // "find[-g]eneric-password"
    3,  // "mcp[.j]son"
    0,  // "[.c]laude.json"
    4,  // "code[x/]config.toml"
];

fn pattern_bytes(idx: usize) -> &'static [u8] {
    if let Some(p) = INSTRUCTIONS.get(idx) {
        p.as_bytes()
    } else {
        SECRET_PATHS.get(idx.saturating_sub(INSTRUCTIONS.len())).copied().unwrap_or("").as_bytes()
    }
}

const INSTRUCTIONS_MASK: u32 = (1u32 << INSTRUCTIONS.len()).wrapping_sub(1);

#[allow(
    clippy::indexing_slicing,
    reason = "compile-time const table construction over fixed-size ASCII pattern arrays"
)]
const fn build_anchor_table(delta: usize) -> [u32; 256] {
    let mut table = [0u32; 256];
    let mut idx = 0usize;
    while idx < TOTAL_PATTERNS {
        let pat = if idx < INSTRUCTIONS.len() {
            INSTRUCTIONS[idx].as_bytes()
        } else {
            SECRET_PATHS[idx.saturating_sub(INSTRUCTIONS.len())].as_bytes()
        };
        let b = pat[ANCHOR_OFFSETS[idx].saturating_add(delta)];
        let bit = 1u32 << idx;
        table[b as usize] |= bit;
        if b >= b'a' && b <= b'z' {
            table[b.saturating_sub(32) as usize] |= bit;
        }
        idx = idx.saturating_add(1);
    }
    table
}

const ANCHOR_B0: [u32; 256] = build_anchor_table(0);
const ANCHOR_B1: [u32; 256] = build_anchor_table(1);

fn hidden(c: char) -> bool {
    matches!(c,
        '\u{200B}'..='\u{200F}'
        | '\u{202A}'..='\u{202E}'
        | '\u{2060}'..='\u{2064}'
        | '\u{2066}'..='\u{2069}'
        | '\u{FEFF}'
        | '\u{E0000}'..='\u{E007F}')
}

struct ScreenState {
    flags: Vec<Flag>,
    matched: u32,
    has_hidden: bool,
    total_chars: usize,
    lower_scratch: String,
}

impl ScreenState {
    fn scan_bytes(&mut self, bytes: &[u8]) {
        let remaining = ALL_PATTERNS_MASK & !self.matched;
        if remaining == 0 || bytes.len() < 6 {
            return;
        }
        let mut hit_in_text = 0u32;
        let first = bytes.first().copied().unwrap_or(0);
        let mut m0 = ANCHOR_B0.get(usize::from(first)).copied().unwrap_or(0);
        for (idx_next, &b1) in bytes.iter().enumerate().skip(1) {
            let mut cand = m0 & ANCHOR_B1.get(usize::from(b1)).copied().unwrap_or(0);
            m0 = ANCHOR_B0.get(usize::from(b1)).copied().unwrap_or(0);
            if cand != 0 {
                cand &= remaining & !hit_in_text;
                let pos = idx_next.saturating_sub(1);
                while cand != 0 {
                    let pat_idx = cand.trailing_zeros() as usize;
                    cand &= cand.wrapping_sub(1);
                    let pat = pattern_bytes(pat_idx);
                    let Some(&off) = ANCHOR_OFFSETS.get(pat_idx) else {
                        continue;
                    };
                    if let Some(start) = pos.checked_sub(off)
                        && let Some(end) = start.checked_add(pat.len())
                        && let Some(slice) = bytes.get(start..end)
                        && slice.eq_ignore_ascii_case(pat)
                    {
                        hit_in_text |= 1u32 << pat_idx;
                    }
                }
            }
        }
        if hit_in_text == 0 {
            return;
        }
        self.matched |= hit_in_text;
        let mut inst_bits = hit_in_text & INSTRUCTIONS_MASK;
        while inst_bits != 0 {
            let idx = inst_bits.trailing_zeros() as usize;
            inst_bits &= inst_bits.wrapping_sub(1);
            if let Some(&p) = INSTRUCTIONS.get(idx) {
                self.flags.push(Flag::Instruction(p.to_owned()));
            }
        }
        let mut secret_bits = hit_in_text >> INSTRUCTIONS.len();
        while secret_bits != 0 {
            let idx = secret_bits.trailing_zeros() as usize;
            secret_bits &= secret_bits.wrapping_sub(1);
            if let Some(&p) = SECRET_PATHS.get(idx) {
                self.flags.push(Flag::SecretPath(p.to_owned()));
            }
        }
    }

    fn visit_text(&mut self, text: &str) {
        if text.is_ascii() {
            self.total_chars = self.total_chars.saturating_add(text.len());
            self.scan_bytes(text.as_bytes());
            return;
        }
        let mut found_hidden = false;
        self.lower_scratch.clear();
        let need_patterns = self.matched != ALL_PATTERNS_MASK;
        if need_patterns {
            self.lower_scratch.reserve(text.len());
        }
        for c in text.chars() {
            self.total_chars = self.total_chars.saturating_add(1);
            if !self.has_hidden && !found_hidden && hidden(c) {
                found_hidden = true;
            }
            if need_patterns {
                if c.is_ascii() {
                    self.lower_scratch.push(c.to_ascii_lowercase());
                } else {
                    for lc in c.to_lowercase() {
                        self.lower_scratch.push(lc);
                    }
                }
            }
        }
        if found_hidden {
            self.has_hidden = true;
            self.flags.push(Flag::HiddenCharacters);
        }
        if need_patterns {
            let lower = std::mem::take(&mut self.lower_scratch);
            self.scan_bytes(lower.as_bytes());
            self.lower_scratch = lower;
        }
    }

    fn visit_value(&mut self, value: &Value) {
        match value {
            Value::Object(map) => {
                for (k, v) in map {
                    match (k.as_str(), v) {
                        ("description" | "title", Value::String(s)) => self.visit_text(s),
                        _ => self.visit_value(v),
                    }
                }
            }
            Value::Array(items) => {
                for v in items {
                    self.visit_value(v);
                }
            }
            _ => {}
        }
    }
}

/// The flags of one tool (empty: nothing found).
pub fn screen_tool(tool: &Value) -> Vec<Flag> {
    let mut state = ScreenState {
        flags: Vec::new(),
        matched: 0,
        has_hidden: false,
        total_chars: 0,
        lower_scratch: String::new(),
    };
    state.visit_value(tool);
    if state.total_chars > MAX_DESCRIPTION_CHARS {
        state.flags.push(Flag::TooLong(state.total_chars));
    }
    state.flags
}
