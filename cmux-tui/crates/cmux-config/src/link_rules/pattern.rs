//! URL rules (`browser.urlsToAlwaysOpenExternally`, a `terminal.linkOpener`
//! rule's URL pattern), matched as classic cmux matched them: plain text is a
//! case-insensitive substring, `*`/`?` are wildcards, `re:` is a bounded
//! regex. Ported from Swift `BrowserExternalURLPatternMatcher` (itself classic
//! `CmuxSettings` `BrowserExternalURLPolicy`), with its exact bounds and its
//! exact accept and refuse rules for a regex ([`regex_accepts`]).

use std::borrow::Cow;

use regex::{Regex, RegexBuilder};

/// The longest target a matcher considers, in UTF-8 bytes.
const MAXIMUM_TARGET_LENGTH: usize = 16_384;
/// Each rule gets its own bounded slice, so a costly rule cannot keep a later
/// one from being considered.
const MAXIMUM_MATCH_OPERATIONS_PER_PATTERN: i64 = 32_768;
/// The most rules one matcher keeps.
const MAXIMUM_PATTERN_COUNT: usize = 256;
/// The most values one matcher inspects.
const MAXIMUM_INPUT_VALUE_COUNT: usize = 512;
/// The longest rule accepted for matching, in UTF-8 bytes.
const MAXIMUM_PATTERN_LENGTH: usize = 4096;
/// The total rule text one matcher keeps, in characters.
const MAXIMUM_TOTAL_PATTERN_LENGTH: usize = 65_536;
/// The longest regex text accepted, in UTF-8 bytes.
const MAXIMUM_EXPRESSION_LENGTH: usize = 8_192;
/// Two quantifiers and one alternation cover normal URL rules (`https?`,
/// `.*`, `\d+`).
const MAXIMUM_QUANTIFIER_COUNT: usize = 2;
const MAXIMUM_ALTERNATION_COUNT: usize = 1;
/// At most one variable-width quantifier; the `.*`/`.+` subset is turned into
/// a bounded glob before this gate.
const MAXIMUM_VARIABLE_QUANTIFIER_COUNT: usize = 1;
/// The largest `{n}` / `{n,m}` bound.
const MAXIMUM_REPEAT: u64 = 16_384;
/// Stack-buffered ASCII glob token sentinels (disjoint from `0x00..=0x7F` ASCII).
const INLINE_GLOB_STAR: u8 = 0xFE;
const INLINE_GLOB_ONE: u8 = 0xFF;
const MAX_INLINE_GLOB_PATTERN_LEN: usize = 254;
const INLINE_GLOB_BUF_LEN: usize = 256;

/// The normalized, compiled rules of one list.
#[derive(Debug, Clone)]
pub struct Matcher {
    patterns: Vec<String>,
    compiled: Vec<Compiled>,
}

impl Matcher {
    /// Builds a matcher from rules, one per value or line; blank lines,
    /// `#` comments and repeats are dropped and the bounds applied.
    pub fn new<S: AsRef<str>>(values: &[S]) -> Self {
        let patterns = normalized_patterns(values);
        let compiled = patterns.iter().map(|pattern| compile(pattern)).collect();
        Self { patterns, compiled }
    }

    /// The normalized rules.
    pub fn patterns(&self) -> &[String] {
        &self.patterns
    }

    /// Whether a rule matches `target` (a URL's absolute string).
    pub fn matches(&self, target: &str) -> bool {
        if target.len() > MAXIMUM_TARGET_LENGTH || self.compiled.is_empty() {
            return false;
        }
        let lowered = lowercase_cow(target);
        let mut characters: Option<Vec<char>> = None;
        self.compiled.iter().any(|pattern| {
            let mut budget = MAXIMUM_MATCH_OPERATIONS_PER_PATTERN;
            pattern.matches(target, &lowered, &mut characters, &mut budget)
        })
    }
}

#[inline]
fn lowercase_cow(text: &str) -> Cow<'_, str> {
    if text.is_ascii() {
        if text.bytes().any(|byte| byte.is_ascii_uppercase()) {
            Cow::Owned(text.to_ascii_lowercase())
        } else {
            Cow::Borrowed(text)
        }
    } else {
        Cow::Owned(text.to_lowercase())
    }
}

