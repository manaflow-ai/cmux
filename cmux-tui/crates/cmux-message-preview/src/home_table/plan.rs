//! Chief plan-card extraction, GitHub PR link parsing, and proportional column widths for
//! [`super`].

use std::borrow::Cow;

use unicode_segmentation::UnicodeSegmentation;

use super::{
    MIN_COLUMN, PlanCell, Table, cell, cell_for_plan, count_space_words, graphemes,
    is_ascii_single_graphemes, is_ws, split_graphemes, trim_ws,
};

/// A plan row's state as the table's own words give it (Swift `ChiefPlanStep.State`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WrittenState {
    Working,
    NeedsInput,
    WaitingOnCi,
    CiFailed,
    InReview,
    Landed,
    Done,
}

impl WrittenState {
    /// Swift's raw value.
    pub fn name(self) -> &'static str {
        match self {
            Self::Working => "working",
            Self::NeedsInput => "needsInput",
            Self::WaitingOnCi => "waitingOnCI",
            Self::CiFailed => "ciFailed",
            Self::InReview => "inReview",
            Self::Landed => "landed",
            Self::Done => "done",
        }
    }
}

/// One step of a plan card.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlanRow {
    /// The row's short key column (`1 + 2`, `PR 3`), when it has one.
    pub key: Option<String>,
    pub title: String,
    /// The subagent id (`a12`), lowercased.
    pub owner: Option<String>,
    /// The owner cell after its id (`new; workspace "a12 · Nightly train"`).
    pub owner_note: Option<String>,
    /// GitHub pull request links in the row, in order, without repeats.
    pub pull_requests: Vec<String>,
    /// The state the table's status column gives.
    pub written: Option<WrittenState>,
}

/// Header words that name the owner column.
pub const OWNER_HEADERS: [&str; 9] =
    ["who", "owner", "owners", "agent", "subagent", "lane", "assignee", "assigned", "assigned to"];
/// Header words that name the status column.
pub const STATUS_HEADERS: [&str; 4] = ["status", "state", "where", "progress"];

/// Zero-alloc check whether a table header cell matches one of the lowercase
/// ASCII `candidates` (no candidate contains `'k'`, so ASCII case-insensitive
/// equality matches Unicode `.to_lowercase()` identically).
#[inline]
fn header_matches(raw: &str, candidates: &[&str]) -> bool {
    if is_ascii_single_graphemes(raw)
        && !raw.bytes().any(|b| matches!(b, b'*' | b'_' | b'`' | b'!' | b'['))
    {
        let trimmed = raw.trim_matches([' ', '\t']);
        return candidates.iter().any(|&h| trimmed.eq_ignore_ascii_case(h));
    }
    let parsed = cell(raw);
    let trimmed = trim_ws(&parsed.text);
    candidates.iter().any(|&h| trimmed.eq_ignore_ascii_case(h))
}

