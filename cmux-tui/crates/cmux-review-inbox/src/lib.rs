//! The Review inbox's cards (Leo, 2026-12-14: "man ok cmux ought to have a better way to surface and
//! examine all these..."): one card per pull request that needs a product decision, saying in one
//! plain line what changes, which decision is asked, the media its body shows, its check state and
//! whether it is held and why. Pull requests that are one change under one title fold into one card.
//!
//! Which pull requests need a decision is not decided here: the route of each one (`decision`,
//! `fix` or `proof`) comes from the configured route command, the one rule that already decides it
//! (a second classifier here would drift from it). A fix is approved by the approve service and
//! never shown ("this type of fix should never be held"); proof work is its owner's.
//!
//! Pure: acpmux reads GitHub (`server/review_inbox.rs`) and runs the actions.

use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::sync::LazyLock;

/// One pull request as acpmux read it.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
pub struct Pr {
    pub repo: String,
    pub number: u64,
    pub title: String,
    pub body: String,
    pub url: String,
    /// `open` or `closed`.
    pub state: String,
    pub merged: bool,
    pub draft: bool,
    pub head: String,
    pub base: String,
    pub author: String,
    pub labels: Vec<String>,
    pub files: Vec<String>,
    pub additions: u64,
    pub deletions: u64,
    pub updated_at: String,
    pub checks: Checks,
}

/// The head's check runs.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
pub struct Checks {
    pub passed: u32,
    pub failed: Vec<String>,
    pub pending: Vec<String>,
    /// False when the check runs were not read: the card says unknown, never green.
    pub read: bool,
}

/// What the route command said of a pull request at a head.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "lowercase")]
pub enum Route {
    /// A product decision: shown. The route command says `leo` for its person; any word other
    /// than `fix` or `proof` reads as a decision, so an unknown answer is shown, never dropped.
    #[serde(alias = "leo")]
    Decision,
    /// A narrow fix: approved by the approve service, never shown.
    Fix,
    /// Its owner's proof work, not the person's call.
    Proof,
}

impl Route {
    pub fn parse(word: &str) -> Self {
        match word.trim().to_ascii_lowercase().as_str() {
            "fix" => Self::Fix,
            "proof" => Self::Proof,
            _ => Self::Decision,
        }
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Verdict {
    pub route: Route,
    /// The hold label(s) or HOLD: line, in words; empty when not held.
    #[serde(default)]
    pub held: String,
}

/// The kind of decision a card asks.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Held,
    Feature,
    Setting,
    Look,
    Behaviour,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum MediaKind {
    Video,
    Image,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Media {
    pub kind: MediaKind,
    pub url: String,
    /// `before`, `after` or empty.
    pub label: String,
    pub alt: String,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "lowercase")]
pub enum CheckState {
    Green,
    Running,
    Red,
    Unknown,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CardChecks {
    pub state: CheckState,
    pub passed: u32,
    pub failed: Vec<String>,
    pub pending: u32,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Card {
    pub repo: String,
    pub number: u64,
    pub url: String,
    pub title: String,
    pub head: String,
    pub author: String,
    /// What changes for the person, in one plain line.
    pub line: String,
    /// The decision asked, in one short question.
    pub decision: String,
    pub kind: Kind,
    pub high_risk: bool,
    pub ios: bool,
    pub media: Vec<Media>,
    pub checks: CardChecks,
    pub held: Option<String>,
    /// Other open pull requests with the same change (same title), folded into this card.
    pub also: Vec<u64>,
    pub additions: u64,
    pub deletions: u64,
    pub files: usize,
    pub updated_at: String,
}

/// What the inbox left out, so nothing disappears unexplained.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Hidden {
    pub fixes: Vec<u64>,
    pub proof: Vec<u64>,
    pub closed: Vec<u64>,
    pub drafts: Vec<u64>,
    pub snoozed: Vec<u64>,
    /// Read but not routed yet (the route command did not answer for it): shown as decisions.
    pub unrouted: Vec<u64>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Inbox {
    pub cards: Vec<Card>,
    pub hidden: Hidden,
}

const LINE_MAX: usize = 180;
const MEDIA_MAX: usize = 12;

static FOR_YOU: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?im)^[\s>*_-]*(?:what changes for you|for you|what you(?:'ll| will) see)\**\s*:\s*\**\s*(\S.*)$")
        .expect("regex")
});
static HEADING: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?m)^#{1,6}\s+(.+?)\s*#*\s*$").expect("regex"));
static SUMMARY_HEADING: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i)^(?:summary by cubic|what changes|what changed|summary|change|changes|what to try)\b",
    )
    .expect("regex")
});
static MD_LINK: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"!?\[([^\]]*)\]\([^)]*\)").expect("regex"));
static HTML_TAG: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"<[^>]+>").expect("regex"));
static SPACES: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\s+").expect("regex"));
static URL: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"https?://[^\s)<>"'\]]+"#).expect("regex"));
static MD_IMAGE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"!\[([^\]]*)\]\(\s*(https?://[^\s)]+)").expect("regex"));
static HTML_ALT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?i)<(?:img|video|source)[^>]*?\b(?:src|srcset)\s*=\s*"([^"]+)"[^>]*?(?:\balt\s*=\s*"([^"]*)")?"#)
        .expect("regex")
});
static VIDEO_EXT: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)\.(?:mp4|mov|webm|m4v)(?:[?#].*)?$").expect("regex"));
static IMAGE_EXT: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)\.(?:png|jpe?g|gif|webp|heic)(?:[?#].*)?$").expect("regex"));
static ATTACHMENT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"^https://github\.com/(?:user-attachments/assets|[^/]+/[^/]+/assets/\d+)/[0-9a-f-]+$",
    )
    .expect("regex")
});
/// Footers, badges and tracking pixels: never the PR's own media.
static MEDIA_NOISE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)pr-comments-assets\.blacksmith\.sh|codesmith|shields\.io|/badge|badgen\.net|\.svg(?:[?#]|$)|cubic\.dev|track/")
        .expect("regex")
});
static BEFORE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)\bbefore\b").expect("regex"));
static AFTER: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)\bafter\b").expect("regex"));
static FEATURE_TITLE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^\s*feat(?:ure)?(?:\([^)]*\))?!?:|\b(?:add|adds|new|introduce[sd]?)\b")
        .expect("regex")
});
static SETTING_WORDS: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i)\b(?:defaults?|settings?|preferences?|toggles?|opt[- ]?(?:in|out)|by default)\b",
    )
    .expect("regex")
});
static LOOK_PATH: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\.(?:tsx|jsx|css|scss|xcstrings|xcassets)$|(?:View|Views|Card|Row|Menu|Sheet|Bar|Pane|Window)[A-Za-z+]*\.swift$|/Views?/")
        .expect("regex")
});
static ASK_TAG: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)\[ask-[0-9a-f]+\]|\(#\d+\)").expect("regex"));
static NOT_WORD: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[^a-z0-9]+").expect("regex"));
static LEO_QUOTE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"^(?:[A-Z][a-z]+, \d{4}-\d{2}-\d{2}|Authorship:|Agent session:|🤖)"#)
        .expect("regex")
});

