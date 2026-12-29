//! Text rules the compose ops share: Foundation's trims, the case- and diacritic-blind compare, the
//! contact address parser (`ContactAddress.parse`, CmuxHomeCore) and the internal-id test
//! (`String.isHomeInternalID`).

use serde::{Deserialize, Serialize};

/// `CharacterSet.whitespacesAndNewlines`.
pub fn is_space(c: char) -> bool {
    c.is_whitespace()
}

/// `CharacterSet.newlines`.
pub fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `HomeNewMessageDraft.separators`: `,` `;` and whitespace.
pub fn is_separator(c: char) -> bool {
    c == ',' || c == ';' || is_space(c)
}

/// `trimmingCharacters(in: .whitespacesAndNewlines)`.
pub fn trim_space(text: &str) -> &str {
    text.trim_matches(is_space)
}

/// `trimmingCharacters(in: HomeNewMessageDraft.separators)`.
pub fn trim_separators(text: &str) -> &str {
    text.trim_matches(is_separator)
}

/// `trimmingCharacters(in: .newlines)`.
pub fn trim_newlines(text: &str) -> &str {
    text.trim_matches(is_newline)
}

/// A combining mark `.diacriticInsensitive` drops.
fn is_combining(c: char) -> bool {
    matches!(c, '\u{300}'..='\u{36F}' | '\u{1AB0}'..='\u{1AFF}' | '\u{1DC0}'..='\u{1DFF}' | '\u{20D0}'..='\u{20FF}' | '\u{FE20}'..='\u{FE2F}')
}

/// The base letter of a precomposed Latin letter (its canonical decomposition's first scalar).
fn base(c: char) -> char {
    match c {
        'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' | 'ā' | 'ă' | 'ą' | 'ǎ' => 'a',
        'ç' | 'ć' | 'ĉ' | 'ċ' | 'č' => 'c',
        'ď' => 'd',
        'è' | 'é' | 'ê' | 'ë' | 'ē' | 'ĕ' | 'ė' | 'ę' | 'ě' => 'e',
        'ĝ' | 'ğ' | 'ġ' | 'ģ' => 'g',
        'ĥ' => 'h',
        'ì' | 'í' | 'î' | 'ï' | 'ĩ' | 'ī' | 'ĭ' | 'į' | 'ǐ' => 'i',
        'ĵ' => 'j',
        'ķ' => 'k',
        'ĺ' | 'ļ' | 'ľ' => 'l',
        'ñ' | 'ń' | 'ņ' | 'ň' => 'n',
        'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ō' | 'ŏ' | 'ő' | 'ǒ' => 'o',
        'ŕ' | 'ŗ' | 'ř' => 'r',
        'ś' | 'ŝ' | 'ş' | 'š' | 'ș' => 's',
        'ţ' | 'ť' | 'ț' => 't',
        'ù' | 'ú' | 'û' | 'ü' | 'ũ' | 'ū' | 'ŭ' | 'ů' | 'ű' | 'ų' | 'ǔ' => 'u',
        'ŵ' => 'w',
        'ý' | 'ÿ' | 'ŷ' => 'y',
        'ź' | 'ż' | 'ž' => 'z',
        other => other,
    }
}

/// The text `[.caseInsensitive, .diacriticInsensitive]` compares: lowercased, marks dropped.
pub fn fold(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    text.chars().flat_map(char::to_lowercase).filter(|c| !is_combining(*c)).map(base).collect()
}

/// `a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame`.
pub fn folded_equal(a: &str, b: &str) -> bool {
    if a.is_ascii() && b.is_ascii() {
        return a.eq_ignore_ascii_case(b);
    }
    fold(a) == fold(b)
}

/// `a.range(of: b, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil`.
pub fn folded_prefix(a: &str, b: &str) -> bool {
    if a.is_ascii() && b.is_ascii() {
        return a
            .as_bytes()
            .get(..b.len())
            .is_some_and(|head| head.eq_ignore_ascii_case(b.as_bytes()));
    }
    fold(a).starts_with(&fold(b))
}

