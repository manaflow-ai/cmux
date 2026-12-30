//! Token matching, match tiers, typo correction and match quality.

mod scan;

use crate::Entry;
use crate::text::{
    DELIMITER_FLAG, FoldedChars, FoldedText, LONGEST_INFLECTION, MINIMUM_STEM, Query, bonus_val,
    has_prefix, is_lu, js_trim, mask_bit, substring_start_bytes, whole_key,
};
use scan::{
    chars_to_ascii, has_substring, is_transposition_3, keyword_level, near_a_word_start,
    push_matched_positions, stem_bytes, stem_chars, substring_start_chars, token_level,
    token_score, token_score_bytes, within_one_edit_of_word,
};
use smallvec::SmallVec;

pub(crate) const TITLE_WEIGHT: i64 = 100;
const KEYWORD_WEIGHT: i64 = 80;
const SUBTITLE_WEIGHT: i64 = 65;
const ACCESSORY_WEIGHT: i64 = 50;

/// Match classes, best first (plans/cmux-next/palette-ranking.md section 5). A row's class
/// decides its order before any quality, usage or bias.
pub(crate) mod match_tier {
    /// The query is one of the row's handles (`a612`, or its digits `612`).
    pub const HANDLE: i64 = 13;
    /// The whole title is the query.
    pub const WHOLE_TITLE: i64 = 12;
    /// A scope row whose keyword is the whole query.
    pub const SCOPE_KEYWORD: i64 = 11;
    /// The title starts with the query, in whole words.
    pub const TITLE_PREFIX: i64 = 10;
    /// Every token is a whole title word.
    pub const WHOLE_WORDS: i64 = 9;
    /// The title starts with the query, the last word cut.
    pub const TITLE_PARTIAL_PREFIX: i64 = 8;
    /// Every token starts a title word.
    pub const TITLE_WORDS: i64 = 7;
    /// The query is the start of the title's word initials.
    pub const ACRONYM: i64 = 6;
    /// Every token is a title substring, or starts a keyword word.
    pub const SUBSTRING: i64 = 4;
    /// Every token is one edit from a title word, or matches strictly.
    pub const TYPO: i64 = 3;
    /// Every token matches in order from a title word start, or is a keyword, subtitle or
    /// accessory substring.
    pub const FUZZY: i64 = 2;
}

/// Points per tier: above the largest quality, usage and bias sum.
pub(crate) const TIER_SCALE: i64 = 1_000;
pub(crate) const MAXIMUM_QUALITY: i64 = 880;
/// A demoted row (a setting) drops this many tier units.
pub(crate) const DEMOTION: i64 = 3;

pub(crate) struct Field {
    pub text: FoldedText,
    pub weight: i64,
    /// The title field's [`whole_key`], prepared once so a keystroke compares without allocating
    /// (empty for the other fields).
    pub whole: String,
}

/// Whether the row's whole title is the query, ignoring case, surrounding space and a trailing
/// ellipsis.
pub(crate) fn title_is(fields: &[Field], query: &Query) -> bool {
    !query.whole.is_empty() && fields.first().is_some_and(|title| title.whole == query.whole)
}

pub(crate) fn fields_for(entry: &Entry) -> Vec<Field> {
    let mut fields = vec![Field {
        text: FoldedText::new(&entry.title),
        weight: TITLE_WEIGHT,
        whole: whole_key(&entry.title),
    }];
    if let Some(first) = entry.keywords.first() {
        let text = if entry.keywords.len() == 1 {
            FoldedText::new(first)
        } else {
            FoldedText::new(&entry.keywords.join(" "))
        };
        fields.push(Field { text, weight: KEYWORD_WEIGHT, whole: String::new() });
    }
    if let Some(subtitle) = entry.subtitle.as_deref().filter(|text| !text.is_empty()) {
        fields.push(Field {
            text: FoldedText::new(subtitle),
            weight: SUBTITLE_WEIGHT,
            whole: String::new(),
        });
    }
    if let Some(accessory) = entry.accessory.as_deref().filter(|text| !text.is_empty()) {
        fields.push(Field {
            text: FoldedText::new(accessory),
            weight: ACCESSORY_WEIGHT,
            whole: String::new(),
        });
    }
    fields
}