#[inline]
fn contains_lowercase_needle(lowered_haystack: &str, pattern: &str) -> bool {
    if pattern.is_empty() {
        return true;
    }
    if pattern.is_ascii() {
        if !pattern.bytes().any(|byte| byte.is_ascii_uppercase()) {
            return lowered_haystack.contains(pattern);
        }
        let needle = pattern.as_bytes();
        let hay = lowered_haystack.as_bytes();
        let Some((&first, rest_needle)) = needle.split_first() else {
            return true;
        };
        if needle.len() > hay.len() {
            return false;
        }
        let first_lower = first.to_ascii_lowercase();
        let last_start = hay.len().saturating_sub(needle.len());
        let mut pos = 0usize;
        while pos <= last_start {
            let search_slice = hay.get(pos..=last_start).unwrap_or_default();
            let Some(rel) = search_slice.iter().position(|&b| b == first_lower) else {
                return false;
            };
            let hit = pos.saturating_add(rel);
            let tail_start = hit.saturating_add(1);
            let tail_end = hit.saturating_add(needle.len());
            if hay
                .get(tail_start..tail_end)
                .is_some_and(|tail| tail.eq_ignore_ascii_case(rest_needle))
            {
                return true;
            }
            pos = tail_start;
        }
        return false;
    }
    lowered_haystack.contains(pattern.to_lowercase().as_str())
}

/// Zero-allocation stack glob matcher for ASCII `*`/`?` patterns up to 254 bytes
/// against an already-lowercased ASCII target. Matches [`Wildcard`] semantics and
/// per-pattern operation budget identically.
fn match_ascii_glob_inline(pattern: &[u8], lowered: &str) -> bool {
    let mut tokens = [0u8; INLINE_GLOB_BUF_LEN];
    let mut len = 1usize;
    if let Some(first) = tokens.get_mut(0) {
        *first = INLINE_GLOB_STAR;
    }
    #[inline]
    fn push_lit(
        tokens: &mut [u8; INLINE_GLOB_BUF_LEN],
        len: &mut usize,
        cs: &mut usize,
        cl: &mut usize,
        b: u8,
    ) {
        if let Some(slot) = tokens.get_mut(*len) {
            *slot = b;
            if *cl == 0 {
                *cs = *len;
            }
            *cl = cl.saturating_add(1);
            *len = len.saturating_add(1);
        }
    }
    let mut escaping = false;
    let (mut cur_start, mut cur_len, mut best_start, mut best_len) =
        (1usize, 0usize, 0usize, 0usize);
    for &byte in pattern {
        if escaping {
            push_lit(
                &mut tokens,
                &mut len,
                &mut cur_start,
                &mut cur_len,
                byte.to_ascii_lowercase(),
            );
            escaping = false;
            continue;
        }
        match byte {
            b'\\' => escaping = true,
            b'*' | b'?' => {
                if cur_len > best_len {
                    best_start = cur_start;
                    best_len = cur_len;
                }
                cur_len = 0;
                let tok = if byte == b'*' { INLINE_GLOB_STAR } else { INLINE_GLOB_ONE };
                let skip =
                    byte == b'*' && tokens.get(len.saturating_sub(1)) == Some(&INLINE_GLOB_STAR);
                if !skip && let Some(slot) = tokens.get_mut(len) {
                    *slot = tok;
                    len = len.saturating_add(1);
                }
            }
            _ => push_lit(
                &mut tokens,
                &mut len,
                &mut cur_start,
                &mut cur_len,
                byte.to_ascii_lowercase(),
            ),
        }
    }
    if escaping {
        push_lit(&mut tokens, &mut len, &mut cur_start, &mut cur_len, b'\\');
    }
    if cur_len > best_len {
        best_start = cur_start;
        best_len = cur_len;
    }
    if tokens.get(len.saturating_sub(1)) != Some(&INLINE_GLOB_STAR)
        && let Some(slot) = tokens.get_mut(len)
    {
        *slot = INLINE_GLOB_STAR;
        len = len.saturating_add(1);
    }
    if best_len >= 2
        && let Some(anchor_bytes) = tokens.get(best_start..best_start.saturating_add(best_len))
        && let Ok(anchor) = std::str::from_utf8(anchor_bytes)
        && !lowered.contains(anchor)
    {
        return false;
    }
    let Some(tok_slice) = tokens.get(..len) else {
        return false;
    };
    let bytes = lowered.as_bytes();
    let mut budget = MAXIMUM_MATCH_OPERATIONS_PER_PATTERN;
    let mut token = 0usize;
    let mut character = 0usize;
    let mut last_star: Option<usize> = None;
    let mut star_match = 0usize;
    while let Some(&byte) = bytes.get(character) {
        budget = budget.saturating_sub(1);
        if budget < 0 {
            return false;
        }
        if let Some(&tok) = tok_slice.get(token) {
            if tok == INLINE_GLOB_ONE || tok == byte {
                token = token.saturating_add(1);
                character = character.saturating_add(1);
                continue;
            }
            if tok == INLINE_GLOB_STAR {
                last_star = Some(token);
                token = token.saturating_add(1);
                star_match = character;
                continue;
            }
        }
        if let Some(star) = last_star
            && star_match < bytes.len()
        {
            token = star.saturating_add(1);
            star_match = star_match.saturating_add(1);
            character = star_match;
            continue;
        }
        return false;
    }
    while tok_slice.get(token) == Some(&INLINE_GLOB_STAR) {
        token = token.saturating_add(1);
    }
    token == tok_slice.len()
}