/// Markdown and HTML down to plain words.
fn plain(text: &str) -> String {
    let text = MD_LINK.replace_all(text, "$1");
    let text = HTML_TAG.replace_all(&text, " ");
    let text: String = text.chars().filter(|c| !matches!(c, '*' | '`' | '_' | '#')).collect();
    SPACES.replace_all(text.trim().trim_start_matches(['-', '>', ' ']), " ").trim().to_owned()
}

/// The first sentence of TEXT, at most LINE_MAX characters.
fn first_sentence(text: &str) -> String {
    let mut end = text.len();
    for (i, _) in text.match_indices(". ") {
        // "e.g. x" and "v1. x" are not sentence ends: a sentence end follows a word of 3+ letters.
        let word = text[..i].rsplit(' ').next().unwrap_or("");
        if word.chars().filter(|c| c.is_alphabetic()).count() >= 3 {
            end = i + 1;
            break;
        }
    }
    cut(&text[..end], LINE_MAX)
}

fn cut(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_owned();
    }
    let mut out: String = text.chars().take(max.saturating_sub(1)).collect();
    if let Some(space) = out.rfind(' ').filter(|i| *i > max / 2) {
        out.truncate(space);
    }
    out.push('…');
    out
}

/// A paragraph that says something in words: not a quote of the asker, a footer, a list of files,
/// a code block, an image or a comment.
fn prose(paragraph: &str) -> Option<String> {
    let trimmed = paragraph.trim();
    if trimmed.is_empty()
        || trimmed.starts_with("<!--")
        || trimmed.starts_with("```")
        || trimmed.starts_with('|')
        || trimmed.starts_with('>')
        || trimmed.starts_with("![")
        || LEO_QUOTE.is_match(trimmed)
    {
        return None;
    }
    let text = plain(trimmed);
    (text.split_whitespace().count() >= 4).then_some(text)
}

fn paragraphs(text: &str) -> impl Iterator<Item = &str> {
    text.split("\n\n").map(str::trim).filter(|p| !p.is_empty())
}