fn phrase_bonus(query: &Query, text: &FoldedText) -> i64 {
    if query.phrase.is_empty() || query.phrase.len() > text.len() {
        return 0;
    }
    if text.has_phrase_prefix(query) {
        return if query.phrase.len() == text.len() { 220 } else { 90 };
    }
    if query.joined.len() >= 2 && text.initials_has_prefix(query) {
        return 70;
    }
    if query.phrase.len() >= 2
        && query.token_masks.first().is_some_and(|m| text.word_start_mask & m.first == m.first)
    {
        let hit = match (&text.folded, query.ascii.as_deref()) {
            (FoldedChars::Ascii(bytes), Some(aq)) => {
                substring_start_bytes(&aq.phrase, bytes, &text.bonus, true).is_some()
            }
            (FoldedChars::Ascii(_), None) => false,
            (FoldedChars::Unicode(chars), _) => {
                substring_start_chars(&query.phrase, chars, &text.bonus, true).is_some()
            }
        };
        if hit {
            return 30;
        }
    }
    0
}

/// The tier one token reaches through its best field, reusing the title's already-computed level;
/// -1 when no field matches.
fn token_tier(
    token: &[char],
    token_bytes: Option<&[u8]>,
    token_mask: u64,
    first_mask: u64,
    fields: &[Field],
    title_level: u8,
) -> i64 {
    let mut best = if title_level >= 2 {
        return match_tier::SUBSTRING;
    } else if title_level == 1 {
        match_tier::FUZZY
    } else {
        -1
    };
    for field in fields.get(1..).unwrap_or_default() {
        if field.weight == KEYWORD_WEIGHT {
            match keyword_level(token, token_bytes, token_mask, first_mask, &field.text) {
                3 => return match_tier::SUBSTRING,
                2 => best = best.max(match_tier::FUZZY),
                _ => {}
            }
        } else if best < match_tier::FUZZY
            && has_substring(token, token_bytes, token_mask, &field.text)
        {
            best = match_tier::FUZZY;
        }
    }
    best
}

#[inline]
fn cached_title_level(
    idx: usize,
    query: &Query,
    title: &FoldedText,
    title_levels: &mut [u8; 8],
) -> u8 {
    if let Some(&cached) = title_levels.get(idx)
        && cached != u8::MAX
    {
        return cached;
    }
    let Some(token) = query.tokens.get(idx) else {
        return 0;
    };
    let token_bytes = query.ascii.as_deref().and_then(|aq| aq.token(idx));
    let masks = query.token_masks.get(idx).copied().unwrap_or_default();
    let level = token_level(token, token_bytes, masks.mask, masks.first, title);
    if let Some(slot) = title_levels.get_mut(idx) {
        *slot = level;
    }
    level
}

/// The query with each mistyped token replaced by the title word it is one edit from.
fn typo_correction(query: &Query, title: &FoldedText, title_levels: &mut [u8; 8]) -> Option<Query> {
    for (token, masks) in query.tokens.iter().zip(&query.token_masks) {
        let missing = (masks.mask & !title.mask).count_ones();
        if token.len() <= 3 {
            if missing > 0 {
                return None;
            }
        } else if missing > 1 {
            return None;
        }
    }
    match (&title.folded, query.ascii.as_deref()) {
        (FoldedChars::Ascii(bytes), Some(aq)) => {
            let mut typos = 0usize;
            let mut corrected: SmallVec<[&[u8]; 8]> = SmallVec::new();
            for token_index in 0..query.tokens.len() {
                let token = aq.token(token_index)?;
                if cached_title_level(token_index, query, title, title_levels) >= 2 {
                    corrected.push(token);
                    continue;
                }
                if token.len() < 3 {
                    return None;
                }
                let close = if token.len() == 3 {
                    title.ascii_words(bytes).find(|w| w.len() >= 3 && is_transposition_3(token, w))
                } else {
                    title.ascii_words(bytes).find(|w| within_one_edit_of_word(token, w))
                }?;
                corrected.push(close);
                typos = typos.saturating_add(1);
            }
            (typos > 0).then(|| Query::from_folded_ascii(&corrected))
        }
        (FoldedChars::Ascii(bytes), None) => {
            let mut typos = 0usize;
            let mut corrected: SmallVec<[SmallVec<[char; 16]>; 8]> = SmallVec::new();
            for (token_index, token) in query.tokens.iter().enumerate() {
                if cached_title_level(token_index, query, title, title_levels) >= 2 {
                    corrected.push(SmallVec::from_slice(token));
                    continue;
                }
                if token.len() < 3 {
                    return None;
                }
                let mut found: Option<SmallVec<[char; 16]>> = None;
                for word in title.ascii_words(bytes) {
                    let word_chars: SmallVec<[char; 32]> =
                        word.iter().map(|&b| char::from(b)).collect();
                    let ok = if token.len() == 3 {
                        word_chars.len() >= 3 && is_transposition_3(token, &word_chars)
                    } else {
                        within_one_edit_of_word(token, &word_chars)
                    };
                    if ok {
                        found = Some(SmallVec::from_slice(&word_chars));
                        break;
                    }
                }
                corrected.push(found?);
                typos = typos.saturating_add(1);
            }
            if typos == 0 {
                return None;
            }
            let refs: SmallVec<[&[char]; 8]> = corrected.iter().map(SmallVec::as_slice).collect();
            Some(Query::from_folded_tokens(&refs))
        }
        (FoldedChars::Unicode(chars), _) => {
            let mut typos = 0usize;
            let mut corrected: SmallVec<[&[char]; 8]> = SmallVec::new();
            for (token_index, token) in query.tokens.iter().enumerate() {
                if cached_title_level(token_index, query, title, title_levels) >= 2 {
                    corrected.push(token.as_slice());
                    continue;
                }
                if token.len() < 3 {
                    return None;
                }
                let close = if token.len() == 3 {
                    title
                        .unicode_words(chars)
                        .find(|w| w.len() >= 3 && is_transposition_3(token, w))
                } else {
                    title.unicode_words(chars).find(|w| within_one_edit_of_word(token, w))
                }?;
                corrected.push(close);
                typos = typos.saturating_add(1);
            }
            (typos > 0).then(|| Query::from_folded_tokens(&corrected))
        }
    }
}

