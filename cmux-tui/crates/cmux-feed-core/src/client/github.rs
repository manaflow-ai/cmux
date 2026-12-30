//! The GitHub poster (Swift `GitHubFeedSource`, `GitHubCLIClient`,
//! `GitHubNotification`, `GitHubReviewRequest`, `GitHubFeedDetail`), pure:
//! the `gh api` queries and their arguments, the parse of `gh api
//! --include` output, the mapping of GitHub rows to feed items, and the
//! poller's state (ETags, the held pull requests, the live details). The
//! daemon runs the `gh` processes; nothing here does I/O. Item lifecycle,
//! dedupe and triage stay with the feed owner; PR and issue text stays in
//! the details, never in the owner's items.

use std::collections::{HashMap, HashSet, VecDeque};

use std::borrow::Cow;

use serde::Serialize;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

use super::item::{FeedItem, Poster, Priority};

/// The poll interval when none is configured.
pub const DEFAULT_INTERVAL_S: u64 = 120;
/// The shortest and longest interval `feed.github.configure` takes.
pub const MIN_INTERVAL_S: u64 = 30;
pub const MAX_INTERVAL_S: u64 = 3600;
/// Notification reasons the feed shows.
pub const SUPPORTED_REASONS: [&str; 4] = ["assign", "ci_activity", "mention", "review_requested"];
/// The user's own open pull requests held for their trial of a build.
pub const HELD_FOR_TRIAL_QUERY: &str = "is:pr is:open author:@me label:hold archived:false";
/// The most notice details kept: as many as the integration owner keeps items.
pub const MAX_DETAILS: usize = super::owner::MAX_INTEGRATION_ITEMS;
const WEEK_MS: i64 = 7 * 24 * 60 * 60 * 1000;

/// One `gh api` request.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Query {
    Notifications,
    ReviewRequests,
    FailingChecks,
    HeldForTrial,
    /// Find Work's assignments (not polled).
    AssignedWork,
}

impl Query {
    /// The poll's queries, in order.
    pub const POLLED: [Query; 4] =
        [Query::Notifications, Query::ReviewRequests, Query::FailingChecks, Query::HeldForTrial];

    fn path(self) -> &'static str {
        match self {
            Query::Notifications => "notifications",
            _ => "search/issues",
        }
    }

    fn fields(self) -> Vec<(&'static str, &'static str)> {
        match self {
            Query::Notifications => vec![("per_page", "100")],
            Query::ReviewRequests => {
                vec![("per_page", "100"), ("q", "is:pr is:open review-requested:@me")]
            }
            Query::FailingChecks => {
                vec![("per_page", "100"), ("q", "is:pr is:open author:@me status:failure")]
            }
            Query::HeldForTrial => vec![("per_page", "50"), ("q", HELD_FOR_TRIAL_QUERY)],
            Query::AssignedWork => {
                vec![("per_page", "50"), ("q", "is:open assignee:@me archived:false")]
            }
        }
    }

    /// `gh`'s arguments (after the program), with the conditional request.
    pub fn gh_args(self, etag: Option<&str>) -> Vec<String> {
        let mut args: Vec<String> =
            ["api", "--include", "-X", "GET", self.path()].map(str::to_owned).to_vec();
        for (key, value) in self.fields() {
            args.push("-f".to_owned());
            args.push(format!("{key}={value}"));
        }
        if let Some(etag) = etag {
            args.push("-H".to_owned());
            args.push(format!("If-None-Match: {etag}"));
        }
        args
    }
}

/// One HTTP answer of `gh api --include`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Response {
    pub status: u16,
    pub etag: Option<String>,
    pub body: Vec<u8>,
}