/// What changes for the person, in one plain line: the body's own `For you:` line, else the first
/// sentence of its summary section, else of its first paragraph in words, else the title.
pub fn line_for_you(title: &str, body: &str) -> String {
    let body = body.replace("\r\n", "\n");
    if let Some(found) = FOR_YOU.captures(&body).and_then(|c| c.get(1)) {
        let text = plain(found.as_str());
        if !text.is_empty() {
            return first_sentence(&text);
        }
    }
    let headings: Vec<_> = HEADING.captures_iter(&body).collect();
    for (i, heading) in headings.iter().enumerate() {
        let name = plain(heading.get(1).map_or("", |m| m.as_str()));
        if !SUMMARY_HEADING.is_match(&name) {
            continue;
        }
        let start = heading.get(0).map_or(0, |m| m.end());
        let end = headings.get(i + 1).and_then(|h| h.get(0)).map_or(body.len(), |m| m.start());
        if let Some(text) = paragraphs(&body[start..end]).find_map(prose) {
            return first_sentence(&text);
        }
    }
    let lead = headings.first().and_then(|h| h.get(0)).map_or(body.len(), |m| m.start());
    if let Some(text) = paragraphs(&body[..lead]).find_map(prose) {
        return first_sentence(&text);
    }
    cut(&plain(&ASK_TAG.replace_all(title, "")), LINE_MAX)
}

fn media_kind(url: &str, from_image_syntax: bool) -> Option<MediaKind> {
    if MEDIA_NOISE.is_match(url) {
        return None;
    }
    if VIDEO_EXT.is_match(url) {
        return Some(MediaKind::Video);
    }
    if IMAGE_EXT.is_match(url) {
        return Some(MediaKind::Image);
    }
    // A GitHub attachment has no extension: written as an image it is one; a bare one is how
    // GitHub embeds a video.
    if ATTACHMENT.is_match(url) {
        return Some(if from_image_syntax { MediaKind::Image } else { MediaKind::Video });
    }
    None
}

fn before_after(text: &str) -> &'static str {
    match (BEFORE.is_match(text), AFTER.is_match(text)) {
        (true, false) => "before",
        (false, true) => "after",
        _ => "",
    }
}

/// The videos and pictures a body shows, in order, without footers or badges. A `before` or
/// `after` label comes from the alt text, else from the line or the heading above it.
pub fn media(body: &str) -> Vec<Media> {
    let body = body.replace("\r\n", "\n");
    let mut out: Vec<Media> = Vec::new();
    let mut heading = String::new();
    for line in body.lines() {
        if let Some(h) = HEADING.captures(line).and_then(|c| c.get(1)) {
            heading = h.as_str().to_owned();
        }
        let mut found: Vec<(String, String, bool)> = Vec::new();
        for c in MD_IMAGE.captures_iter(line) {
            found.push((c[2].to_owned(), c[1].to_owned(), true));
        }
        for c in HTML_ALT.captures_iter(line) {
            let first = c[1].split([' ', ',']).next().unwrap_or("").to_owned();
            found.push((first, c.get(2).map_or(String::new(), |m| m.as_str().to_owned()), true));
        }
        for m in URL.find_iter(line) {
            found.push((m.as_str().to_owned(), String::new(), false));
        }
        for (url, alt, image_syntax) in found {
            let url = url.trim_end_matches(['.', ',', ';']).to_owned();
            if out.iter().any(|m| m.url == url) {
                continue;
            }
            let Some(kind) = media_kind(&url, image_syntax) else { continue };
            let label = [alt.as_str(), line, heading.as_str()]
                .into_iter()
                .map(before_after)
                .find(|l| !l.is_empty())
                .unwrap_or("");
            out.push(Media { kind, url, label: label.to_owned(), alt: plain(&alt) });
            if out.len() >= MEDIA_MAX {
                return out;
            }
        }
    }
    // Videos first: the one press that shows the change.
    out.sort_by_key(|m| m.kind != MediaKind::Video);
    out
}

pub fn card_checks(checks: &Checks) -> CardChecks {
    let state = if !checks.read {
        CheckState::Unknown
    } else if !checks.failed.is_empty() {
        CheckState::Red
    } else if !checks.pending.is_empty() {
        CheckState::Running
    } else if checks.passed > 0 {
        CheckState::Green
    } else {
        CheckState::Unknown
    };
    CardChecks {
        state,
        passed: checks.passed,
        failed: checks.failed.clone(),
        pending: u32::try_from(checks.pending.len()).unwrap_or(u32::MAX),
    }
}

fn has_label(pr: &Pr, words: &[&str]) -> bool {
    pr.labels.iter().any(|l| words.iter().any(|w| l.eq_ignore_ascii_case(w)))
}