#[inline]
fn head_starts_a_word(
    token: &[char],
    token_bytes: Option<&[u8]>,
    head_mask: u64,
    first_mask: u64,
    title: &FoldedText,
) -> bool {
    if title.mask & head_mask != head_mask || title.initials_mask & first_mask != first_mask {
        return false;
    }
    match &title.folded {
        FoldedChars::Ascii(bytes) => {
            if let Some(tb) = token_bytes {
                let head = tb.get(..MINIMUM_STEM).unwrap_or(tb);
                let first_ok = head.first().is_some_and(|&f| {
                    f.is_ascii_lowercase() || f.is_ascii_digit() || title.initials_contains_byte(f)
                });
                return first_ok
                    && substring_start_bytes(head, bytes, &title.bonus, true).is_some();
            }
            let Some(buf) = chars_to_ascii(token.get(..MINIMUM_STEM).unwrap_or(token)) else {
                return false;
            };
            buf.first().is_some_and(|&f| title.initials_contains_byte(f))
                && substring_start_bytes(&buf, bytes, &title.bonus, true).is_some()
        }
        FoldedChars::Unicode(chars) => {
            let head = token.get(..MINIMUM_STEM).unwrap_or(token);
            head.first().is_some_and(|&f| title.initials_contains_char(f))
                && substring_start_chars(head, chars, &title.bonus, true).is_some()
        }
    }
}

/// Whether a stem match of `query` is possible for this row.
pub(crate) fn may_stem_match(query: &Query, fields: &[Field]) -> bool {
    let Some(title) = fields.first().map(|field| &field.text) else { return false };
    query.tokens.iter().enumerate().all(|(idx, token)| {
        let masks = query.token_masks.get(idx).copied().unwrap_or_default();
        let token_bytes = query.ascii.as_deref().and_then(|aq| aq.token(idx));
        let stem_len = token.len().saturating_sub(LONGEST_INFLECTION);
        let stem = token.get(..stem_len).unwrap_or_default();
        let stem_bytes = token_bytes.and_then(|tb| tb.get(..stem_len));
        head_starts_a_word(token, token_bytes, masks.head, masks.first, title)
            && (stem.is_empty() || has_substring(stem, stem_bytes, masks.stem, title))
    })
}

/// Whether a typo match of `query` is possible for this row.
pub(crate) fn may_typo_match(query: &Query, fields: &[Field]) -> bool {
    let Some(title) = fields.first().map(|field| &field.text) else { return false };
    query.tokens.iter().enumerate().all(|(idx, token)| {
        let masks = query.token_masks.get(idx).copied().unwrap_or_default();
        if (masks.mask & !title.mask).count_ones() > 1 {
            return false;
        }
        let token_bytes = query.ascii.as_deref().and_then(|aq| aq.token(idx));
        if has_substring(token, token_bytes, masks.mask, title) {
            return true;
        }
        match (&title.folded, token_bytes) {
            (FoldedChars::Ascii(bytes), Some(tb)) => {
                title.ascii_words(bytes).any(|word| near_a_word_start(tb, word))
            }
            (FoldedChars::Ascii(bytes), None) => {
                if let Some(buf) = chars_to_ascii(token) {
                    title.ascii_words(bytes).any(|word| near_a_word_start(&buf, word))
                } else {
                    title.ascii_words(bytes).any(|word| {
                        let word_chars: SmallVec<[char; 32]> =
                            word.iter().map(|&b| char::from(b)).collect();
                        near_a_word_start(token, &word_chars)
                    })
                }
            }
            (FoldedChars::Unicode(chars), _) => {
                title.unicode_words(chars).any(|word| near_a_word_start(token, word))
            }
        }
    })
}

