//! Canonical references to agents: a helper (a subagent a chat started), a session (a chat), a
//! background task. Leo, 2026-12-12, of a lead calling its helpers "012cdce" and "af6ac0a5", which
//! the chat drew as GitHub commits: "why are you labelling your helpers like that? can we have a
//! more canonical representation/reference schema for helpers and such in acpmux/cmux so it's less
//! weird in conjunction with the gihub linking?"
//!
//! A reference is `<kind>:<slug>`: `helper:restore-lane-capacity`, `session:fix-ci-routing`,
//! `bg:3f2a9c1`. The kind says what it is before a reader (or a linker) guesses, and the slug is
//! the agent's name in lowercase words joined by `-` ([`slug`]), so a reference reads as English and
//! never as a hex run. The kind is the whole grammar's anchor: a bare hex id is never an agent
//! reference, and (in [`commit_context`]) is a commit only where the prose around it says so.
//!
//! The webview's linker scans for these ([`scan_agent_refs`], `gr_agent_refs`) and opens the
//! agent each names; acpmux and the hooks print them ([`AgentRef`]'s `Display`).

use std::fmt;

/// What an agent reference names.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[repr(u32)]
pub enum AgentRefKind {
    /// A subagent a chat started (Claude's Agent call, a Codex collaborator, an acpmux sub-session).
    Helper = 1,
    /// A chat (an acpmux session).
    Session = 2,
    /// An acpmux background task (`acpmux bg start`, ids `bg-…`).
    Bg = 3,
}

impl AgentRefKind {
    pub const ALL: [Self; 3] = [Self::Helper, Self::Session, Self::Bg];

    /// The word before the `:`.
    #[must_use]
    pub const fn prefix(self) -> &'static str {
        match self {
            Self::Helper => "helper",
            Self::Session => "session",
            Self::Bg => "bg",
        }
    }

    #[must_use]
    pub fn from_prefix(prefix: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.prefix() == prefix)
    }

    #[must_use]
    pub fn from_u32(value: u32) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| *kind as u32 == value)
    }
}

/// The longest slug, in characters: a name past it is cut at a word.
pub const MAX_SLUG: usize = 48;

/// An agent reference, `<kind>:<slug>`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct AgentRef {
    pub kind: AgentRefKind,
    pub slug: String,
}

impl AgentRef {
    /// The reference to an agent of `kind` named `name` (a helper's description, a chat's title, a
    /// task's name or id); none when the name has no letter or digit.
    #[must_use]
    pub fn named(kind: AgentRefKind, name: &str) -> Option<Self> {
        let name = match kind {
            // `bg-3f2a` is already a background task's id: the reference is `bg:3f2a`.
            AgentRefKind::Bg => name.strip_prefix("bg-").unwrap_or(name),
            _ => name,
        };
        let slug = slug(name);
        (!slug.is_empty()).then_some(Self { kind, slug })
    }

    /// `helper:restore-lane-capacity` and the like; none for anything not written as [`fmt::Display`] writes it.
    #[must_use]
    pub fn parse(text: &str) -> Option<Self> {
        let (prefix, slug) = text.split_once(':')?;
        let kind = AgentRefKind::from_prefix(prefix)?;
        is_slug(slug).then(|| Self { kind, slug: slug.to_owned() })
    }
}

impl fmt::Display for AgentRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}:{}", self.kind.prefix(), self.slug)
    }
}

/// `name` in lowercase ASCII words joined by `-`, at most [`MAX_SLUG`] characters (cut at a word
/// where one ends past half of it). "Restore lane capacity (host 2)" is `restore-lane-capacity-host-2`.
#[must_use]
pub fn slug(name: &str) -> String {
    let mut out = String::new();
    for ch in name.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
        } else if !out.is_empty() && !out.ends_with('-') {
            out.push('-');
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    if out.len() > MAX_SLUG {
        let cut = out[..=MAX_SLUG].rfind('-').filter(|&at| at > MAX_SLUG / 2).unwrap_or(MAX_SLUG);
        out.truncate(cut);
        while out.ends_with('-') {
            out.pop();
        }
    }
    out
}

/// Whether `text` is a slug as [`slug`] writes one.
#[must_use]
pub fn is_slug(text: &str) -> bool {
    !text.is_empty()
        && text.len() <= MAX_SLUG
        && !text.starts_with('-')
        && !text.ends_with('-')
        && !text.contains("--")
        && text.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// An agent reference in a text: `start..end` in UTF-16 units, the slug from `slug_start`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AgentRefSpan {
    pub start: usize,
    pub end: usize,
    pub slug_start: usize,
    pub kind: AgentRefKind,
}

fn unit_is(unit: u16, test: fn(u8) -> bool) -> bool {
    unit < 128 && test(unit as u8)
}

fn slug_unit(unit: u16) -> bool {
    unit_is(unit, |b| b.is_ascii_lowercase() || b.is_ascii_digit())
}