/// `table` as the Chief's plan card, or `None` when it is not an assignment list: it needs a
/// column whose header names an owner (Who, Owner, Agent, Lane), and at least half its rows must
/// name a subagent (Swift `HomePlanCard.init?(_:)`).
pub fn plan_card(table: &Table) -> Option<Vec<PlanRow>> {
    let columns = table.columns();
    if columns < 2 {
        return None;
    }
    let owner_column = table.header.iter().position(|h| header_matches(h, &OWNER_HEADERS))?;

    // Parse owner column once first so non-plan tables reject without parsing remaining columns.
    let mut owner_cells: Vec<Option<PlanCell>> = Vec::with_capacity(table.rows.len());
    let mut owned = 0usize;
    for r in &table.rows {
        let parsed = cell_for_plan(r.get(owner_column).map_or("", String::as_str));
        if owner_id(&parsed.text).is_some() {
            owned = owned.saturating_add(1);
        }
        owner_cells.push(Some(parsed));
    }
    if owned.saturating_mul(2) < table.rows.len() || owned == 0 {
        return None;
    }

    let status_column = table.header.iter().position(|h| header_matches(h, &STATUS_HEADERS));
    let has_other = (0..columns).any(|c| c != owner_column && Some(c) != status_column);
    if !has_other {
        return None;
    }

    // Parse each cell in the table once into one flat buffer (no per-row Vec allocs).
    let mut flat_cells: Vec<PlanCell> =
        Vec::with_capacity(table.rows.len().saturating_mul(columns));
    let mut col_words_stack = [0usize; 16];
    let mut col_words_heap = Vec::new();
    let col_words: &mut [usize] = if columns <= col_words_stack.len() {
        col_words_stack.get_mut(..columns).unwrap_or(&mut [])
    } else {
        col_words_heap.resize(columns, 0);
        &mut col_words_heap
    };
    for (row_idx, raw_row) in table.rows.iter().enumerate() {
        for c in 0..columns {
            let raw_cell = raw_row.get(c).map_or("", String::as_str);
            let parsed = if c == owner_column {
                owner_cells
                    .get_mut(row_idx)
                    .and_then(Option::take)
                    .unwrap_or_else(|| cell_for_plan(raw_cell))
            } else {
                cell_for_plan(raw_cell)
            };
            if c != owner_column
                && Some(c) != status_column
                && let Some(slot) = col_words.get_mut(c)
            {
                *slot = slot.saturating_add(count_space_words(&parsed.text));
            }
            flat_cells.push(parsed);
        }
    }

    // The title is the column with the most words (the first of equals); a short column before it is the key.
    let mut title_column = None;
    let mut most = 0usize;
    for (c, &n) in col_words.iter().enumerate() {
        if c == owner_column || Some(c) == status_column {
            continue;
        }
        if title_column.is_none() || n > most {
            title_column = Some(c);
            most = n;
        }
    }
    let title_column = title_column?;
    let max_key_words = table.rows.len().saturating_mul(3);
    let mut key_column = None;
    for (c, &n) in col_words.iter().enumerate() {
        if c == owner_column || Some(c) == status_column || c == title_column {
            continue;
        }
        if n <= max_key_words {
            key_column = Some(c);
            break;
        }
    }

    let rows = flat_cells
        .chunks_exact_mut(columns)
        .map(|parsed| {
            let owner_cell = parsed.get(owner_column).map_or("", |p| p.text.as_str());
            let owner = owner_id(owner_cell);
            let owner_note = owner.as_deref().and_then(|o| note(owner_cell, o));
            let written =
                status_column.and_then(|c| parsed.get(c)).and_then(|p| written_state(&p.text));
            let mut pull_requests: Vec<String> = Vec::new();
            for url in parsed.iter().flat_map(|p| &p.links) {
                if let Some(pr) = pull_request_url(url)
                    && !pull_requests.contains(&pr)
                {
                    pull_requests.push(pr);
                }
            }
            let key = key_column
                .and_then(|c| parsed.get_mut(c))
                .map(|p| std::mem::take(&mut p.text))
                .filter(|k| !k.is_empty());
            let title = parsed
                .get_mut(title_column)
                .map(|p| std::mem::take(&mut p.text))
                .unwrap_or_default();
            PlanRow { key, title, owner, owner_note, pull_requests, written }
        })
        .collect();
    Some(rows)
}