/// The query with each token that starts no title word replaced by the title word it shares a
/// stem with ("screen share" reads "screen sharing" for the title "Screen Sharing").
fn stem_correction(query: &Query, title: &FoldedText, title_levels: &mut [u8; 8]) -> Option<Query> {
    if !query
        .token_masks
        .iter()
        .all(|m| title.mask & m.head == m.head && title.initials_mask & m.first == m.first)
    {
        return None;
    }
    match (&title.folded, query.ascii.as_deref()) {
        (FoldedChars::Ascii(bytes), Some(aq)) => {
            let mut stemmed = false;
            let mut corrected: SmallVec<[&[u8]; 8]> = SmallVec::new();
            for (idx, token) in query.tokens.iter().enumerate() {
                let tb = aq.token(idx)?;
                let masks = query.token_masks.get(idx).copied().unwrap_or_default();
                if !head_starts_a_word(token, Some(tb), masks.head, masks.first, title) {
                    return None;
                }
                if cached_title_level(idx, query, title, title_levels) == 3 {
                    corrected.push(tb);
                    continue;
                }
                if tb.len() < MINIMUM_STEM {
                    return None;
                }
                let want = stem_bytes(tb);
                let word = title.ascii_words(bytes).find(|w| stem_bytes(w) == want)?;
                corrected.push(word);
                stemmed = true;
            }
            stemmed.then(|| Query::from_folded_ascii(&corrected))
        }
        (FoldedChars::Ascii(_), None) => None,
        (FoldedChars::Unicode(chars), _) => {
            let mut stemmed = false;
            let mut corrected: SmallVec<[&[char]; 8]> = SmallVec::new();
            for (idx, token) in query.tokens.iter().enumerate() {
                let masks = query.token_masks.get(idx).copied().unwrap_or_default();
                if !head_starts_a_word(token, None, masks.head, masks.first, title) {
                    return None;
                }
                if cached_title_level(idx, query, title, title_levels) == 3 {
                    corrected.push(token.as_slice());
                    continue;
                }
                if token.len() < MINIMUM_STEM {
                    return None;
                }
                let want = stem_chars(token);
                let word = title.unicode_words(chars).find(|w| stem_chars(w) == want)?;
                corrected.push(word);
                stemmed = true;
            }
            stemmed.then(|| Query::from_folded_tokens(&corrected))
        }
    }
}

fn stem_match(
    entry: &Entry,
    query: &Query,
    fields: &[Field],
    title_levels: &mut [u8; 8],
) -> Option<Query> {
    let corrected = stem_correction(query, &fields.first()?.text, title_levels)?;
    let tier = text_tier(entry, &corrected, fields, false, false)?.tier;
    (tier >= match_tier::TITLE_WORDS).then_some(corrected)
}

fn is_whole_word(token: &[char], token_bytes: Option<&[u8]>, text: &FoldedText) -> bool {
    match &text.folded {
        FoldedChars::Ascii(bytes) => {
            if let Some(tb) = token_bytes {
                return text.ascii_words(bytes).any(|word| word == tb);
            }
            chars_to_ascii(token)
                .is_some_and(|buf| text.ascii_words(bytes).any(|word| word == buf.as_slice()))
        }
        FoldedChars::Unicode(chars) => text.unicode_words(chars).any(|word| word == token),
    }
}

#[inline]
fn ends_at_word_boundary(query: &Query, text: &FoldedText) -> bool {
    match text.bonus.get(query.phrase.len()) {
        None => true,
        Some(&b) => (b & DELIMITER_FLAG != 0) || bonus_val(b) >= 7,
    }
}