/// Splits `gh api --include` output into status, ETag and body. Output
/// without headers is a 200 body.
pub fn parse_http(output: &[u8]) -> Response {
    let split =
        find_crlf_crlf(output).map(|at| (at, 4)).or_else(|| find_lf_lf(output).map(|at| (at, 2)));
    let Some((at, len)) = split else {
        return Response { status: 200, etag: None, body: output.to_vec() };
    };
    let (head, rest) = output.split_at_checked(at).unwrap_or((output, &[]));
    let header: Cow<'_, str> = match std::str::from_utf8(head) {
        Ok(s) => Cow::Borrowed(s),
        Err(_) => String::from_utf8_lossy(head),
    };
    let mut lines = header.lines();
    let status = lines
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .and_then(|code| code.parse().ok())
        .unwrap_or(200);
    let mut etag: Option<&str> = None;
    for line in lines {
        if let Some((name, value)) = line.split_once(':')
            && name.trim().eq_ignore_ascii_case("etag")
        {
            etag = Some(value.trim());
        }
    }
    Response {
        status,
        etag: etag.map(str::to_owned),
        body: rest.get(len..).unwrap_or_default().to_vec(),
    }
}

#[inline]
fn find_crlf_crlf(bytes: &[u8]) -> Option<usize> {
    let mut pos = 0;
    while let Some(rel) = bytes.get(pos..)?.iter().position(|&b| b == b'\r') {
        let idx = pos.saturating_add(rel);
        if bytes.get(idx..idx.saturating_add(4)) == Some(b"\r\n\r\n") {
            return Some(idx);
        }
        pos = idx.saturating_add(1);
    }
    None
}

#[inline]
fn find_lf_lf(bytes: &[u8]) -> Option<usize> {
    let mut pos = 0;
    while let Some(rel) = bytes.get(pos..)?.iter().position(|&b| b == b'\n') {
        let idx = pos.saturating_add(rel);
        if bytes.get(idx.saturating_add(1)) == Some(&b'\n') {
            return Some(idx);
        }
        pos = idx.saturating_add(1);
    }
    None
}

#[inline]
fn dec2(a: u8, b: u8) -> Option<u32> {
    if a.is_ascii_digit() && b.is_ascii_digit() {
        Some(
            u32::from(a.wrapping_sub(b'0'))
                .saturating_mul(10)
                .saturating_add(u32::from(b.wrapping_sub(b'0'))),
        )
    } else {
        None
    }
}

#[inline]
fn parse_rfc3339_utc_seconds(text: &str) -> Option<i64> {
    let b = text.as_bytes();
    if b.len() != 20 {
        return None;
    }
    if *b.get(4)? != b'-'
        || *b.get(7)? != b'-'
        || !matches!(*b.get(10)?, b'T' | b't')
        || *b.get(13)? != b':'
        || *b.get(16)? != b':'
        || !matches!(*b.get(19)?, b'Z' | b'z')
    {
        return None;
    }
    let y_hi = dec2(*b.first()?, *b.get(1)?)?;
    let y_lo = dec2(*b.get(2)?, *b.get(3)?)?;
    let year = i64::from(y_hi.saturating_mul(100).saturating_add(y_lo));
    let month = dec2(*b.get(5)?, *b.get(6)?)?;
    let day = dec2(*b.get(8)?, *b.get(9)?)?;
    let hour = dec2(*b.get(11)?, *b.get(12)?)?;
    let minute = dec2(*b.get(14)?, *b.get(15)?)?;
    let second = dec2(*b.get(17)?, *b.get(18)?)?;
    if !(1..=12).contains(&month) || day == 0 || hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0);
    let max_day = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => return None,
    };
    if day > max_day {
        return None;
    }
    // Howard Hinnant civil-from-days algorithm (days since 1970-01-01).
    let y = if month <= 2 { year.saturating_sub(1) } else { year };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let m_adj = if month > 2 {
        i64::from(month).saturating_sub(3)
    } else {
        i64::from(month).saturating_add(9)
    };
    let doy = m_adj
        .saturating_mul(153)
        .saturating_add(2)
        .div_euclid(5)
        .saturating_add(i64::from(day))
        .saturating_sub(1);
    let doe = yoe
        .saturating_mul(365)
        .saturating_add(yoe.div_euclid(4))
        .saturating_sub(yoe.div_euclid(100))
        .saturating_add(doy);
    let days = era.saturating_mul(146_097).saturating_add(doe).saturating_sub(719_468);
    let secs = days
        .saturating_mul(86_400)
        .saturating_add(i64::from(hour).saturating_mul(3_600))
        .saturating_add(i64::from(minute).saturating_mul(60))
        .saturating_add(i64::from(second));
    Some(secs.saturating_mul(1_000))
}