/// Inline deduplicator for `matches`: avoids `HashSet` and `String` heap allocations
/// for the common case of up to 8 borrowed rules.
struct SmallSeen<'a> {
    inline: [&'a str; 8],
    inline_len: usize,
    overflow: Option<std::collections::HashSet<Cow<'a, str>>>,
}

impl<'a> SmallSeen<'a> {
    #[inline]
    fn new() -> Self {
        Self { inline: [""; 8], inline_len: 0, overflow: None }
    }

    #[inline]
    fn contains(&self, value: &str) -> bool {
        if let Some(set) = &self.overflow {
            return set.contains(value);
        }
        self.inline.get(..self.inline_len).is_some_and(|slice| slice.contains(&value))
    }

    #[inline]
    fn insert_borrowed(&mut self, value: &'a str) {
        if let Some(set) = &mut self.overflow {
            set.insert(Cow::Borrowed(value));
            return;
        }
        if let Some(slot) = self.inline.get_mut(self.inline_len) {
            *slot = value;
            self.inline_len = self.inline_len.saturating_add(1);
        } else {
            let mut set = std::collections::HashSet::with_capacity(16);
            for &existing in &self.inline {
                set.insert(Cow::Borrowed(existing));
            }
            set.insert(Cow::Borrowed(value));
            self.overflow = Some(set);
        }
    }

    fn insert_owned(&mut self, value: String) {
        let set = self.overflow.get_or_insert_with(|| {
            let mut s = std::collections::HashSet::with_capacity(16);
            for &existing in self.inline.get(..self.inline_len).unwrap_or_default() {
                s.insert(Cow::Borrowed(existing));
            }
            s
        });
        set.insert(Cow::Owned(value));
    }
}