#[inline]
fn contains_ascii_ci(haystack: &[u8], needle: &[u8]) -> bool {
    let Some((&first, rest)) = needle.split_first() else {
        return true;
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

/// Pre-folded search needle so scanning a contact list folds the query once instead of per item.
pub(crate) enum FoldedNeedle<'a> {
    Ascii(std::borrow::Cow<'a, [u8]>),
    Unicode(String),
}

impl<'a> FoldedNeedle<'a> {
    #[inline]
    pub(crate) fn new(needle: &'a str) -> Self {
        if needle.is_ascii() {
            Self::Ascii(std::borrow::Cow::Borrowed(needle.as_bytes()))
        } else {
            let folded = fold(needle);
            if folded.is_ascii() {
                Self::Ascii(std::borrow::Cow::Owned(folded.into_bytes()))
            } else {
                Self::Unicode(folded)
            }
        }
    }

    #[inline]
    pub(crate) fn is_equal(&self, candidate: &str) -> bool {
        match self {
            Self::Ascii(needle) => {
                if candidate.is_ascii() {
                    candidate.as_bytes().eq_ignore_ascii_case(needle)
                } else {
                    fold(candidate).as_bytes().eq_ignore_ascii_case(needle)
                }
            }
            Self::Unicode(needle) => fold(candidate) == *needle,
        }
    }

    #[inline]
    pub(crate) fn is_prefix_of(&self, candidate: &str) -> bool {
        match self {
            Self::Ascii(needle) => {
                if candidate.is_ascii() {
                    candidate
                        .as_bytes()
                        .get(..needle.len())
                        .is_some_and(|head| head.eq_ignore_ascii_case(needle))
                } else {
                    let folded = fold(candidate);
                    folded
                        .as_bytes()
                        .get(..needle.len())
                        .is_some_and(|head| head.eq_ignore_ascii_case(needle))
                }
            }
            Self::Unicode(needle) => fold(candidate).starts_with(needle.as_str()),
        }
    }

    #[inline]
    pub(crate) fn is_in(&self, candidate: &str) -> bool {
        match self {
            Self::Ascii(needle) => {
                if needle.is_empty() {
                    return true;
                }
                if candidate.is_ascii() {
                    contains_ascii_ci(candidate.as_bytes(), needle)
                } else {
                    contains_ascii_ci(fold(candidate).as_bytes(), needle)
                }
            }
            Self::Unicode(needle) => {
                if needle.is_empty() {
                    return true;
                }
                fold(candidate).contains(needle.as_str())
            }
        }
    }
}

/// `a.range(of: b, options: [.caseInsensitive, .diacriticInsensitive]) != nil`.
pub fn folded_contains(a: &str, b: &str) -> bool {
    if b.is_empty() {
        return true;
    }
    if a.is_ascii() && b.is_ascii() {
        return contains_ascii_ci(a.as_bytes(), b.as_bytes());
    }
    fold(a).contains(&fold(b))
}

/// `a.caseInsensitiveCompare(b) == .orderedSame` (and the localized form).
pub fn case_equal(a: &str, b: &str) -> bool {
    if a.is_ascii() && b.is_ascii() {
        return a.eq_ignore_ascii_case(b);
    }
    a.to_lowercase() == b.to_lowercase()
}

fn take_ascii_digits<'a>(s: &mut &'a [u8]) -> &'a [u8] {
    let end = s.iter().position(|b| !b.is_ascii_digit()).unwrap_or(s.len());
    let (digits, rest) = s.split_at(end);
    *s = rest;
    let first = digits.iter().position(|&b| b != b'0').unwrap_or(digits.len());
    digits.get(first..).unwrap_or_default()
}

fn standard_order_ascii(mut a: &[u8], mut b: &[u8]) -> std::cmp::Ordering {
    use std::cmp::Ordering;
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
    a.len().cmp(&b.len())
}

fn take_str_digits<'a>(s: &mut &'a str) -> &'a str {
    let end = s.bytes().position(|b| !b.is_ascii_digit()).unwrap_or(s.len());
    let (digits, rest) = s.split_at(end);
    *s = rest;
    digits.trim_start_matches('0')
}

