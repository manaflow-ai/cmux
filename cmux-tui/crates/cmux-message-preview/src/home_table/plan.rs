//! Chief plan-card extraction, GitHub PR link parsing, and proportional column widths for
//! [`super`].

use unicode_segmentation::UnicodeSegmentation;

use super::{
    Cell, MIN_COLUMN, Table, cell, count_space_words, graphemes, is_ascii_single_graphemes, is_ws,
    split_graphemes, trim_ws,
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

/// `table` as the Chief's plan card, or `None` when it is not an assignment list: it needs a
/// column whose header names an owner (Who, Owner, Agent, Lane), and at least half its rows must
/// name a subagent (Swift `HomePlanCard.init?(_:)`).
pub fn plan_card(table: &Table) -> Option<Vec<PlanRow>> {
    let columns = table.columns();
    if columns < 2 {
        return None;
    }
    let headers: Vec<String> =
        table.header.iter().map(|h| trim_ws(&cell(h).text.to_lowercase()).to_owned()).collect();
    let owner_column = headers.iter().position(|h| OWNER_HEADERS.contains(&h.as_str()))?;

    // Parse owner column once first so non-plan tables reject without parsing remaining columns.
    let mut owner_cells: Vec<Option<Cell>> = Vec::with_capacity(table.rows.len());
    let mut owned = 0usize;
    for r in &table.rows {
        let parsed = cell(r.get(owner_column).map_or("", String::as_str));
        if owner_id(&parsed.text).is_some() {
            owned += 1;
        }
        owner_cells.push(Some(parsed));
    }
    if owned * 2 < table.rows.len() || owned == 0 {
        return None;
    }

    let status_column = headers.iter().position(|h| STATUS_HEADERS.contains(&h.as_str()));
    let others: Vec<usize> =
        (0..columns).filter(|&c| c != owner_column && Some(c) != status_column).collect();
    if others.is_empty() {
        return None;
    }

    // Parse each cell in the table once and reuse across word counting and row construction.
    let mut parsed_rows: Vec<Vec<Cell>> = Vec::with_capacity(table.rows.len());
    let mut col_words = vec![0usize; columns];
    for (row_idx, raw_row) in table.rows.iter().enumerate() {
        let mut parsed_row = Vec::with_capacity(raw_row.len());
        for (c, raw_cell) in raw_row.iter().enumerate() {
            let parsed = if c == owner_column {
                owner_cells
                    .get_mut(row_idx)
                    .and_then(Option::take)
                    .unwrap_or_else(|| cell(raw_cell))
            } else {
                cell(raw_cell)
            };
            if c != owner_column
                && Some(c) != status_column
                && let Some(slot) = col_words.get_mut(c)
            {
                *slot += count_space_words(&parsed.text);
            }
            parsed_row.push(parsed);
        }
        parsed_rows.push(parsed_row);
    }

    // The title is the column with the most words (the first of equals); a short column before it is the key.
    let counts: Vec<(usize, usize)> =
        others.iter().map(|&c| (c, col_words.get(c).copied().unwrap_or(0))).collect();
    let (&(mut title_column, mut most), rest) = counts.split_first()?;
    for &(c, n) in rest {
        if n > most {
            title_column = c;
            most = n;
        }
    }
    let key_column = counts
        .iter()
        .find(|&&(c, n)| c != title_column && n <= table.rows.len() * 3)
        .map(|&(c, _)| c);

    let rows = parsed_rows
        .into_iter()
        .map(|mut parsed| {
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
        if bytes.get(1 + digit_len).is_some_and(u8::is_ascii_alphanumeric) {
            return None;
        }
        let mut out = String::with_capacity(1 + digit_len);
        out.push('a');
        out.push_str(trimmed.get(1..1 + digit_len)?);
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
        let mut s = rest.trim_matches(|c: char| ",;:-".contains(c) || c == ' ' || c == '\t');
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

fn percent_decoded(s: &str) -> String {
    let b = s.as_bytes();
    if !b.contains(&b'%') {
        return s.to_owned();
    }
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while let Some(&current) = b.get(i) {
        if current == b'%'
            && let Some(byte) = s.get(i + 1..i + 3).and_then(|h| u8::from_str_radix(h, 16).ok())
        {
            out.push(byte);
            i += 3;
            continue;
        }
        out.push(current);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// `owner/repo#N` for a GitHub pull request link (`https://github.com/OWNER/REPO/pull/N`, any
/// trailing path), lowercased; `None` for anything else (Swift `ChiefPlanPullRequest.key`).
pub fn pull_request_key(link: &str) -> Option<String> {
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
    let mut parts = path.split('/').filter(|p| !p.is_empty()).map(percent_decoded);
    let owner = parts.next()?;
    let repo = parts.next()?;
    if parts.next()?.as_str() != "pull" {
        return None;
    }
    let number: i64 = parts.next()?.parse().ok()?;
    if number <= 0 {
        return None;
    }
    Some(format!("{}/{}#{number}", owner.to_lowercase(), repo.to_lowercase()))
}

/// The canonical `https://github.com/owner/repo/pull/N` of a GitHub pull request link (Swift
/// `ChiefPlanPullRequest(link:)`'s `url`).
pub fn pull_request_url(link: &str) -> Option<String> {
    let key = pull_request_key(link)?;
    let (repo, number_str) = key.split_once('#')?;
    if repo.is_empty() || number_str.is_empty() || number_str.contains('#') {
        return None;
    }
    let number: i64 = number_str.parse().ok()?;
    Some(format!("https://github.com/{repo}/pull/{number}"))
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
    let mut fixed = vec![false; natural.len()];
    let mut room = available;
    loop {
        let open = fixed.iter().filter(|&&is_fixed| !is_fixed).count();
        if open == 0 {
            break;
        }
        let share = room / open as f64;
        let mut fixed_any = false;
        for (&width, is_fixed) in natural.iter().zip(&mut fixed) {
            if !*is_fixed && width <= share {
                *is_fixed = true;
                room -= width;
                fixed_any = true;
            }
        }
        if !fixed_any {
            break;
        }
    }
    let open_natural: f64 =
        natural.iter().zip(&fixed).filter(|&(_, &fixed)| !fixed).map(|(&width, _)| width).sum();
    natural
        .iter()
        .zip(fixed)
        .map(|(&width, fixed)| {
            if fixed {
                width
            } else {
                MIN_COLUMN.max((room * width / open_natural.max(1.0)).floor())
            }
        })
        .collect()
}