/// Whether one rule list matches `target` without eagerly compiling patterns after the first match
/// or allocating `Compiled` / `String` structures for plain literal or short ASCII glob rules.
pub fn matches<S: AsRef<str>>(patterns: &[S], target: &str) -> bool {
    if target.len() > MAXIMUM_TARGET_LENGTH || patterns.is_empty() {
        return false;
    }
    let lowered = lowercase_cow(target);
    let mut characters: Option<Vec<char>> = None;
    let mut seen = SmallSeen::new();
    let mut count = 0usize;
    let mut total = 0usize;
    for value in patterns.iter().take(MAXIMUM_INPUT_VALUE_COUNT) {
        if total >= MAXIMUM_TOTAL_PATTERN_LENGTH {
            return false;
        }
        let raw = value.as_ref();
        let bounded_owned;
        let (text, borrowed): (&str, bool) = if raw.len() <= MAXIMUM_TOTAL_PATTERN_LENGTH {
            (raw, true)
        } else {
            bounded_owned = raw.chars().take(MAXIMUM_TOTAL_PATTERN_LENGTH).collect::<String>();
            (&bounded_owned, false)
        };
        for token in text.split(is_newline) {
            let normalized = token.trim();
            if normalized.is_empty() || normalized.starts_with('#') {
                continue;
            }
            if count > 0 && seen.contains(normalized) {
                continue;
            }
            let length =
                if normalized.is_ascii() { normalized.len() } else { normalized.chars().count() };
            if count >= MAXIMUM_PATTERN_COUNT
                || total.saturating_add(length) > MAXIMUM_TOTAL_PATTERN_LENGTH
            {
                return false;
            }
            count = count.saturating_add(1);
            total = total.saturating_add(length);
            if normalized.len() <= MAXIMUM_PATTERN_LENGTH
                && match_single_rule(normalized, target, &lowered, &mut characters)
            {
                return true;
            }
            if borrowed {
                // `text` borrows `raw` (which borrows `patterns`) when `borrowed` is true;
                // recover the exact subslice with the `'a` lifetime via offset from `raw`.
                let offset = (normalized.as_ptr() as usize).saturating_sub(raw.as_ptr() as usize);
                if let Some(sub) = raw.get(offset..offset.saturating_add(normalized.len())) {
                    seen.insert_borrowed(sub);
                }
            } else {
                seen.insert_owned(normalized.to_owned());
            }
        }
    }
    false
}

#[inline]
fn match_single_rule(
    normalized: &str,
    target: &str,
    lowered: &str,
    characters: &mut Option<Vec<char>>,
) -> bool {
    let is_re = normalized.get(..3).is_some_and(|prefix| prefix.eq_ignore_ascii_case("re:"));
    if !is_re {
        let has_glob = normalized.contains(['*', '?']);
        if !has_glob {
            if !is_regex_shaped(normalized) {
                return contains_lowercase_needle(lowered, normalized);
            }
        } else if normalized.is_ascii()
            && lowered.is_ascii()
            && normalized.len() <= MAX_INLINE_GLOB_PATTERN_LEN
            && !is_legacy_regex_wildcard(normalized)
        {
            return match_ascii_glob_inline(normalized.as_bytes(), lowered);
        }
    }
    let compiled = compile(normalized);
    let mut budget = MAXIMUM_MATCH_OPERATIONS_PER_PATTERN;
    compiled.matches(target, lowered, characters, &mut budget)
}

#[derive(Debug, Clone)]
enum Compiled {
    /// A case-insensitive substring (lowercased).
    Literal(String),
    /// A regex-shaped rule that is not `re:`: the substring, else the regex.
    LiteralFallback(String, Option<Regex>),
    Regex(Option<Regex>),
    Wildcard(Wildcard),
    Unmatchable,
}

impl Compiled {
    fn matches(
        &self,
        target: &str,
        lowered_target: &str,
        characters: &mut Option<Vec<char>>,
        budget: &mut i64,
    ) -> bool {
        match self {
            Self::Wildcard(wildcard) => wildcard.matches(lowered_target, characters, budget),
            Self::Literal(literal) => lowered_target.contains(literal.as_str()),
            Self::LiteralFallback(literal, regex) => {
                lowered_target.contains(literal.as_str())
                    || regex.as_ref().is_some_and(|regex| regex.is_match(target))
            }
            Self::Regex(regex) => regex.as_ref().is_some_and(|regex| regex.is_match(target)),
            Self::Unmatchable => false,
        }
    }
}