/// `localizedStandardCompare`: case-blind, with runs of digits compared as numbers.
pub fn standard_order(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    if a.is_ascii() && b.is_ascii() {
        return standard_order_ascii(a.as_bytes(), b.as_bytes());
    }
    let (a, b) = (fold(a), fold(b));
    let (mut x, mut y) = (a.as_str(), b.as_str());
    loop {
        match (x.chars().next(), y.chars().next()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(p), Some(q)) if p.is_ascii_digit() && q.is_ascii_digit() => {
                let (m, n) = (take_str_digits(&mut x), take_str_digits(&mut y));
                let order = m.len().cmp(&n.len()).then_with(|| m.cmp(n));
                if order != Ordering::Equal {
                    return order;
                }
            }
            (Some(p), Some(q)) => {
                if p != q {
                    return p.cmp(&q);
                }
                x = x.get(p.len_utf8()..).unwrap_or_default();
                y = y.get(q.len_utf8()..).unwrap_or_default();
            }
        }
    }
}

/// `String.isHomeInternalID`: `addr_…`, `user_…`, `conv_…` and the other owner id shapes.
pub fn is_home_internal_id(text: &str) -> bool {
    const PREFIXES: &[&str] =
        &["addr", "user", "agent", "conv", "inv", "msg", "team", "inst", "grant", "task", "vm"];
    let Some((prefix, rest)) = text.split_once('_') else {
        return false;
    };
    PREFIXES.contains(&prefix)
        && !rest.is_empty()
        && rest.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

/// An email or phone number (`ContactAddress`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Address {
    pub kind: AddressKind,
    /// The normalized address (`description`): a lowercased email, or `+` and the digits.
    pub value: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AddressKind {
    Email,
    Phone,
}

impl Address {
    pub fn is_email(&self) -> bool {
        self.kind == AddressKind::Email
    }
}

/// `ContactAddress.parse(_:defaultCallingCode:)`.
pub fn parse_address(input: &str, calling_code: &str) -> Option<Address> {
    let trimmed = trim_space(input);
    if trimmed.is_empty() || trimmed.chars().count() > 254 {
        return None;
    }
    if trimmed.contains('@') { parse_email(trimmed) } else { parse_phone(trimmed, calling_code) }
}

fn parse_email(text: &str) -> Option<Address> {
    let value = text.to_lowercase();
    let pieces: Vec<&str> = value.split('@').collect();
    let [local, domain] = pieces.as_slice() else {
        return None;
    };
    if local.is_empty() || local.chars().count() > 64 {
        return None;
    }
    if !domain.contains('.')
        || domain.starts_with('.')
        || domain.ends_with('.')
        || domain.contains("..")
    {
        return None;
    }
    let local_ok = local.chars().all(|c| c.is_alphanumeric() || ".!#$%&'*+/=?^_`{|}~-".contains(c));
    let domain_ok = domain.chars().all(|c| c.is_alphanumeric() || c == '.' || c == '-');
    if !local_ok
        || !domain_ok
        || local.starts_with('.')
        || local.ends_with('.')
        || local.contains("..")
    {
        return None;
    }
    let tld = domain.rsplit('.').next().unwrap_or("");
    if tld.chars().count() < 2 || !tld.chars().all(char::is_alphabetic) {
        return None;
    }
    Some(Address { kind: AddressKind::Email, value })
}

fn parse_phone(text: &str, calling_code: &str) -> Option<Address> {
    let mut has_plus = false;
    let mut digits = String::new();
    for (index, c) in text.chars().enumerate() {
        if c == '+' {
            if index != 0 {
                return None;
            }
            has_plus = true;
        } else if c.is_ascii_digit() {
            digits.push(c);
        } else if !" ()-./\u{00A0}".contains(c) {
            return None;
        }
    }
    if !has_plus {
        if let Some(rest) = digits.strip_prefix("00") {
            digits = rest.to_owned();
        } else if calling_code == "1" && digits.len() == 11 && digits.starts_with('1') {
            // Already carries the North American country code.
        } else {
            digits = format!("{calling_code}{digits}");
        }
    }
    if !(8..=15).contains(&digits.len()) || digits.starts_with('0') {
        return None;
    }
    if calling_code == "1" && digits.starts_with('1') && digits.len() != 11 {
        return None;
    }
    Some(Address { kind: AddressKind::Phone, value: format!("+{digits}") })
}

/// `ContactAddress.parse` with the default calling code, `1`.
pub fn address(input: &str) -> Option<Address> {
    parse_address(input, "1")
}