/// `a12` when `text` starts with a subagent id (`a12`, `A7, added …`), lowercased.
pub fn owner_id(text: &str) -> Option<String> {
    let trimmed = trim_ws(text);
    if is_ascii_single_graphemes(trimmed) {
        let bytes = trimmed.as_bytes();
        let first = *bytes.first()?;
        if first != b'a' && first != b'A' {
            return None;
        }
        let digit_len = bytes.get(1..)?.iter().take_while(|b| b.is_ascii_digit()).count();
        if digit_len == 0 || digit_len > 4 {
            return None;
        }
        let after_digits = 1usize.saturating_add(digit_len);
        if bytes.get(after_digits).is_some_and(u8::is_ascii_alphanumeric) {
            return None;
        }
        let mut out = String::with_capacity(after_digits);
        out.push('a');
        out.push_str(trimmed.get(1..after_digits)?);
        return Some(out);
    }
    let g = graphemes(trimmed);
    let ["a" | "A", suffix @ ..] = g.as_slice() else {
        return None;
    };
    let digits: Vec<&str> =
        suffix.iter().take_while(|d| matches!(d.as_bytes(), [b'0'..=b'9'])).copied().collect();
    if digits.is_empty() || digits.len() > 4 {
        return None;
    }
    if let Some(after) = suffix.get(digits.len()).and_then(|a| a.chars().next())
        && (after.is_alphabetic() || after.is_numeric())
    {
        return None;
    }
    Some(format!("a{}", digits.concat()))
}

/// The owner cell after its id, without the separator or the parentheses around it:
/// `a12 (new; workspace …)` is `new; workspace …`; `None` when nothing follows.
pub fn note(cell: &str, owner: &str) -> Option<String> {
    let trimmed_cell = trim_ws(cell);
    if is_ascii_single_graphemes(trimmed_cell) && is_ascii_single_graphemes(owner) {
        let rest = trimmed_cell.get(owner.len()..).unwrap_or("");
        let mut s = rest.trim_matches(|c: char| matches!(c, ',' | ';' | ':' | '-' | ' ' | '\t'));
        if let Some(inner) = s.strip_prefix('(').and_then(|x| x.strip_suffix(')')) {
            s = inner.trim_matches([' ', '\t']);
        }
        return (!s.is_empty()).then(|| s.to_owned());
    }
    let owner_len = owner.graphemes(true).count();
    let rest: String = trimmed_cell.graphemes(true).skip(owner_len).collect();
    let mut note = rest.trim_matches(|c: char| ",;:-–—".contains(c) || is_ws(c)).to_owned();
    let g = graphemes(&note);
    if let ["(", inner @ .., ")"] = g.as_slice() {
        note = trim_ws(&inner.concat()).to_owned();
    }
    (!note.is_empty()).then_some(note)
}

/// Maps a single alphabetic word (ASCII case-insensitive) to its priority tier bit (0..7).
fn written_state_word_bit(word: &str) -> u8 {
    if word.eq_ignore_ascii_case("landed")
        || word.eq_ignore_ascii_case("merged")
        || word.eq_ignore_ascii_case("shipped")
    {
        1 << 0
    } else if word.eq_ignore_ascii_case("failed")
        || word.eq_ignore_ascii_case("failing")
        || word.eq_ignore_ascii_case("red")
        || word.eq_ignore_ascii_case("broken")
    {
        1 << 1
    } else if word.eq_ignore_ascii_case("ci") || word.eq_ignore_ascii_case("checks") {
        1 << 2
    } else if word.eq_ignore_ascii_case("review")
        || word.eq_ignore_ascii_case("reviewing")
        || word.eq_ignore_ascii_case("ready")
    {
        1 << 3
    } else if word.eq_ignore_ascii_case("waiting")
        || word.eq_ignore_ascii_case("blocked")
        || word.eq_ignore_ascii_case("needs")
    {
        1 << 4
    } else if word.eq_ignore_ascii_case("done")
        || word.eq_ignore_ascii_case("finished")
        || word.eq_ignore_ascii_case("complete")
    {
        1 << 5
    } else if word.eq_ignore_ascii_case("working")
        || word.eq_ignore_ascii_case("running")
        || word.eq_ignore_ascii_case("building")
        || word.eq_ignore_ascii_case("started")
    {
        1 << 6
    } else {
        0
    }
}