/// The decision a card asks, and its kind.
pub fn decision(pr: &Pr, held: &str) -> (Kind, String) {
    if !held.is_empty() {
        return (Kind::Held, format!("Held ({}): lift the hold and ship?", cut(held, 90)));
    }
    if has_label(pr, &["kind:feature", "kind/feature", "feature", "enhancement"])
        || FEATURE_TITLE.is_match(&pr.title)
    {
        return (Kind::Feature, "New feature: ship it?".to_owned());
    }
    if has_label(pr, &["area: settings"]) || SETTING_WORDS.is_match(&pr.title) {
        return (Kind::Setting, "Changes a setting or default: ship it?".to_owned());
    }
    if pr.files.iter().any(|f| LOOK_PATH.is_match(f)) {
        return (Kind::Look, "Changes what you see: ship it?".to_owned());
    }
    (Kind::Behaviour, "Changes how cmux behaves: ship it?".to_owned())
}

fn ios(pr: &Pr) -> bool {
    pr.files.iter().any(|f| f.starts_with("cmux-next-ios/") || f.starts_with("Packages/iOS/"))
}

/// One pull request's card.
pub fn card(pr: &Pr, verdict: &Verdict) -> Card {
    let (kind, decision) = decision(pr, verdict.held.trim());
    Card {
        repo: pr.repo.clone(),
        number: pr.number,
        url: pr.url.clone(),
        title: pr.title.clone(),
        head: pr.head.clone(),
        author: pr.author.clone(),
        line: line_for_you(&pr.title, &pr.body),
        decision,
        kind,
        high_risk: has_label(pr, &["risk:high"]),
        ios: ios(pr),
        media: media(&pr.body),
        checks: card_checks(&pr.checks),
        held: Some(verdict.held.trim().to_owned()).filter(|h| !h.is_empty()),
        also: Vec::new(),
        additions: pr.additions,
        deletions: pr.deletions,
        files: pr.files.len(),
        updated_at: pr.updated_at.clone(),
    }
}

/// A title as one change: lower case, words only, without an `[ask-…]` tag or a `(#N)`.
pub fn same_change(title: &str) -> String {
    let title = ASK_TAG.replace_all(title, " ").to_ascii_lowercase();
    NOT_WORD.replace_all(&title, " ").trim().to_owned()
}

fn rank(card: &Card) -> (bool, CheckState, u64) {
    (card.held.is_some(), card.checks.state, card.number)
}

/// The inbox: PRS (read by acpmux), each one's route at its head (VERDICTS, by number; a missing
/// one is shown as a decision and named in `hidden.unrouted`), and the snoozes (number -> the head
/// that was snoozed: a new head brings the card back).
pub fn build(
    prs: &[Pr],
    verdicts: &HashMap<u64, Verdict>,
    snoozed: &HashMap<u64, String>,
) -> Inbox {
    let mut hidden = Hidden::default();
    let mut groups: BTreeMap<String, Vec<Card>> = BTreeMap::new();
    for pr in prs {
        if pr.merged || !pr.state.eq_ignore_ascii_case("open") {
            hidden.closed.push(pr.number);
            continue;
        }
        if pr.draft {
            hidden.drafts.push(pr.number);
            continue;
        }
        let verdict = match verdicts.get(&pr.number) {
            Some(v) => v.clone(),
            None => {
                hidden.unrouted.push(pr.number);
                Verdict { route: Route::Decision, held: String::new() }
            }
        };
        match verdict.route {
            Route::Fix => {
                hidden.fixes.push(pr.number);
                continue;
            }
            Route::Proof => {
                hidden.proof.push(pr.number);
                continue;
            }
            Route::Decision => {}
        }
        if snoozed.get(&pr.number).is_some_and(|head| *head == pr.head) {
            hidden.snoozed.push(pr.number);
            continue;
        }
        let key = format!("{}\u{0}{}", pr.repo, same_change(&pr.title));
        groups.entry(key).or_default().push(card(pr, &verdict));
    }
    let mut cards: Vec<Card> = groups
        .into_values()
        .filter_map(|mut group| {
            // The one to decide: unheld, greenest, newest.
            group.sort_by_key(|c| (c.held.is_some(), c.checks.state, std::cmp::Reverse(c.number)));
            let mut lead = group.first()?.clone();
            lead.also = group.iter().skip(1).map(|c| c.number).collect();
            lead.also.sort_unstable();
            Some(lead)
        })
        .collect();
    cards.sort_by_key(rank);
    for list in [
        &mut hidden.fixes,
        &mut hidden.proof,
        &mut hidden.closed,
        &mut hidden.drafts,
        &mut hidden.snoozed,
        &mut hidden.unrouted,
    ] {
        list.sort_unstable();
    }
    Inbox { cards, hidden }
}

#[cfg(test)]
mod tests;