/// `2026-11-06T10:00:00Z` as Unix ms.
pub fn parse_time(text: &str) -> Option<i64> {
    if let Some(ms) = parse_rfc3339_utc_seconds(text) {
        return Some(ms);
    }
    chrono::DateTime::parse_from_rfc3339(text).ok().map(|time| time.timestamp_millis())
}

/// A GitHub notification (the subset the feed reads).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notification {
    pub id: String,
    pub reason: String,
    pub title: String,
    pub subject_url: Option<String>,
    pub subject_type: Option<String>,
    pub repository: String,
    pub repository_url: Option<String>,
    pub updated_at: i64,
}

/// An issue or pull request of GitHub's issue search.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Pull {
    pub id: i64,
    pub number: i64,
    pub title: String,
    pub url: String,
    pub repo: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub body: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub state: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// The author's login.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    pub updated_at: i64,
}

pub(super) fn repo_from_api_url(url: &str) -> String {
    let mut rev = url.rsplit('/').filter(|part| !part.is_empty());
    let Some(repo) = rev.next() else {
        return String::new();
    };
    match rev.next() {
        Some(owner) => {
            let mut out =
                String::with_capacity(owner.len().saturating_add(repo.len()).saturating_add(1));
            out.push_str(owner);
            out.push('/');
            out.push_str(repo);
            out
        }
        None => repo.to_owned(),
    }
}

/// The rows of a search answer (`{items: [...]}`); rows that do not decode
/// are skipped.
pub fn pulls(body: &[u8]) -> Result<Vec<Pull>, String> {
    super::github_de::pulls(body)
}

/// The rows of a notifications answer.
pub fn notifications(body: &[u8]) -> Result<Vec<Notification>, String> {
    super::github_de::notifications(body)
}

/// One check of a detail.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Check {
    pub name: String,
    pub conclusion: Option<String>,
}

/// Live GitHub content for one feed item, never sent to the owner.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Detail {
    pub repository: String,
    pub number: Option<i64>,
    pub url: Option<String>,
    pub title: String,
    pub body: Option<String>,
    pub state: Option<String>,
    pub branch: Option<String>,
    pub checks: Vec<Check>,
    pub updated_at: i64,
}

impl Detail {
    /// `github` of a view item (feed-page.md section 2).
    pub fn to_value(&self) -> Value {
        let mut value = json!({
            "title": self.title,
            "repo": self.repository,
            "number": self.number,
            "url": self.url,
            "checks": self.checks,
        });
        if let Some(object) = value.as_object_mut() {
            if let Some(body) = &self.body {
                object.insert("body".to_owned(), json!(body));
            }
            if let Some(branch) = &self.branch {
                object.insert("branch".to_owned(), json!(branch));
            }
        }
        value
    }
}

/// What a poll asks of the integration owner.
#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    Post(Box<FeedItem>),
    /// The poster withdraws its open item with this dedupe key.
    Withdraw(String),
}

/// The poller's state across polls.
#[derive(Default)]
pub struct GitHubSync {
    etags: HashMap<Query, String>,
    /// Dedupe keys of the held pull requests the last fresh answer listed.
    held: HashSet<String>,
    details: HashMap<String, Detail>,
    /// Secondary `url -> detail_key` index so [`Self::detail`] is O(1) on non-GitHub items.
    by_url: HashMap<String, String>,
    /// Notice detail keys, least recently posted first.
    order: VecDeque<String>,
}

