//! The history filter: port of Swift `HistoryQuery` and `HistoryRange`.

use serde::{Deserialize, Serialize};
use url::Url;

use crate::entry::{HistoryEntry, HistoryKind};
use crate::fold::fold;
use crate::search_syntax::SearchFilter;

const HOUR_MS: i64 = 3_600_000;
const DAY_MS: i64 = 86_400_000;

/// A time range for filtering and clearing history.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum HistoryRange {
    Hour,
    Today,
    Week,
    Month,
    #[default]
    All,
}

impl HistoryRange {
    /// The inclusive bounds `(start, end)` in Unix milliseconds, or `None` for
    /// all time. The end is one second after `now_ms`, as in Swift.
    /// `local_day_start_ms` is the local start of today, which the caller
    /// computes in the user's time zone.
    pub fn bounds(self, now_ms: i64, local_day_start_ms: i64) -> Option<(i64, i64)> {
        let end = now_ms.saturating_add(1_000);
        let start = match self {
            Self::Hour => now_ms.saturating_sub(HOUR_MS),
            Self::Today => local_day_start_ms,
            Self::Week => now_ms.saturating_sub(7 * DAY_MS),
            Self::Month => now_ms.saturating_sub(28 * DAY_MS),
            Self::All => return None,
        };
        Some((start, end))
    }

    /// The earliest time the range covers (`None`: all time). Clearing a
    /// range removes everything at or after this time.
    pub fn start(self, now_ms: i64, local_day_start_ms: i64) -> Option<i64> {
        self.bounds(now_ms, local_day_start_ms).map(|(start, _)| start)
    }
}

/// A filter over merged history entries: the history page's search field
/// and chips, `cmux history list|search`, the palette's history page.
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq, Eq)]
pub struct HistoryQuery {
    /// Empty means every kind.
    #[serde(default)]
    pub kinds: Vec<HistoryKind>,
    /// Every whitespace-separated token must appear in the entry's search
    /// text, folded, in any order. The search operators ([`SearchFilter`]:
    /// `is:`, `since:`, `before:`, `-word`, `"phrase"`) narrow it further.
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub range: HistoryRange,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
    /// Page provenance filter. Mine is the default for the history page.
    #[serde(default)]
    pub actor: ActorFilter,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum ActorFilter {
    #[default]
    Mine,
    Agents,
    All,
}

impl HistoryQuery {
    /// True when the query selects `kind`.
    pub fn wants(&self, kind: HistoryKind) -> bool {
        self.kinds.is_empty() || self.kinds.contains(&kind)
    }

    /// The search operators of `text`, read with history's kind names.
    pub fn filter(&self, now_ms: i64, local_day_start_ms: i64) -> SearchFilter<HistoryKind> {
        SearchFilter::parse(&self.text, now_ms, local_day_start_ms, HistoryKind::named)
    }