/// A one-word query that names the action id: the whole id, or a start of it written like an id.
fn action_id_tier(id: Option<&[char]>, query: &Query) -> Option<i64> {
    let id = id?;
    if query.tokens.len() != 1 || query.joined.len() < 4 || !has_prefix(id, &query.joined) {
        return None;
    }
    if id.len() == query.joined.len() {
        return Some(match_tier::TITLE_PREFIX);
    }
    let raw = js_trim(&query.raw);
    (raw.contains('.') || raw.chars().any(is_lu)).then_some(match_tier::SUBSTRING)
}

/// A tier and the query its quality is measured with (a typo row: the corrected one).
pub(crate) struct TierMatch<'q> {
    pub tier: i64,
    pub query: QueryRef<'q>,
}

/// The original query or an owned corrected one.
pub(crate) enum QueryRef<'q> {
    Original(&'q Query),
    Corrected(Box<Query>),
}

impl QueryRef<'_> {
    pub(crate) fn get(&self) -> &Query {
        match self {
            QueryRef::Original(query) => query,
            QueryRef::Corrected(query) => query,
        }
    }
}

fn text_tier<'q>(
    entry: &Entry,
    query: &'q Query,
    fields: &[Field],
    allows_typo: bool,
    allows_stem: bool,
) -> Option<TierMatch<'q>> {
    let title = &fields.first()?.text;
    let tiered = |tier: i64| Some(TierMatch { tier, query: QueryRef::Original(query) });
    let title_has_letters = title.mask & query.mask == query.mask;
    if title_has_letters && title_is(fields, query) {
        return tiered(match_tier::WHOLE_TITLE);
    }
    if entry.enters_scope == Some(true)
        && !query.whole.is_empty()
        && entry.keywords.iter().any(|keyword| whole_key(keyword) == query.whole)
    {
        return tiered(match_tier::SCOPE_KEYWORD);
    }
    let mut title_levels = [u8::MAX; 8];
    if title_has_letters {
        let phrase_prefix = title.has_phrase_prefix(query);
        if phrase_prefix && ends_at_word_boundary(query, title) {
            return tiered(match_tier::TITLE_PREFIX);
        }
        if query.tokens.iter().enumerate().all(|(idx, token)| {
            let tb = query.ascii.as_deref().and_then(|aq| aq.token(idx));
            is_whole_word(token, tb, title)
        }) {
            return tiered(match_tier::WHOLE_WORDS);
        }
        if phrase_prefix {
            return tiered(match_tier::TITLE_PARTIAL_PREFIX);
        }
        if (0..query.tokens.len())
            .all(|idx| cached_title_level(idx, query, title, &mut title_levels) == 3)
        {
            return tiered(match_tier::TITLE_WORDS);
        }
    }
    // Every token starts a title word once inflections are cut ("share" for "Sharing").
    if allows_stem && let Some(corrected) = stem_match(entry, query, fields, &mut title_levels) {
        return Some(TierMatch {
            tier: match_tier::TITLE_WORDS,
            query: QueryRef::Corrected(Box::new(corrected)),
        });
    }
    if query.tokens.len() == 1 && query.joined.len() >= 2 && title.initials_has_prefix(query) {
        return tiered(match_tier::ACRONYM);
    }
    let mut reached_tier = match_tier::SUBSTRING;
    for (idx, token) in query.tokens.iter().enumerate() {
        let masks = query.token_masks.get(idx).copied().unwrap_or_default();
        let token_bytes = query.ascii.as_deref().and_then(|aq| aq.token(idx));
        let title_level = cached_title_level(idx, query, title, &mut title_levels);
        let reached = token_tier(token, token_bytes, masks.mask, masks.first, fields, title_level);
        if reached < 0 {
            reached_tier = -1;
            break;
        }
        reached_tier = reached_tier.min(reached);
    }
    if allows_typo
        && reached_tier < match_tier::TYPO
        && let Some(corrected) = typo_correction(query, title, &mut title_levels)
    {
        return Some(TierMatch {
            tier: match_tier::TYPO,
            query: QueryRef::Corrected(Box::new(corrected)),
        });
    }
    if reached_tier < 0 { None } else { tiered(reached_tier) }
}

/// The row's tier: its text, or its action id when that is better; a demoted row 3 units lower.
pub(crate) fn entry_tier<'q>(
    entry: &Entry,
    id: Option<&[char]>,
    query: &'q Query,
    fields: &[Field],
    allows_typo: bool,
) -> Option<TierMatch<'q>> {
    let mut found = text_tier(entry, query, fields, allows_typo, true);
    if let Some(by_id) = action_id_tier(id, query)
        && found.as_ref().is_none_or(|current| by_id > current.tier)
    {
        found = Some(TierMatch { tier: by_id, query: QueryRef::Original(query) });
    }
    if entry.demoted == Some(true)
        && let Some(current) = found.as_mut()
    {
        current.tier = current.tier.saturating_sub(DEMOTION);
    }
    found
}

