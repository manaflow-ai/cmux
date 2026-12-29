//! The Home list's shared values as the Swift side sends them: a participant
//! (CmuxHomeCore `Participant`, its own Codable keys), a list row (the parts of
//! `InboxRow` the rules read) and a contact (`HomeContact`), plus the text rules
//! every Home names people with (`visibleName`, `initials`, the search fold).

use serde::{Deserialize, Serialize};
use std::cmp::Ordering;
use std::collections::BTreeMap;

/// A person or an agent principal (`Participant.Kind`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ParticipantKind {
    #[default]
    Human,
    Agent,
}

/// `Participant.AgentClass`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AgentClass {
    Chief,
    Agent,
}

/// `Participant.Membership`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum Membership {
    #[default]
    Active,
    Invited,
}

/// `Participant.Role` (the Cloud owner's group role).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Role {
    #[serde(rename = "owner")]
    Owner,
    #[serde(rename = "admin")]
    Admin,
    #[serde(rename = "member")]
    Member,
    #[serde(rename = "read_only")]
    ReadOnly,
}

/// A member of a conversation, as CmuxHomeCore's `Participant` encodes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub struct Participant {
    pub id: String,
    pub kind: ParticipantKind,
    pub display_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_class: Option<AgentClass>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub owner_user: Option<String>,
    pub membership: Membership,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invited_contact: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<Role>,
}

impl Participant {
    /// An agent of the Chief class (`Participant.isChief`).
    pub fn is_chief(&self) -> bool {
        self.kind == ParticipantKind::Agent && self.agent_class == Some(AgentClass::Chief)
    }

    /// Borrowed view of `visible_name` for callers that do not need an owned `String`.
    pub(crate) fn visible_name_str(&self) -> &str {
        let invited = self.invited_contact.as_deref().unwrap_or("");
        for candidate in [self.display_name.as_str(), invited] {
            let trimmed = candidate.trim();
            if !trimmed.is_empty() && !is_home_internal_id(trimmed) {
                return trimmed;
            }
        }
        ""
    }

    /// The name a person reads (`Participant.visibleName`): the display name, else the invited
    /// address, trimmed; never an internal id.
    pub fn visible_name(&self) -> String {
        self.visible_name_str().to_owned()
    }

    /// One or two letters for a monogram (`Participant.initials`); "?" for none.
    pub fn initials(&self) -> String {
        initials_of(self.visible_name_str())
    }
}

/// `Participant.initials` of a visible name.
pub fn initials_of(name: &str) -> String {
    let mut out = String::with_capacity(2);
    let mut count = 0usize;
    for word in name.split([' ', '-', '_']) {
        if let Some(c) = word.chars().next() {
            if c.is_ascii() {
                out.push(c.to_ascii_uppercase());
            } else {
                out.extend(c.to_uppercase());
            }
            count = count.saturating_add(1);
            if count == 2 {
                break;
            }
        }
    }
    if out.is_empty() {
        out.push('?');
    }
    out
}

/// An id the Home owners mint (`String.isHomeInternalID`): `PREFIX_rest` with a known prefix and
/// an ASCII letters, digits, `_` and `-` rest.
pub fn is_home_internal_id(text: &str) -> bool {
    let Some((prefix, rest)) = text.split_once('_') else {
        return false;
    };
    matches!(
        prefix,
        "addr"
            | "user"
            | "agent"
            | "conv"
            | "inv"
            | "msg"
            | "team"
            | "inst"
            | "grant"
            | "task"
            | "vm"
    ) && !rest.is_empty()
        && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// A row's kind (`ConversationSummary.Kind`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum RowKind {
    Chief,
    #[default]
    Direct,
    Group,
}