    /// See [`apply`].
    pub fn apply(
        &self,
        entries: &[HistoryEntry],
        now_ms: i64,
        local_day_start_ms: i64,
        is_directory: impl Fn(&str) -> bool,
    ) -> Vec<HistoryEntry> {
        apply(self, entries, now_ms, local_day_start_ms, is_directory)
    }
}

/// The entries that match `query`, newest first by `(at_ms, id)`, at most
/// `query.limit`. An entry matches when it is displayable, its kind is
/// selected, its time is in the range and every token is in its folded
/// search text. `is_directory` answers whether a local path is a directory;
/// it is called only for `file:` URLs.
pub fn apply(
    query: &HistoryQuery,
    entries: &[HistoryEntry],
    now_ms: i64,
    local_day_start_ms: i64,
    is_directory: impl Fn(&str) -> bool,
) -> Vec<HistoryEntry> {
    if query.limit == Some(0) || entries.is_empty() {
        return Vec::new();
    }
    let filter = query.filter(now_ms, local_day_start_ms);
    let bounds = query.range.bounds(now_ms, local_day_start_ms);
    let has_text = filter.has_text_terms();
    let folded_words: Vec<String> =
        if has_text { filter.words.iter().map(|w| fold(w)).collect() } else { Vec::new() };
    let folded_excluded: Vec<String> =
        if has_text { filter.excluded.iter().map(|w| fold(w)).collect() } else { Vec::new() };
    let mut folded_buf = String::new();
    let mut matched: Vec<&HistoryEntry> = Vec::new();
    for entry in entries {
        if !query.wants(entry.kind)
            || !filter.wants(&entry.kind)
            || !bounds.is_none_or(|(start, end)| start <= entry.at_ms && entry.at_ms <= end)
            || !filter.covers(entry.at_ms)
        {
            continue;
        }
        if has_text {
            folded_buf.clear();
            fold_search_text_into(entry, &mut folded_buf);
            if !folded_words.iter().all(|w| folded_buf.contains(w.as_str()))
                || folded_excluded.iter().any(|w| folded_buf.contains(w.as_str()))
            {
                continue;
            }
        }
        if !is_displayable(entry, &is_directory) {
            continue;
        }
        matched.push(entry);
    }
    let newest_first =
        |a: &&HistoryEntry, b: &&HistoryEntry| (b.at_ms, &b.id).cmp(&(a.at_ms, &a.id));
    if let Some(limit) = query.limit {
        if matched.len() > limit {
            matched.select_nth_unstable_by(limit, newest_first);
            matched.truncate(limit);
        }
        matched.sort_unstable_by(newest_first);
    } else {
        matched.sort_unstable_by(newest_first);
    }
    matched.into_iter().cloned().collect()
}

fn entry_own_fields(entry: &HistoryEntry) -> [Option<&str>; 4] {
    match entry.kind {
        HistoryKind::Page => [entry.url.as_deref(), None, None, None],
        HistoryKind::Location => {
            [entry.workspace.as_deref(), entry.url.as_deref(), entry.cwd.as_deref(), None]
        }
        // A closed chat's session id and harness (Swift `searchText` of `.closed`).
        HistoryKind::Closed => [
            entry.url.as_deref(),
            entry.cwd.as_deref(),
            entry.session_id.as_deref(),
            entry.provider.as_deref(),
        ],
        HistoryKind::Command => [entry.command.as_deref(), entry.cwd.as_deref(), None, None],
        HistoryKind::Agent => {
            [entry.provider.as_deref(), entry.session_id.as_deref(), entry.cwd.as_deref(), None]
        }
    }
}

fn fold_search_text_into(entry: &HistoryEntry, out: &mut String) {
    crate::fold::fold_into(&entry.title, out);
    for field in [entry.detail.as_deref(), entry.machine.as_deref()]
        .into_iter()
        .chain(entry_own_fields(entry))
        .flatten()
    {
        out.push(' ');
        crate::fold::fold_into(field, out);
    }
}

/// True when every folded token is a substring of the folded `haystack`.
/// No tokens match everything.
pub fn matches(haystack: &str, tokens: &[String]) -> bool {
    if tokens.is_empty() {
        return true;
    }
    let folded = fold(haystack);
    tokens.iter().all(|token| folded.contains(token.as_str()))
}

/// The text the search matches: title, detail and machine, then the kind's
/// own fields (Swift `HistoryEntry.searchText`; a closed chat adds its session
/// id and harness), joined by spaces.
pub fn search_text(entry: &HistoryEntry) -> String {
    let own = entry_own_fields(entry);
    let extra = [entry.detail.as_deref(), entry.machine.as_deref()];
    let mut cap = entry.title.len();
    for field in extra.into_iter().chain(own).flatten() {
        cap = cap.saturating_add(1).saturating_add(field.len());
    }
    let mut out = String::with_capacity(cap);
    out.push_str(&entry.title);
    for field in extra.into_iter().chain(own).flatten() {
        out.push(' ');
        out.push_str(field);
    }
    out
}

/// False for navigation machinery that is not a destination: a page that is
/// not http, https or file, a directory `file:` URL, a location on a `cmux:`
/// page or `about:blank` or a directory, and the home placeholder location
/// titled `~` (Swift `HistoryQuery.isDisplayable`).
pub fn is_displayable(entry: &HistoryEntry, is_directory: impl Fn(&str) -> bool) -> bool {
    match entry.kind {
        HistoryKind::Page => {
            let Some(url) = entry.url.as_deref().and_then(|text| Url::parse(text).ok()) else {
                return false;
            };
            match url.scheme() {
                "http" | "https" => true,
                "file" => !is_directory_url(&url, &is_directory),
                _ => false,
            }
        }
        HistoryKind::Location => {
            if entry.title == "~" {
                return false;
            }
            if let Some(url) = entry.url.as_deref().and_then(|text| Url::parse(text).ok()) {
                if url.scheme() == "cmux" || url.as_str().eq_ignore_ascii_case("about:blank") {
                    return false;
                }
                if url.scheme() == "file" && is_directory_url(&url, &is_directory) {
                    return false;
                }
            }
            true
        }
        HistoryKind::Closed | HistoryKind::Command | HistoryKind::Agent => true,
    }
}

fn is_directory_url(url: &Url, is_directory: &impl Fn(&str) -> bool) -> bool {
    url.to_file_path().is_ok_and(|path| is_directory(&path.to_string_lossy()))
}