impl GitHubSync {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn etag(&self, query: Query) -> Option<&str> {
        self.etags.get(&query).map(String::as_str)
    }

    /// Drops the conditional validators and the details (the account changed).
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    /// The detail of an item: by its dedupe key, its id, or its URL.
    pub fn detail(&self, item: &FeedItem) -> Option<&Detail> {
        if self.details.is_empty() {
            return None;
        }
        item.dedupe_key
            .as_ref()
            .and_then(|key| self.details.get(key))
            .or_else(|| self.details.get(&item.id))
            .or_else(|| {
                let url = item.context_str("url")?;
                let key = self.by_url.get(url)?;
                self.details.get(key)
            })
    }

    fn remove_detail(&mut self, key: &str) {
        if let Some(removed) = self.details.remove(key)
            && let Some(url) = removed.url
            && self.by_url.get(&url).is_some_and(|indexed| indexed == key)
        {
            self.by_url.remove(&url);
            if let Some((other_key, _)) =
                self.details.iter().find(|(_, detail)| detail.url.as_deref() == Some(url.as_str()))
            {
                self.by_url.insert(url, other_key.clone());
            }
        }
    }

    /// One answer of a polled query: the owner effects (a 304 says nothing
    /// new; an error stops the poll, and nothing is withdrawn on it).
    pub fn apply(
        &mut self,
        query: Query,
        response: &Response,
        now: i64,
    ) -> Result<Vec<Effect>, String> {
        if let Some(etag) = &response.etag {
            self.etags.insert(query, etag.clone());
        }
        if response.status == 304 {
            return Ok(Vec::new());
        }
        if !(200..300).contains(&response.status) {
            return Err(format!(
                "gh api answered HTTP {}: {}",
                response.status,
                String::from_utf8_lossy(&response.body).chars().take(200).collect::<String>()
            ));
        }
        let mut effects = Vec::new();
        match query {
            Query::Notifications => {
                for row in notifications(&response.body)? {
                    if SUPPORTED_REASONS.contains(&row.reason.as_str()) {
                        let (item, detail) = notification_item(&row, now);
                        effects.push(self.post(item, detail));
                    }
                }
            }
            Query::ReviewRequests => {
                for pull in pulls(&response.body)? {
                    let (item, detail) = pull_item(&pull, PullKind::Review, now);
                    effects.push(self.post(item, detail));
                }
            }
            Query::FailingChecks => {
                for pull in pulls(&response.body)? {
                    let (item, detail) = pull_item(&pull, PullKind::Checks, now);
                    effects.push(self.post(item, detail));
                }
            }
            Query::HeldForTrial => {
                // Needs you: the user's own PRs held for their trial are open
                // requests until the PR lands, closes or loses the hold; a
                // fresh answer without it withdraws the request.
                let mut listed = HashSet::new();
                for pull in pulls(&response.body)? {
                    let (item, detail) = pull_item(&pull, PullKind::Held, now);
                    listed.insert(item.dedupe_key.clone().unwrap_or_else(|| item.id.clone()));
                    effects.push(self.post(item, detail));
                }
                let mut gone: Vec<String> = self.held.difference(&listed).cloned().collect();
                gone.sort();
                for key in gone {
                    self.remove_detail(&key);
                    effects.push(Effect::Withdraw(key));
                }
                self.held = listed;
            }
            Query::AssignedWork => {}
        }
        Ok(effects)
    }