/// One row of the conversation list: the parts of `InboxRow` (and its summary) the rules read.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub struct Row {
    pub id: String,
    pub kind: RowKind,
    pub title: String,
    pub preview: String,
    /// The newest activity, seconds since 1970.
    pub timestamp: f64,
    pub unread: i64,
    pub mentions: i64,
    /// The owner pinned it (`InboxRow.isPinned`).
    pub is_pinned: bool,
    pub is_typing: bool,
    /// `summary.muted`.
    pub muted: bool,
    /// `summary.isChannel` (a group with its own Chief).
    pub is_channel: bool,
    /// `summary.lastSeq`.
    pub last_seq: i64,
    /// `summary.participants`.
    pub participants: Vec<Participant>,
}

impl Row {
    /// A participant is invited and has not joined (`hasInvitedParticipant`).
    pub fn has_invited_participant(&self) -> bool {
        self.participants.iter().any(|p| p.membership == Membership::Invited)
    }

    /// The participants other than `me`.
    pub fn others<'a>(&'a self, me: Option<&'a str>) -> impl Iterator<Item = &'a Participant> + 'a {
        self.participants.iter().filter(move |p| Some(p.id.as_str()) != me)
    }

    /// The search match (`InboxRow.matches`): the title, the preview or a member's name.
    pub fn matches(&self, needle: &str, me: Option<&str>) -> bool {
        if needle.is_empty() {
            return false;
        }
        if needle.is_ascii()
            && self.title.is_ascii()
            && self.preview.is_ascii()
            && self.others(me).all(|p| p.display_name.is_ascii())
        {
            return contains_ascii_ci(self.title.as_bytes(), needle.as_bytes())
                || contains_ascii_ci(self.preview.as_bytes(), needle.as_bytes())
                || self
                    .others(me)
                    .any(|p| contains_ascii_ci(p.display_name.as_bytes(), needle.as_bytes()));
        }
        let folded = fold(needle);
        self.matches_folded(&folded, me)
    }

    /// Search match against an already-folded `needle` (avoids re-folding per row/field).
    pub(crate) fn matches_folded(&self, folded_needle: &str, me: Option<&str>) -> bool {
        standard_contains_folded(&self.title, folded_needle)
            || standard_contains_folded(&self.preview, folded_needle)
            || self.others(me).any(|p| standard_contains_folded(&p.display_name, folded_needle))
    }
}

/// Where a contact comes from (`HomeContact.Source`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ContactSource {
    Team,
    Connection,
    Agent,
}

/// A person (or Chief) New Message offers (`HomeContact`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Contact {
    pub id: String,
    pub name: String,
    pub source: ContactSource,
}

/// Where a Chief's brain runs (`HomeChiefPlace`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", tag = "kind")]
pub enum ChiefPlace {
    ThisMac,
    Cloud,
    Server { name: String },
}

/// The roster the list reads (`HomeChiefRoster`): the main Chief and each Chief's place.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub struct Roster {
    pub main: Option<String>,
    pub places: BTreeMap<String, ChiefPlace>,
}