/// A unit that glues to a word on its side: a reference next to one is part of something else
/// (`x/helper:a`, `the-helper:a`, `helper:a/b`, `bg:a@x`).
fn glue(unit: u16) -> bool {
    unit_is(unit, |b| {
        b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'/' | b':' | b'@' | b'.' | b'#')
    }) || (unit >= 128 && char::from_u32(u32::from(unit)).is_some_and(char::is_alphanumeric))
}

/// The agent references in `text`, in order.
#[must_use]
pub fn scan_agent_refs(text: &[u16]) -> Vec<AgentRefSpan> {
    let mut out = Vec::new();
    let mut at = 0;
    while at < text.len() {
        let found = AgentRefKind::ALL.into_iter().find_map(|kind| {
            let prefix = kind.prefix().as_bytes();
            let colon = at + prefix.len();
            let head = text.get(at..colon)?;
            let same = head.iter().zip(prefix).all(|(&unit, &byte)| unit == u16::from(byte));
            (same && text.get(colon) == Some(&u16::from(b':'))).then_some((kind, colon + 1))
        });
        let before_ok = at == 0 || !glue(text[at - 1]);
        if let (Some((kind, slug_start)), true) = (found, before_ok) {
            // A slug: lowercase words of letters and digits joined by single dashes.
            let mut end = slug_start;
            while end < text.len()
                && (slug_unit(text[end])
                    || (text[end] == u16::from(b'-')
                        && text.get(end + 1).copied().is_some_and(slug_unit)
                        && end > slug_start))
            {
                end += 1;
            }
            // A trailing `.` ends a sentence; a word glued on (`helper:Abc`, `bg:a/b`) is not a reference.
            let after_ok = text.get(end).is_none_or(|&unit| {
                !glue(unit)
                    || (unit == u16::from(b'.')
                        && text.get(end + 1).is_none_or(|&next| !slug_unit(next)))
            });
            if end > slug_start && end - slug_start <= MAX_SLUG && after_ok {
                out.push(AgentRefSpan { start: at, end, slug_start, kind });
                at = end;
                continue;
            }
        }
        at += 1;
    }
    out
}

/// Words that say the hex run after them is a commit (`merged as 3f2a9c1`, `commit 3f2a9c1`,
/// `--sha 3f2a…`), within the three words before it in the same sentence.
const COMMIT_WORDS: &[&str] = &[
    "commit",
    "commits",
    "committed",
    "sha",
    "shas",
    "sha1",
    "hash",
    "merged",
    "merge",
    "landed",
    "land",
    "lands",
    "revert",
    "reverts",
    "reverted",
    "reverting",
    "cherry-pick",
    "cherry-picked",
    "picked",
    "rebased",
    "rebase",
    "fixup",
    "squash",
    "squashed",
    "pushed",
    "amend",
    "amended",
    "bisect",
    "blame",
    "tagged",
    "head",
    "git",
    "checkout",
    "tip",
    "pinned",
    "pin",
];

/// Words that say so only right before it (`main is at 3f2a9c1`, `rebased onto 3f2a9c1`).
/// Not `to` or `from`: "sent to af6ac0a5" names a helper.
const NEXT_TO_WORDS: &[&str] = &["at", "onto", "@"];