    fn post(&mut self, item: FeedItem, detail: Detail) -> Effect {
        let key = item.dedupe_key.clone().unwrap_or_else(|| item.id.clone());
        let new_url = detail.url.clone();
        if let Some(previous) = self.details.insert(key.clone(), detail)
            && previous.url != new_url
            && let Some(old_url) = previous.url
            && self.by_url.get(&old_url).is_some_and(|indexed| indexed == &key)
        {
            self.by_url.remove(&old_url);
            if let Some((other_key, _)) =
                self.details.iter().find(|(_, d)| d.url.as_deref() == Some(old_url.as_str()))
            {
                self.by_url.insert(old_url, other_key.clone());
            }
        }
        if let Some(url) = new_url {
            self.by_url.insert(url, key.clone());
        }
        // A request's detail stays as long as the owner keeps the request; a
        // notice's details are bounded like the owner's items, oldest first.
        if !item.is_request() {
            self.order.retain(|old| *old != key);
            self.order.push_back(key);
            while self.order.len() > MAX_DETAILS {
                if let Some(stale) = self.order.pop_front() {
                    self.remove_detail(&stale);
                }
            }
        }
        Effect::Post(Box::new(item))
    }
}

/// `fi_` and 20 hex digits of the key's SHA-256: the same item id for the
/// same GitHub thing on every poll.
pub fn stable_id(key: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = Sha256::digest(key.as_bytes());
    let mut out = String::with_capacity(23);
    out.push_str("fi_");
    for &byte in digest.iter().take(10) {
        if let Some(&hi) = HEX.get(usize::from(byte >> 4)) {
            out.push(char::from(hi));
        }
        if let Some(&lo) = HEX.get(usize::from(byte & 0x0f)) {
            out.push(char::from(lo));
        }
    }
    out
}

fn base_item(
    dedupe: String,
    thread: String,
    body: String,
    url: Option<&str>,
    created: i64,
    now: i64,
) -> FeedItem {
    let mut item = FeedItem::notice(
        &stable_id(&dedupe),
        "GitHub",
        Poster::new("integration", "GitHub"),
        created,
    );
    item.home = "local:github".to_owned();
    item.body = body;
    item.dedupe_key = Some(dedupe);
    item.thread = Some(thread);
    if let Some(url) = url {
        item.context = Map::from_iter([("url".to_owned(), json!(url))]);
    }
    item.expires_at = Some(now.saturating_add(WEEK_MS));
    item.updated_at = now;
    item
}

fn review_prompt(item: &mut FeedItem, reference: &str) {
    item.kind = "review".to_owned();
    item.prompt = json!({"subject": "pr", "ref": reference});
}

fn reference(repository: &str, number: Option<i64>) -> String {
    number.map_or_else(|| repository.to_owned(), |number| format!("{repository}#{number}"))
}

fn number_of(url: Option<&str>) -> Option<i64> {
    url?.rsplit('/').next()?.parse().ok()
}