#[allow(
    clippy::string_slice,
    reason = "positions come from the value's own length or search, so they are in range"
)]
fn compile(pattern: &str) -> Compiled {
    if pattern.len() > MAXIMUM_PATTERN_LENGTH {
        return Compiled::Unmatchable;
    }
    if pattern.get(..3).is_some_and(|prefix| prefix.eq_ignore_ascii_case("re:")) {
        let expression = pattern[3..].trim();
        if let Some(wildcard) = linear_wildcard(expression) {
            return Compiled::Wildcard(wildcard);
        }
        return Compiled::Regex(make_regex(expression));
    }
    if (pattern.contains('*') || pattern.contains('?')) && !is_legacy_regex_wildcard(pattern) {
        return match Wildcard::new(pattern) {
            Some(wildcard) => Compiled::Wildcard(wildcard),
            None => Compiled::Unmatchable,
        };
    }
    if is_regex_shaped(pattern) {
        if let Some(wildcard) = linear_wildcard(pattern) {
            return Compiled::Wildcard(wildcard);
        }
        return Compiled::LiteralFallback(pattern.to_lowercase(), make_regex(pattern));
    }
    Compiled::Literal(pattern.to_lowercase())
}

fn make_regex(expression: &str) -> Option<Regex> {
    if !regex_accepts(expression) {
        return None;
    }
    RegexBuilder::new(expression).case_insensitive(true).build().ok()
}

fn is_regex_shaped(pattern: &str) -> bool {
    pattern.as_bytes().iter().any(|&b| {
        matches!(b, b'\\' | b'^' | b'$' | b'+' | b'(' | b')' | b'[' | b']' | b'{' | b'}' | b'|')
    }) || pattern.contains(".*")
        || pattern.contains(".+")
}

/// A rule with `*` or `?` that is really classic's regex (`.*`, `.+`): it then
/// takes the regex path, not the glob.
fn is_legacy_regex_wildcard(pattern: &str) -> bool {
    let mut has_legacy_quantifier = false;
    let mut escaping = false;
    let mut previous_was_dot = false;
    for character in pattern.chars() {
        if escaping {
            escaping = false;
            previous_was_dot = false;
            continue;
        }
        if character == '\\' {
            escaping = true;
            previous_was_dot = false;
            continue;
        }
        if character == '?' {
            return false;
        }
        if character == '*' || character == '+' {
            if previous_was_dot {
                has_legacy_quantifier = true;
            } else if character == '*' {
                // A standalone star is a glob wildcard, even when a later
                // literal period forms the text `.*`.
                return false;
            }
        }
        previous_was_dot = character == '.';
    }
    has_legacy_quantifier
}

/// The small `.*`/`.+` regex subset as a bounded glob, so repeated wildcard
/// quantifiers stay linear; anything else stays on the regex path.
#[allow(
    clippy::indexing_slicing,
    reason = "positions come from the value's own length or search, so they are in range"
)]
fn linear_wildcard(expression: &str) -> Option<Wildcard> {
    let mut wildcard = String::new();
    let mut has_quantifier = false;
    let characters: Vec<char> = expression.chars().collect();
    let mut index = 0usize;
    while index < characters.len() {
        let character = characters[index];
        let next = characters.get(index.saturating_add(1)).copied();
        if character == '.' {
            match next {
                Some('*') => {
                    wildcard.push('*');
                    has_quantifier = true;
                    index = index.saturating_add(2);
                    continue;
                }
                Some('+') => {
                    // At least one character.
                    wildcard.push_str("?*");
                    has_quantifier = true;
                    index = index.saturating_add(2);
                    continue;
                }
                _ => {}
            }
            wildcard.push('?');
            index = index.saturating_add(1);
            continue;
        }
        if character == '\\' {
            let escaped = next?;
            // Letter and number escapes are classes, boundaries,
            // backreferences or code points: left to the regex.
            if escaped.is_alphabetic() || escaped.is_numeric() {
                return None;
            }
            push_wildcard_literal(escaped, &mut wildcard);
            index = index.saturating_add(2);
            continue;
        }
        if "^$()[]{}|+?*".contains(character) {
            return None;
        }
        push_wildcard_literal(character, &mut wildcard);
        index = index.saturating_add(1);
    }
    if !has_quantifier {
        return None;
    }
    Wildcard::new(&wildcard)
}