/// Whether the bare hex run at `start..end` of `text` (UTF-16 units) is written as a commit: a full
/// 40-character SHA, either end of a `a..b` range, a commit word in the three words before it
/// (same sentence), `at`/`onto` right before it, or right after an issue or pull request reference
/// (`hq#2563 (db0677c6)`). A hex run with none of those is an id of something else (a helper, a
/// task, a hash of a file) and stays text: a link to a commit that does not exist is worse than
/// no link (Leo, 2026-12-12, of helper ids drawn as GitHub commits).
#[must_use]
pub fn commit_context(text: &[u16], start: usize, end: usize) -> bool {
    if end > text.len() || start >= end {
        return false;
    }
    if end - start == 40 {
        return true;
    }
    let dot = u16::from(b'.');
    let range_after = text.get(end..end + 2) == Some(&[dot, dot][..]);
    let range_before = start >= 2 && text[start - 2..start] == [dot, dot];
    if range_after || range_before {
        return true;
    }
    // The words before it on its line, back to the sentence's start, last first.
    let mut words: Vec<String> = Vec::new();
    let mut word = String::new();
    let mut at = start;
    while at > 0 && words.len() < 3 {
        at -= 1;
        let unit = text[at];
        let ch = if unit < 128 { char::from(unit as u8) } else { ' ' };
        if ch == '\n' {
            break;
        }
        let ends_sentence = matches!(ch, '.' | '!' | '?' | ';')
            && text.get(at + 1).is_none_or(|&u| u == u16::from(b' ') || u == u16::from(b'\n'));
        if ch.is_whitespace()
            || ends_sentence
            || matches!(ch, '(' | ')' | ',' | '`' | '"' | '\'' | '[' | ']' | '*' | '=')
        {
            if !word.is_empty() {
                words.push(word.chars().rev().collect());
                word.clear();
            }
            if ends_sentence {
                break;
            }
        } else {
            word.push(ch.to_ascii_lowercase());
        }
    }
    if !word.is_empty() && words.len() < 3 {
        words.push(word.chars().rev().collect());
    }
    let trimmed = |w: &str| w.trim_matches(|c: char| matches!(c, ':' | '-')).to_owned();
    if let Some(first) = words.first() {
        if NEXT_TO_WORDS.contains(&trimmed(first).as_str()) {
            return true;
        }
        // `hq#2563 (db0677c6)`, `cmux#12 3f2a9c1`: the commit of that pull request.
        if let Some((_, number)) = first.rsplit_once('#')
            && !number.is_empty()
            && number.bytes().all(|b| b.is_ascii_digit())
        {
            return true;
        }
    }
    words.iter().any(|w| COMMIT_WORDS.contains(&trimmed(w).as_str()) || w.starts_with("--sha"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn units(text: &str) -> Vec<u16> {
        text.encode_utf16().collect()
    }

    fn refs(text: &str) -> Vec<String> {
        let units = units(text);
        scan_agent_refs(&units)
            .iter()
            .map(|span| String::from_utf16_lossy(&units[span.start..span.end]))
            .collect()
    }

    fn commit(text: &str, sha: &str) -> bool {
        let units = units(text);
        let start = text.find(sha).expect("sha in text");
        let start = text[..start].encode_utf16().count();
        commit_context(&units, start, start + sha.len())
    }

    #[test]
    fn slugs_read_as_words() {
        assert_eq!(slug("Restore lane capacity (host 2)"), "restore-lane-capacity-host-2");
        assert_eq!(slug("  --Fix: CI/routing red!! "), "fix-ci-routing-red");
        assert_eq!(slug("日本語"), "");
        let long = slug(&"word ".repeat(30));
        assert!(long.len() <= MAX_SLUG && !long.ends_with('-'), "{long}");
        assert!(is_slug(&long));
    }

    #[test]
    fn references_round_trip() {
        let helper = AgentRef::named(AgentRefKind::Helper, "Restore lane capacity").unwrap();
        assert_eq!(helper.to_string(), "helper:restore-lane-capacity");
        assert_eq!(AgentRef::parse("helper:restore-lane-capacity"), Some(helper));
        assert_eq!(
            AgentRef::named(AgentRefKind::Bg, "bg-3f2a9c1").unwrap().to_string(),
            "bg:3f2a9c1"
        );
        assert_eq!(AgentRef::parse("helper:Bad"), None);
        assert_eq!(AgentRef::parse("worker:a"), None);
        assert_eq!(AgentRef::named(AgentRefKind::Session, "!!"), None);
    }

    #[test]
    fn scan_finds_references_in_prose() {
        assert_eq!(
            refs("helper:restore-lane-capacity finished; bg:3f2a9c1 and session:fix-ci run."),
            ["helper:restore-lane-capacity", "bg:3f2a9c1", "session:fix-ci"]
        );
        assert_eq!(refs("(helper:a1)."), ["helper:a1"]);
        // Glued to something else, or not a slug.
        assert!(refs("https://x/helper:abc the-helper:abc helper:Abc helper: abc helper:abc/def helper:ab-").is_empty());
        assert!(refs("mybg:abc session:abc.def").is_empty());
    }

    #[test]
    fn bare_hex_is_a_commit_only_in_commit_words() {
        // Leo's case: helper ids read as commits.
        assert!(!commit("helpers 012cdce and af6ac0a5 are still running", "012cdce"));
        assert!(!commit("helpers 012cdce and af6ac0a5 are still running", "af6ac0a5"));
        assert!(!commit("Started at 10:56. Helper a1400c2518e8625cc stalled", "a1400c2518e8625cc"));
        assert!(!commit("SendMessage to af6ac0a5 resumed it", "af6ac0a5"));
        // Commits as agents write them.
        assert!(commit("merged as 3f2a9c1d", "3f2a9c1d"));
        assert!(commit("landed in commit 3f2a9c1d", "3f2a9c1d"));
        assert!(commit("main is at 3f2a9c1d", "3f2a9c1d"));
        assert!(commit("rebased onto 3f2a9c1d", "3f2a9c1d"));
        assert!(commit("hq#2563 (db0677c6)", "db0677c6"));
        assert!(commit("3f2a9c1..9e8d7c6", "3f2a9c1"));
        assert!(commit("3f2a9c1..9e8d7c6", "9e8d7c6"));
        assert!(commit("cmux-gh land cmux#5 --sha 3f2a9c1d", "3f2a9c1d"));
        assert!(commit(
            "x 0123456789abcdef0123456789abcdef01234567",
            "0123456789abcdef0123456789abcdef01234567"
        ));
        // A commit word in an earlier sentence says nothing.
        assert!(!commit("The commit is in. Helper 3f2a9c1d runs", "3f2a9c1d"));
    }
}