fn notification_item(row: &Notification, now: i64) -> (FeedItem, Detail) {
    let number = number_of(row.subject_url.as_deref());
    let url = match (&row.subject_url, number, &row.repository_url) {
        (None, _, base) => base.clone(),
        (Some(_), Some(number), Some(base)) => {
            let kind =
                if row.subject_type.as_deref().is_some_and(|t| {
                    t.as_bytes().windows(4).any(|w| w.eq_ignore_ascii_case(b"pull"))
                }) {
                    "pull"
                } else {
                    "issues"
                };
            Some(format!("{}/{kind}/{number}", base.trim_matches('/')))
        }
        (Some(raw), _, _) => Some(raw.clone()),
    };
    let review = row.reason == "review_requested";
    let dedupe = match (review, number) {
        (true, Some(number)) => format!("github:review:{}:{number}", row.repository),
        _ => format!("github:notification:{}", row.id),
    };
    let mut item = base_item(
        dedupe,
        format!("github:{}", row.repository),
        reference(&row.repository, number),
        url.as_deref(),
        row.updated_at,
        now,
    );
    if review {
        review_prompt(&mut item, url.as_deref().unwrap_or(&row.title));
    }
    item.priority = if row.reason == "ci_activity" { Priority::High } else { Priority::Normal };
    let detail = Detail {
        repository: row.repository.clone(),
        number,
        url,
        title: row.title.clone(),
        body: None,
        state: Some("open".to_owned()),
        branch: None,
        checks: Vec::new(),
        updated_at: row.updated_at,
    };
    (item, detail)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PullKind {
    Review,
    Checks,
    Held,
}

fn pull_item(pull: &Pull, kind: PullKind, now: i64) -> (FeedItem, Detail) {
    let prefix = match kind {
        PullKind::Review => "review",
        PullKind::Checks => "checks",
        PullKind::Held => "held",
    };
    let mut item = base_item(
        format!("github:{prefix}:{}:{}", pull.repo, pull.number),
        format!("github:{}:pr:{}", pull.repo, pull.number),
        reference(&pull.repo, Some(pull.number)),
        Some(&pull.url),
        pull.updated_at,
        now,
    );
    let mut checks = Vec::new();
    if kind == PullKind::Checks {
        item.priority = Priority::High;
        checks.push(Check {
            name: "GitHub checks".to_owned(),
            conclusion: Some("failure".to_owned()),
        });
    } else {
        review_prompt(&mut item, &pull.url);
    }
    let detail = Detail {
        repository: pull.repo.clone(),
        number: Some(pull.number),
        url: Some(pull.url.clone()),
        title: pull.title.clone(),
        body: pull.body.clone(),
        state: pull.state.clone(),
        branch: pull.branch.clone(),
        checks,
        updated_at: pull.updated_at,
    };
    (item, detail)
}

/// Which GitHub actions an item offers (Swift `FeedGitHubActions.install`):
/// open and comment for a GitHub item with a detail URL, approve for a
/// review with a number, checkout when its branch is known too, and start an
/// agent. Request Changes is not offered: `gh pr review --request-changes`
/// needs a body the page does not ask for, and the Swift Feed never offered it.
pub fn actions(item: &FeedItem, detail: Option<&Detail>) -> Option<Vec<&'static str>> {
    let detail = detail?;
    if !item.dedupe_key.as_deref().is_some_and(|key| key.starts_with("github:"))
        || detail.url.is_none()
    {
        return None;
    }
    let mut actions = vec!["open"];
    let review = item.kind == "review" && detail.number.is_some();
    if review && detail.branch.is_some() {
        actions.push("checkout");
    }
    actions.push("start_agent");
    if review {
        actions.push("approve");
    }
    actions.push("comment");
    Some(actions)
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;

    #[test]
    fn parse_time_fast_path_matches_chrono_on_edge_dates() {
        for ts in [
            "1970-01-01T00:00:00Z",
            "2000-02-29T12:34:56Z",
            "2024-02-29T23:59:59Z",
            "2026-12-28T18:30:45Z",
            "2026-12-28t18:30:45z",
            "2026-12-28T18:30:45.123Z",
            "2026-12-28T18:30:45+02:00",
            "1900-02-29T00:00:00Z",
            "2100-02-29T00:00:00Z",
            "2026-02-29T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "not-a-timestamp",
        ] {
            let expected =
                chrono::DateTime::parse_from_rfc3339(ts).ok().map(|dt| dt.timestamp_millis());
            assert_eq!(parse_time(ts), expected, "timestamp {ts}");
        }
    }

    #[test]
    fn streaming_pulls_and_notifications_skip_malformed_rows_and_preserve_errors() {
        assert_eq!(pulls(br#"{"total_count":0}"#), Err("a search answer has items".to_owned()));
        assert_eq!(notifications(br#"{}"#), Err("a notifications answer is a list".to_owned()));
        let raw = br#"{"items":[null,42,{"id":1,"number":7,"title":"ok","html_url":"https://github.com/o/r/pull/7","repository_url":"https://api.github.com/repos/o/r","updated_at":"2026-12-28T18:30:45Z","pull_request":{"head":{"ref":"main"}},"user":{"login":"alice"}}]}"#;
        let parsed = pulls(raw).expect("pulls");
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].repo, "o/r");
        assert_eq!(parsed[0].branch.as_deref(), Some("main"));
        assert_eq!(parsed[0].author.as_deref(), Some("alice"));
    }
}