pub(crate) fn highlights_for(query: &Query, title: &FoldedText) -> Vec<usize> {
    let mut positions: SmallVec<[usize; 32]> = SmallVec::new();
    match (&title.folded, query.ascii.as_deref()) {
        (FoldedChars::Ascii(bytes), Some(aq)) => {
            if let Some(phrase_start) =
                substring_start_bytes(&aq.phrase, bytes, &title.bonus, false)
            {
                return bytes
                    .get(phrase_start..phrase_start.saturating_add(aq.phrase.len()))
                    .into_iter()
                    .flatten()
                    .enumerate()
                    .filter_map(|(offset, &b)| {
                        (b != b' ').then_some(phrase_start.saturating_add(offset))
                    })
                    .collect();
            }
            for (idx, token) in query.tokens.iter().enumerate() {
                let Some(tb) = aq.token(idx) else { continue };
                let first_mask = query
                    .token_masks
                    .get(idx)
                    .map(|m| m.first)
                    .unwrap_or_else(|| token.first().map_or(0, |&c| mask_bit(c)));
                if let Some(found) = token_score_bytes(tb, first_mask, title, bytes) {
                    push_matched_positions(bytes, tb, found, &mut positions);
                }
            }
        }
        (FoldedChars::Ascii(bytes), None) => {
            for (idx, token) in query.tokens.iter().enumerate() {
                let Some(tb) = chars_to_ascii(token) else { continue };
                let first_mask = query
                    .token_masks
                    .get(idx)
                    .map(|m| m.first)
                    .unwrap_or_else(|| token.first().map_or(0, |&c| mask_bit(c)));
                if let Some(found) = token_score_bytes(&tb, first_mask, title, bytes) {
                    push_matched_positions(bytes, &tb, found, &mut positions);
                }
            }
        }
        (FoldedChars::Unicode(chars), _) => {
            if let Some(phrase_start) =
                substring_start_chars(&query.phrase, chars, &title.bonus, false)
            {
                return chars
                    .get(phrase_start..phrase_start.saturating_add(query.phrase.len()))
                    .into_iter()
                    .flatten()
                    .enumerate()
                    .filter_map(|(offset, &ch)| {
                        (ch != ' ').then_some(phrase_start.saturating_add(offset))
                    })
                    .collect();
            }
            for (idx, token) in query.tokens.iter().enumerate() {
                let first_mask = query
                    .token_masks
                    .get(idx)
                    .map(|m| m.first)
                    .unwrap_or_else(|| token.first().map_or(0, |&c| mask_bit(c)));
                if let Some(found) = token_score(token, None, first_mask, title) {
                    push_matched_positions(chars, token, found, &mut positions);
                }
            }
        }
    }
    positions.sort_unstable();
    positions.dedup();
    positions.into_vec()
}

/// The match quality inside a tier.
pub(crate) fn match_quality(query: &Query, fields: &[Field]) -> i64 {
    let mut total = 0i64;
    for (idx, token) in query.tokens.iter().enumerate() {
        let masks = query.token_masks.get(idx).copied().unwrap_or_default();
        let token_bytes = query.ascii.as_deref().and_then(|aq| aq.token(idx));
        let mut best = 0;
        for field in fields {
            if field.text.mask & masks.mask != masks.mask {
                continue;
            }
            if let Some(found) = token_score(token, token_bytes, masks.first, &field.text) {
                best = best.max(found.score.saturating_mul(field.weight) / 100);
            }
        }
        total = total.saturating_add(best);
    }
    let mut bonus = 0i64;
    for field in fields {
        if field.text.mask & query.mask == query.mask {
            bonus = bonus.max(phrase_bonus(query, &field.text).saturating_mul(field.weight) / 100);
        }
    }
    let Some(title) = fields.first().map(|field| &field.text) else {
        return 0;
    };
    let initials_bonus = if query.joined.len() >= 2
        && title.initials_len() == query.joined.len()
        && title.initials_has_prefix(query)
    {
        40
    } else {
        0
    };
    let quality = total
        .saturating_add(bonus)
        .saturating_add(initials_bonus)
        .saturating_sub(i64::try_from(title.len() / 6).unwrap_or(i64::MAX));
    quality.clamp(0, MAXIMUM_QUALITY)
}