/// One character as Foundation's standard (Finder) comparison sees it: lower case, without its
/// accent, full-width forms as ASCII.
fn fold_char(c: char, out: &mut String) {
    if c.is_ascii() {
        out.push(c.to_ascii_lowercase());
        return;
    }
    let c = match c as u32 {
        0xFF01..=0xFF5E => char::from_u32((c as u32).saturating_sub(0xFEE0)).unwrap_or(c),
        0x3000 => ' ',
        _ => c,
    };
    let base = match c {
        'À'..='Å' | 'à'..='å' | 'Ā' | 'ā' | 'Ă' | 'ă' | 'Ą' | 'ą' => 'a',
        'Ç' | 'ç' | 'Ć' | 'ć' | 'Ĉ' | 'ĉ' | 'Ċ' | 'ċ' | 'Č' | 'č' => 'c',
        'Ď' | 'ď' => 'd',
        'È'..='Ë' | 'è'..='ë' | 'Ē' | 'ē' | 'Ĕ' | 'ĕ' | 'Ė' | 'ė' | 'Ę' | 'ę' | 'Ě' | 'ě' => {
            'e'
        }
        'Ĝ' | 'ĝ' | 'Ğ' | 'ğ' | 'Ġ' | 'ġ' | 'Ģ' | 'ģ' => 'g',
        'Ĥ' | 'ĥ' => 'h',
        'Ì'..='Ï' | 'ì'..='ï' | 'Ĩ' | 'ĩ' | 'Ī' | 'ī' | 'Ĭ' | 'ĭ' | 'Į' | 'į' | 'İ' => {
            'i'
        }
        'Ĵ' | 'ĵ' => 'j',
        'Ķ' | 'ķ' => 'k',
        'Ĺ' | 'ĺ' | 'Ļ' | 'ļ' | 'Ľ' | 'ľ' => 'l',
        'Ñ' | 'ñ' | 'Ń' | 'ń' | 'Ņ' | 'ņ' | 'Ň' | 'ň' => 'n',
        'Ò'..='Ö' | 'Ø' | 'ò'..='ö' | 'ø' | 'Ō' | 'ō' | 'Ŏ' | 'ŏ' | 'Ő' | 'ő' => 'o',
        'Ŕ' | 'ŕ' | 'Ŗ' | 'ŗ' | 'Ř' | 'ř' => 'r',
        'Ś' | 'ś' | 'Ŝ' | 'ŝ' | 'Ş' | 'ş' | 'Š' | 'š' => 's',
        'Ţ' | 'ţ' | 'Ť' | 'ť' => 't',
        'Ù'..='Ü'
        | 'ù'..='ü'
        | 'Ũ'
        | 'ũ'
        | 'Ū'
        | 'ū'
        | 'Ŭ'
        | 'ŭ'
        | 'Ů'
        | 'ů'
        | 'Ű'
        | 'ű'
        | 'Ų'
        | 'ų' => 'u',
        'Ý' | 'ý' | 'ÿ' | 'Ÿ' => 'y',
        'Ź' | 'ź' | 'Ż' | 'ż' | 'Ž' | 'ž' => 'z',
        // Combining marks (an accent sent decomposed) fold away.
        '\u{0300}'..='\u{036F}' => return,
        _ => {
            out.extend(c.to_lowercase());
            return;
        }
    };
    out.push(base);
}

/// `text` folded case, accent and width aside (Foundation's `.caseInsensitive,
/// .diacriticInsensitive, .widthInsensitive`).
pub fn fold(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        fold_char(c, &mut out);
    }
    out
}

/// Zero-allocation ASCII case-insensitive substring check.
fn contains_ascii_ci(haystack: &[u8], needle: &[u8]) -> bool {
    let Some((&first, rest)) = needle.split_first() else {
        return false;
    };
    if haystack.len() < needle.len() {
        return false;
    }
    let first_lo = first.to_ascii_lowercase();
    let first_hi = first.to_ascii_uppercase();
    if rest.is_empty() {
        return haystack.iter().any(|&b| b == first_lo || b == first_hi);
    }
    haystack.windows(needle.len()).any(|w| {
        w.split_first().is_some_and(|(&b, tail)| {
            (b == first_lo || b == first_hi) && tail.eq_ignore_ascii_case(rest)
        })
    })
}

/// Search `text` against an already-folded `folded_needle`.
pub(crate) fn standard_contains_folded(text: &str, folded_needle: &str) -> bool {
    if folded_needle.is_empty() {
        return false;
    }
    if text.is_ascii() {
        // ASCII text folds strictly to ASCII, so a non-ASCII folded needle cannot match.
        return folded_needle.is_ascii()
            && contains_ascii_ci(text.as_bytes(), folded_needle.as_bytes());
    }
    fold(text).contains(folded_needle)
}

/// `String.localizedStandardContains`: `text` holds `needle`, case, accent and width aside. An
/// empty needle is in no text (Foundation's answer).
pub fn standard_contains(text: &str, needle: &str) -> bool {
    if needle.is_empty() {
        return false;
    }
    if text.is_ascii() && needle.is_ascii() {
        return contains_ascii_ci(text.as_bytes(), needle.as_bytes());
    }
    let folded = fold(needle);
    standard_contains_folded(text, &folded)
}