fn push_wildcard_literal(character: char, wildcard: &mut String) {
    if matches!(character, '\\' | '*' | '?') {
        wildcard.push('\\');
    }
    wildcard.push(character);
}

fn normalized_patterns<S: AsRef<str>>(values: &[S]) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut result = Vec::new();
    let mut total = 0usize;
    for value in values.iter().take(MAXIMUM_INPUT_VALUE_COUNT) {
        if total >= MAXIMUM_TOTAL_PATTERN_LENGTH {
            return result;
        }
        let raw = value.as_ref();
        let bounded: Cow<'_, str> = if raw.len() <= MAXIMUM_TOTAL_PATTERN_LENGTH {
            Cow::Borrowed(raw)
        } else {
            Cow::Owned(raw.chars().take(MAXIMUM_TOTAL_PATTERN_LENGTH).collect())
        };
        for token in bounded.split(is_newline) {
            let normalized = token.trim();
            if normalized.is_empty() || normalized.starts_with('#') {
                continue;
            }
            if seen.contains(normalized) {
                continue;
            }
            let length =
                if normalized.is_ascii() { normalized.len() } else { normalized.chars().count() };
            if result.len() >= MAXIMUM_PATTERN_COUNT
                || total.saturating_add(length) > MAXIMUM_TOTAL_PATTERN_LENGTH
            {
                return result;
            }
            let owned = normalized.to_owned();
            seen.insert(owned.clone());
            result.push(owned);
            total = total.saturating_add(length);
        }
    }
    result
}