fn written_state_from_mask(mask: u8) -> Option<WrittenState> {
    if (mask & (1 << 0)) != 0 {
        Some(WrittenState::Landed)
    } else if (mask & (1 << 1)) != 0 {
        Some(WrittenState::CiFailed)
    } else if (mask & (1 << 2)) != 0 {
        Some(WrittenState::WaitingOnCi)
    } else if (mask & (1 << 3)) != 0 {
        Some(WrittenState::InReview)
    } else if (mask & (1 << 4)) != 0 {
        Some(WrittenState::NeedsInput)
    } else if (mask & (1 << 5)) != 0 {
        Some(WrittenState::Done)
    } else if (mask & (1 << 6)) != 0 {
        Some(WrittenState::Working)
    } else {
        None
    }
}

/// The state a status cell's words give, or `None`.
pub fn written_state(text: &str) -> Option<WrittenState> {
    if is_ascii_single_graphemes(text) {
        let mut mask = 0u8;
        for word in text.split(|c: char| !c.is_ascii_alphabetic()) {
            if !word.is_empty() {
                mask |= written_state_word_bit(word);
                if (mask & 1) != 0 {
                    return Some(WrittenState::Landed);
                }
            }
        }
        return written_state_from_mask(mask);
    }
    let lower = text.to_lowercase();
    let words = split_graphemes(&lower, |g| !g.chars().next().is_some_and(char::is_alphabetic));
    let mut mask = 0u8;
    for w in &words {
        mask |= written_state_word_bit(w);
    }
    written_state_from_mask(mask)
}

#[inline]
fn percent_decoded_cow(s: &str) -> Cow<'_, str> {
    let b = s.as_bytes();
    if !b.contains(&b'%') {
        return Cow::Borrowed(s);
    }
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0usize;
    while let Some(&current) = b.get(i) {
        if current == b'%'
            && let Some(byte) = s
                .get(i.saturating_add(1)..i.saturating_add(3))
                .and_then(|h| u8::from_str_radix(h, 16).ok())
        {
            out.push(byte);
            i = i.saturating_add(3);
            continue;
        }
        out.push(current);
        i = i.saturating_add(1);
    }
    Cow::Owned(String::from_utf8_lossy(&out).into_owned())
}

#[inline]
fn push_lowercased(out: &mut String, s: &str) {
    let bytes = s.as_bytes();
    if bytes.is_ascii() {
        let mut start = 0usize;
        for (idx, &b) in bytes.iter().enumerate() {
            if b.is_ascii_uppercase() {
                if let Some(chunk) = s.get(start..idx) {
                    out.push_str(chunk);
                }
                out.push(b.to_ascii_lowercase() as char);
                start = idx.saturating_add(1);
            }
        }
        if let Some(tail) = s.get(start..) {
            out.push_str(tail);
        }
    } else {
        for ch in s.chars() {
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
        }
    }
}

#[inline]
fn parse_pr_parts(link: &str) -> Option<(Cow<'_, str>, Cow<'_, str>, i64)> {
    let rest = link.strip_prefix("https://")?;
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let (authority, after) = rest.split_at_checked(end)?;
    let host = authority.rsplit('@').next().unwrap_or(authority);
    let host = match host.rsplit_once(':') {
        Some((hostname, port)) if port.bytes().all(|b| b.is_ascii_digit()) => hostname,
        _ => host,
    };
    if !host.eq_ignore_ascii_case("github.com") {
        return None;
    }
    let path = after.split(['?', '#']).next()?;
    let mut parts = path.split('/').filter(|p| !p.is_empty());
    let raw_owner = parts.next()?;
    let raw_repo = parts.next()?;
    let raw_pull = parts.next()?;
    if percent_decoded_cow(raw_pull).as_ref() != "pull" {
        return None;
    }
    let raw_num = parts.next()?;
    let number: i64 = percent_decoded_cow(raw_num).parse().ok()?;
    if number <= 0 {
        return None;
    }
    Some((percent_decoded_cow(raw_owner), percent_decoded_cow(raw_repo), number))
}