fn take_ascii_digits<'a>(s: &mut &'a [u8]) -> &'a [u8] {
    let end = s.iter().position(|b| !b.is_ascii_digit()).unwrap_or(s.len());
    let (digits, rest) = s.split_at(end);
    *s = rest;
    let first = digits.iter().position(|&b| b != b'0').unwrap_or(digits.len());
    digits.get(first..).unwrap_or_default()
}

fn compare_ascii_ci(orig_a: &[u8], orig_b: &[u8]) -> Ordering {
    let (mut a, mut b) = (orig_a, orig_b);
    while let (Some(&p), Some(&q)) = (a.first(), b.first()) {
        if p.is_ascii_digit() && q.is_ascii_digit() {
            let (m, n) = (take_ascii_digits(&mut a), take_ascii_digits(&mut b));
            let order = m.len().cmp(&n.len()).then_with(|| m.cmp(n));
            if order != Ordering::Equal {
                return order;
            }
        } else {
            let order = p.to_ascii_lowercase().cmp(&q.to_ascii_lowercase());
            if order != Ordering::Equal {
                return order;
            }
            a = a.get(1..).unwrap_or_default();
            b = b.get(1..).unwrap_or_default();
        }
    }
    match (a.is_empty(), b.is_empty()) {
        (true, true) => {
            orig_a.iter().map(u8::to_ascii_lowercase).cmp(orig_b.iter().map(u8::to_ascii_lowercase))
        }
        (true, false) => Ordering::Less,
        (false, true) => Ordering::Greater,
        (false, false) => Ordering::Equal,
    }
}

/// Finder comparison on two already-folded strings, slicing ASCII digit runs without allocating.
pub(crate) fn standard_compare_folded(orig_a: &str, orig_b: &str) -> Ordering {
    let (mut a, mut b) = (orig_a, orig_b);
    loop {
        match (a.as_bytes().first().copied(), b.as_bytes().first().copied()) {
            (None, None) => return orig_a.cmp(orig_b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(pa), Some(qb)) if pa.is_ascii_digit() && qb.is_ascii_digit() => {
                let mut ab = a.as_bytes();
                let mut bb = b.as_bytes();
                let (m, n) = (take_ascii_digits(&mut ab), take_ascii_digits(&mut bb));
                let order = m.len().cmp(&n.len()).then_with(|| m.cmp(n));
                if order != Ordering::Equal {
                    return order;
                }
                let consumed_a = a.len().saturating_sub(ab.len());
                let consumed_b = b.len().saturating_sub(bb.len());
                a = a.get(consumed_a..).unwrap_or_default();
                b = b.get(consumed_b..).unwrap_or_default();
            }
            (Some(pa), Some(qb)) if pa < 0x80 && qb < 0x80 => {
                if pa != qb {
                    return pa.cmp(&qb);
                }
                a = a.get(1..).unwrap_or_default();
                b = b.get(1..).unwrap_or_default();
            }
            _ => {
                let Some(p) = a.chars().next() else {
                    return Ordering::Less;
                };
                let Some(q) = b.chars().next() else {
                    return Ordering::Greater;
                };
                if p != q {
                    return p.cmp(&q);
                }
                a = a.get(p.len_utf8()..).unwrap_or_default();
                b = b.get(q.len_utf8()..).unwrap_or_default();
            }
        }
    }
}

/// `String.localizedStandardCompare`: Finder's order, case and accent aside, digit runs by value.
pub fn standard_compare(a: &str, b: &str) -> Ordering {
    if a.is_ascii() && b.is_ascii() {
        return compare_ascii_ci(a.as_bytes(), b.as_bytes());
    }
    let (a, b) = (fold(a), fold(b));
    standard_compare_folded(&a, &b)
}