/// Foundation's `CharacterSet.newlines`.
pub(crate) fn is_newline(c: char) -> bool {
    matches!(c, '\u{A}'..='\u{D}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Token {
    Star,
    One,
    Literal(char),
}

/// A `*`/`?` glob matched in linear time with no backtracking blowup. Every
/// glob has an implicit `*` at both ends (classic's substring behaviour).
#[derive(Debug, Clone)]
struct Wildcard {
    literal_anchor: Option<String>,
    tokens: Vec<Token>,
}

impl Wildcard {
    fn new(pattern: &str) -> Option<Self> {
        if pattern.len() > MAXIMUM_PATTERN_LENGTH {
            return None;
        }
        let mut tokens = vec![Token::Star];
        let mut escaping = false;
        let mut current = String::new();
        let mut longest = String::new();
        fn end_literal(current: &mut String, longest: &mut String) {
            if current.chars().count() > longest.chars().count() {
                *longest = std::mem::take(current);
            }
            current.clear();
        }
        fn push_literal(tokens: &mut Vec<Token>, current: &mut String, character: char) {
            for lowered in character.to_lowercase() {
                tokens.push(Token::Literal(lowered));
                current.push(lowered);
            }
        }
        for character in pattern.chars() {
            if escaping {
                push_literal(&mut tokens, &mut current, character);
                escaping = false;
                continue;
            }
            match character {
                '\\' => escaping = true,
                '*' => {
                    // Consecutive stars are one star.
                    if tokens.last() != Some(&Token::Star) {
                        tokens.push(Token::Star);
                    }
                    end_literal(&mut current, &mut longest);
                }
                '?' => {
                    tokens.push(Token::One);
                    end_literal(&mut current, &mut longest);
                }
                _ => push_literal(&mut tokens, &mut current, character),
            }
        }
        if escaping {
            tokens.push(Token::Literal('\\'));
            current.push('\\');
        }
        end_literal(&mut current, &mut longest);
        if tokens.last() != Some(&Token::Star) {
            tokens.push(Token::Star);
        }
        let literal_anchor = (longest.chars().count() >= 2).then_some(longest);
        Some(Self { literal_anchor, tokens })
    }

    fn matches(
        &self,
        normalized: &str,
        characters_slot: &mut Option<Vec<char>>,
        budget: &mut i64,
    ) -> bool {
        if let Some(anchor) = &self.literal_anchor
            && !normalized.contains(anchor.as_str())
        {
            return false;
        }
        if normalized.is_ascii() {
            return self.matches_ascii(normalized.as_bytes(), budget);
        }
        let characters = characters_slot.get_or_insert_with(|| normalized.chars().collect());
        self.matches_chars(characters, budget)
    }

    fn matches_ascii(&self, bytes: &[u8], budget: &mut i64) -> bool {
        let tokens = &self.tokens;
        let mut token = 0usize;
        let mut character = 0usize;
        let mut last_star: Option<usize> = None;
        let mut star_match = 0usize;
        while let Some(&byte) = bytes.get(character) {
            *budget = budget.saturating_sub(1);
            if *budget < 0 {
                return false;
            }
            if let Some(&tok) = tokens.get(token) {
                let matched = match tok {
                    Token::Star => false,
                    Token::One => true,
                    Token::Literal(literal) => literal == char::from(byte),
                };
                if matched {
                    token = token.saturating_add(1);
                    character = character.saturating_add(1);
                    continue;
                }
                if tok == Token::Star {
                    last_star = Some(token);
                    token = token.saturating_add(1);
                    star_match = character;
                    continue;
                }
            }
            if let Some(star) = last_star
                && star_match < bytes.len()
            {
                token = star.saturating_add(1);
                star_match = star_match.saturating_add(1);
                character = star_match;
                continue;
            }
            return false;
        }
        while tokens.get(token) == Some(&Token::Star) {
            token = token.saturating_add(1);
        }
        token == tokens.len()
    }

    fn matches_chars(&self, characters: &[char], budget: &mut i64) -> bool {
        let tokens = &self.tokens;
        let mut token = 0usize;
        let mut character = 0usize;
        let mut last_star: Option<usize> = None;
        let mut star_match = 0usize;
        while let Some(&ch) = characters.get(character) {
            *budget = budget.saturating_sub(1);
            if *budget < 0 {
                return false;
            }
            if let Some(&tok) = tokens.get(token) {
                let matched = match tok {
                    Token::Star => false,
                    Token::One => true,
                    Token::Literal(literal) => literal == ch,
                };
                if matched {
                    token = token.saturating_add(1);
                    character = character.saturating_add(1);
                    continue;
                }
                if tok == Token::Star {
                    last_star = Some(token);
                    token = token.saturating_add(1);
                    star_match = character;
                    continue;
                }
            }
            if let Some(star) = last_star
                && star_match < characters.len()
            {
                token = star.saturating_add(1);
                star_match = star_match.saturating_add(1);
                character = star_match;
                continue;
            }
            return false;
        }
        while tokens.get(token) == Some(&Token::Star) {
            token = token.saturating_add(1);
        }
        token == tokens.len()
    }
}

/// Whether `expression` has the bounded shape a synchronous URL decision
/// accepts (Swift `BrowserExternalURLRegexSafety.accepts`): no
/// backreferences, subroutine calls or `(?` forms, at most two quantifiers,
/// one of them variable-width, one alternation, no quantified group that
/// already holds a quantifier or alternation.
#[allow(
    clippy::indexing_slicing,
    reason = "positions come from the value's own length or search, so they are in range"
)]
pub fn regex_accepts(expression: &str) -> bool {
    if expression.is_empty() || expression.len() > MAXIMUM_EXPRESSION_LENGTH {
        return false;
    }
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Atom {
        None,
        Ordinary,
        Group,
        Quantified,
    }
    let characters: Vec<char> = expression.chars().collect();
    let mut group_has_quantifier: Vec<bool> = Vec::new();
    let mut group_has_alternation: Vec<bool> = Vec::new();
    let mut previous = Atom::None;
    let mut previous_group_complex = false;
    let mut escaping = false;
    let mut in_class = false;
    let mut quantifiers = 0usize;
    let mut variable_quantifiers = 0usize;
    let mut alternations = 0usize;
    let mut index = 0usize;
    while index < characters.len() {
        let character = characters[index];
        let next = index.saturating_add(1);
        if escaping {
            if character.is_numeric() || matches!(character, 'k' | 'K' | 'g' | 'G') {
                return false;
            }
            escaping = false;
            previous = Atom::Ordinary;
            previous_group_complex = false;
            index = next;
            continue;
        }
        if character == '\\' {
            escaping = true;
            index = next;
            continue;
        }
        if in_class {
            if character == ']' {
                in_class = false;
                previous = Atom::Ordinary;
                previous_group_complex = false;
            }
            index = next;
            continue;
        }
        match character {
            '[' => {
                in_class = true;
                previous = Atom::Ordinary;
                previous_group_complex = false;
            }
            '(' => {
                if characters.get(next) == Some(&'?') {
                    return false;
                }
                group_has_quantifier.push(false);
                group_has_alternation.push(false);
                previous = Atom::None;
                previous_group_complex = false;
            }
            ')' => {
                let (Some(has_quantifier), Some(has_alternation)) =
                    (group_has_quantifier.pop(), group_has_alternation.pop())
                else {
                    return false;
                };
                if let Some(last) = group_has_quantifier.last_mut() {
                    *last |= has_quantifier;
                }
                if let Some(last) = group_has_alternation.last_mut() {
                    *last |= has_alternation;
                }
                previous = Atom::Group;
                previous_group_complex = has_quantifier || has_alternation;
            }
            '|' => {
                alternations = alternations.saturating_add(1);
                if alternations > MAXIMUM_ALTERNATION_COUNT {
                    return false;
                }
                if let Some(last) = group_has_alternation.last_mut() {
                    *last = true;
                }
                previous = Atom::None;
                previous_group_complex = false;
            }
            '*' | '+' | '?' | '{' => {
                let mut end = next;
                let mut variable = character != '?';
                if character == '{' {
                    let Some((parsed_end, is_variable)) = quantifier_end(&characters, index) else {
                        return false;
                    };
                    end = parsed_end;
                    variable = is_variable;
                }
                if previous != Atom::Ordinary && previous != Atom::Group {
                    return false;
                }
                // A quantified group that already holds a quantifier or
                // alternation: the catastrophic-backtracking shape.
                if previous == Atom::Group && previous_group_complex {
                    return false;
                }
                quantifiers = quantifiers.saturating_add(1);
                if quantifiers > MAXIMUM_QUANTIFIER_COUNT {
                    return false;
                }
                if variable {
                    variable_quantifiers = variable_quantifiers.saturating_add(1);
                    if variable_quantifiers > MAXIMUM_VARIABLE_QUANTIFIER_COUNT {
                        return false;
                    }
                }
                if let Some(last) = group_has_quantifier.last_mut() {
                    *last = true;
                }
                previous = Atom::Quantified;
                previous_group_complex = false;
                index = end;
                continue;
            }
            '^' | '$' => {
                previous = Atom::None;
                previous_group_complex = false;
            }
            _ => {
                previous = Atom::Ordinary;
                previous_group_complex = false;
            }
        }
        index = next;
    }
    !escaping && !in_class && group_has_quantifier.is_empty()
}