#[inline]
fn format_positive_i64(mut value: i64, buf: &mut [u8; 20]) -> &str {
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(value.wrapping_rem(10)).unwrap_or(0);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(digit);
        }
        value = value.wrapping_div(10);
        if value == 0 {
            break;
        }
    }
    buf.get(pos..).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or("0")
}

/// `owner/repo#N` for a GitHub pull request link (`https://github.com/OWNER/REPO/pull/N`, any
/// trailing path), lowercased; `None` for anything else (Swift `ChiefPlanPullRequest.key`).
pub fn pull_request_key(link: &str) -> Option<String> {
    let (owner, repo, number) = parse_pr_parts(link)?;
    let mut num_buf = [0u8; 20];
    let num_str = format_positive_i64(number, &mut num_buf);
    let mut out = String::with_capacity(
        owner.len().saturating_add(repo.len()).saturating_add(num_str.len()).saturating_add(2),
    );
    push_lowercased(&mut out, &owner);
    out.push('/');
    push_lowercased(&mut out, &repo);
    out.push('#');
    out.push_str(num_str);
    Some(out)
}

/// The canonical `https://github.com/owner/repo/pull/N` of a GitHub pull request link (Swift
/// `ChiefPlanPullRequest(link:)`'s `url`).
pub fn pull_request_url(link: &str) -> Option<String> {
    let (owner, repo, number) = parse_pr_parts(link)?;
    if owner.as_bytes().contains(&b'#') || repo.as_bytes().contains(&b'#') {
        return None;
    }
    let mut num_buf = [0u8; 20];
    let num_str = format_positive_i64(number, &mut num_buf);
    let mut out = String::with_capacity(
        "https://github.com/"
            .len()
            .saturating_add(owner.len())
            .saturating_add(1)
            .saturating_add(repo.len())
            .saturating_add("/pull/".len())
            .saturating_add(num_str.len()),
    );
    out.push_str("https://github.com/");
    push_lowercased(&mut out, &owner);
    out.push('/');
    push_lowercased(&mut out, &repo);
    out.push_str("/pull/");
    out.push_str(num_str);
    Some(out)
}

/// Column widths for a table card: each column gets its natural width (its widest cell) when they
/// all fit; otherwise narrow columns keep theirs and the wide ones share the rest in proportion to
/// their natural widths, never under [`MIN_COLUMN`] (Swift `HomeTableColumns.widths`).
pub fn column_widths(natural: &[f64], available: f64) -> Vec<f64> {
    if natural.is_empty() {
        return Vec::new();
    }
    let total: f64 = natural.iter().sum();
    if total <= available {
        return natural.to_vec();
    }
    // A fair share each; columns under it keep their natural width.
    let mut fixed_stack = [false; 16];
    let mut fixed_heap = Vec::new();
    let fixed: &mut [bool] = if natural.len() <= fixed_stack.len() {
        fixed_stack.get_mut(..natural.len()).unwrap_or(&mut [])
    } else {
        fixed_heap.resize(natural.len(), false);
        &mut fixed_heap
    };
    let mut room = available;
    let mut open = natural.len();
    while open > 0 {
        let share = room / open as f64;
        let mut fixed_any = false;
        for (&width, is_fixed) in natural.iter().zip(fixed.iter_mut()) {
            if !*is_fixed && width <= share {
                *is_fixed = true;
                room -= width;
                open = open.saturating_sub(1);
                fixed_any = true;
            }
        }
        if !fixed_any {
            break;
        }
    }
    let open_natural: f64 = natural
        .iter()
        .zip(fixed.iter())
        .filter(|&(_, &is_fixed)| !is_fixed)
        .map(|(&width, _)| width)
        .sum();
    let denom = open_natural.max(1.0);
    natural
        .iter()
        .zip(fixed.iter())
        .map(
            |(&width, &is_fixed)| {
                if is_fixed { width } else { MIN_COLUMN.max((room * width / denom).floor()) }
            },
        )
        .collect()
}