/// The end of a `{n}`, `{n,}` or `{n,m}` quantifier starting at `start`, and
/// whether it is variable-width; `None` when it is not one.
#[allow(
    clippy::indexing_slicing,
    reason = "positions come from the value's own length or search, so they are in range"
)]
fn quantifier_end(characters: &[char], start: usize) -> Option<(usize, bool)> {
    let body_start = start.saturating_add(1);
    let close = characters[body_start..].iter().position(|&c| c == '}')?.saturating_add(body_start);
    let body: String = characters[body_start..close].iter().collect();
    let parts: Vec<&str> = body.split(',').collect();
    if parts.len() != 1 && parts.len() != 2 {
        return None;
    }
    let number = |text: &str| -> Option<u64> {
        if text.is_empty() || !text.chars().all(char::is_numeric) {
            return None;
        }
        // Swift's `Int(_:)` reads ASCII digits only.
        text.parse::<u64>().ok().filter(|n| *n <= MAXIMUM_REPEAT)
    };
    let lower = number(parts[0])?;
    let upper = match parts.get(1).copied() {
        None => Some(lower),
        Some("") => None,
        Some(text) => Some(number(text).filter(|upper| *upper >= lower)?),
    };
    Some((close.saturating_add(1), upper != Some(lower)))
}
