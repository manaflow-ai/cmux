//! A person's digest of a team space (RFD 0064): what needs them first, then what touches them
//! or their area, each with its source; everything else as counted one-liners, with duplicates
//! folded into one item that names every poster.
//!
//! [`build`] is pure: feed events after the person's cursor, the person, and their prior action
//! records in, a [`Digest`] out. [`read`] pages a [`TeamSpaceStore`] feed into [`build`].
//! [`Digest::render`] writes the plain text under a character budget with an explicit cut
//! marker; the [`Digest`] value serializes as the JSON form.
//!
//! The rules, in order, for each post:
//! - **Needs you**: a question or blocker addressed to the person or one of their agents, or any
//!   post that @mentions them or one of their agents in its text.
//! - **Affects you**: any other post addressed to them, or a post whose areas (or a path-like
//!   token in its text) match one of the person's area globs.
//! - **Rest**: everything else, including the person's own and their agents' posts, grouped by
//!   kind with a count.
//! - **Folding**: posts with the same dedupe key, or the same normalized text, are one item with
//!   one attribution per post. The item sits in the highest section any of its posts earns.
//! - **Subject**: posts worded differently that name the same single subject (one pull request,
//!   issue or ask id, and no other) are one item too, showing the newest wording: five agents
//!   reporting on one pull request are one line, not five. A post naming two subjects folds with
//!   neither.
//! - **Settled**: an item whose fold key matches a prior `answered` or `dismissed` record of this
//!   person goes to rest; a prior `opened` stays where it is and is marked. News on a settled
//!   subject is not settled: a new wording about it comes back up.

use crate::delivery::cut;
use crate::glob;
use crate::model::{Author, Event, PostKind};
use crate::record::{Action, ActionRecord, DigestReceipt};
use crate::store::{StoreError, TeamSpaceStore};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt::Write as _;

/// The person a digest is for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Person {
    /// The person's id, as their agents' posts name it in `on_behalf_of`.
    pub id: String,
    /// The person's team handle (`@leo` or `leo`).
    pub handle: String,
    /// Their agents: ids or team addresses (`agent-7`, `@team/reviewer`).
    pub agents: Vec<String>,
    /// Areas they own, as globs over paths or labels ([`crate::glob`]).
    pub areas: Vec<String>,
}

/// Digest settings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DigestOptions {
    /// Source links are `{link_base}/{space}/{thread}#{seq}`.
    pub link_base: String,
    /// At most this many events are read per digest by [`read`]; the rest wait for the next one.
    pub max_events: usize,
}

impl Default for DigestOptions {
    fn default() -> Self {
        Self { link_base: "cmux://team".to_owned(), max_events: 20_000 }
    }
}

/// Why an item is in front of the person.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(tag = "why", rename_all = "camelCase")]
pub enum Reason {
    /// The post's `to` names the person or one of their agents.
    Addressed { to: String },
    /// The post's text @mentions the person or one of their agents.
    Mentioned { name: String },
    /// The post touches an area the person owns.
    Area { area: String, matched: String },
}

/// One poster of a folded item.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Attribution {
    pub author: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub on_behalf_of: Option<String>,
    pub thread: String,
    pub post_id: String,
    pub seq: u64,
    pub link: String,
}

/// One digest item: a post, or several posts folded into one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DigestEntry {
    /// `{space}/{post id}` of the item's first post. Action records name items by it.
    pub id: String,
    /// `key:{dedupe}` or `text:{normalized text}` of the first post.
    pub fold_key: String,
    pub space: String,
    pub thread: String,
    pub seq: u64,
    pub kind: PostKind,
    /// The text of the first post, or of the newest wording folded in by subject, cut to
    /// [`crate::delivery::DIGEST_TEXT_CHARS`].
    pub text: String,
    /// Characters in that post's whole text.
    pub chars: usize,
    pub link: String,
    pub attributions: Vec<Attribution>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub reasons: Vec<Reason>,
    /// The person's latest prior action on this item, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prior: Option<Action>,
}

/// The rest of the feed of one kind.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RestGroup {
    pub kind: PostKind,
    /// Posts in the group, duplicates included.
    pub posts: usize,
    pub items: Vec<DigestEntry>,
}

/// Seqs a reader's cursor passed over that the feed no longer holds (compacted, or withheld).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct SeqGap {
    /// First missing seq.
    pub from: u64,
    /// Last missing seq.
    pub to: u64,
}

impl SeqGap {
    pub fn len(&self) -> u64 {
        self.to.saturating_sub(self.from).saturating_add(1)
    }

    pub fn is_empty(&self) -> bool {
        false
    }
}

/// One person's digest of one space.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Digest {
    pub person: String,
    pub handle: String,
    pub space: String,
    /// The cursor the digest read after.
    pub from_seq: u64,
    /// The new cursor: the last seq the digest covered.
    pub to_seq: u64,
    /// The space's head when read.
    pub head: u64,
    /// More events wait past `to_seq` than one digest reads.
    pub behind: bool,
    pub posts_seen: usize,
    pub duplicates_folded: usize,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub gaps: Vec<SeqGap>,
    pub needs_you: Vec<DigestEntry>,
    pub affects_you: Vec<DigestEntry>,
    pub rest: Vec<RestGroup>,
}

/// A digest rendered as plain text, and what it showed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rendered {
    pub text: String,
    /// Ids of the items the text shows.
    pub shown: Vec<String>,
    /// Items the budget cut.
    pub cut: usize,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Section {
    Rest,
    Affects,
    Needs,
}

struct Group {
    entry: DigestEntry,
    section: Section,
    /// One key set per wording: posts folded by dedupe key or text share a set, a post folded
    /// in by subject alone starts a new one. The item is settled when every wording is.
    wordings: Vec<Vec<String>>,
}

/// Lowercase, alphanumerics only, single spaces: "Build is RED on main!" and "build is red on
/// main" fold.
pub fn normalize(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    normalize_into(&mut out, text);
    out
}

fn normalize_into(out: &mut String, text: &str) {
    let start_len = out.len();
    let mut space = false;
    if text.is_ascii() {
        for b in text.bytes() {
            if b.is_ascii_alphanumeric() {
                if space && out.len() > start_len {
                    out.push(' ');
                }
                space = false;
                out.push(b.to_ascii_lowercase() as char);
            } else {
                space = true;
            }
        }
        return;
    }
    for c in text.chars() {
        if c.is_alphanumeric() {
            if space && out.len() > start_len {
                out.push(' ');
            }
            space = false;
            out.extend(c.to_lowercase());
        } else {
            space = true;
        }
    }
}

#[inline]
fn char_count(s: &str) -> usize {
    if s.is_ascii() { s.len() } else { s.chars().count() }
}

fn fold_keys(event: &Event) -> Vec<String> {
    let mut keys = Vec::with_capacity(2);
    if let Some(key) = event.dedupe.as_deref().map(str::trim).filter(|k| !k.is_empty()) {
        let mut s = String::with_capacity(4 + key.len());
        s.push_str("key:");
        s.push_str(key);
        keys.push(s);
    }
    let mut text_key = String::with_capacity(5 + event.text.len());
    text_key.push_str("text:");
    normalize_into(&mut text_key, &event.text);
    keys.push(text_key);
    keys
}

fn digits(s: &str) -> Option<&str> {
    let end = s.bytes().position(|b| !b.is_ascii_digit()).unwrap_or(s.len());
    if end > 0 && end <= 9 { s.get(..end) } else { None }
}

fn subject_ref_lower(lower: &str) -> Option<String> {
    if let Some(at) = lower.find("github.com/") {
        let mut parts = lower.get(at.saturating_add("github.com/".len())..)?.split('/');
        let (_owner, repo, kind, number) =
            (parts.next()?, parts.next()?, parts.next()?, parts.next()?);
        if !repo.is_empty() && (kind == "pull" || kind == "issues") {
            return digits(number).map(|n| format!("{repo}#{n}"));
        }
        return None;
    }
    if lower.contains("://") {
        return None; // another site's link: its `#` is a fragment
    }
    if let Some((before, after)) = lower.split_once('#') {
        let repo = before.rsplit('/').next().unwrap_or_default();
        let named = !repo.is_empty()
            && repo.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
            && repo.bytes().any(|b| b.is_ascii_alphabetic());
        let number = digits(after)?;
        let whole = after.get(number.len()..)?.chars().all(|c| !c.is_alphanumeric());
        return (named && whole).then(|| format!("{repo}#{number}"));
    }
    for prefix in ["c-", "ask-"] {
        if lower
            .strip_prefix(prefix)
            .is_some_and(|id| id.len() == 10 && id.bytes().all(|b| b.is_ascii_hexdigit()))
        {
            return Some(lower.to_owned());
        }
    }
    None
}

/// The subject a token names: `repo#N` for a pull request or issue (as `owner/repo#N`, `repo#N`
/// or its GitHub URL), or an ask id (`c-` or `ask-` and ten hex digits). A bare `#N` names no
/// repository and is not a subject.
fn subject_ref(token: &str) -> Option<String> {
    if token.is_ascii() {
        let bytes = token.as_bytes();
        let (mut has_hash, mut has_slash) = (false, false);
        for &b in bytes {
            has_hash |= b == b'#';
            has_slash |= b == b'/';
        }
        if !has_hash && !has_slash {
            let id = match token.len() {
                12 if token.get(..2).is_some_and(|p| p.eq_ignore_ascii_case("c-")) => {
                    token.get(2..)
                }
                14 if token.get(..4).is_some_and(|p| p.eq_ignore_ascii_case("ask-")) => {
                    token.get(4..)
                }
                _ => None,
            }?;
            return id.bytes().all(|b| b.is_ascii_hexdigit()).then(|| token.to_ascii_lowercase());
        }
        if !has_hash {
            const NEEDLE: &[u8] = b"github.com/";
            let has_gh = bytes.len().checked_sub(NEEDLE.len()).is_some_and(|limit| {
                (0..=limit).any(|i| {
                    bytes.get(i).is_some_and(|&b| b == b'g' || b == b'G')
                        && bytes
                            .get(i..i + NEEDLE.len())
                            .is_some_and(|w| w.eq_ignore_ascii_case(NEEDLE))
                })
            });
            if !has_gh {
                return None;
            }
        }
        if bytes.len() <= 160 {
            let mut buf = [0u8; 160];
            for (slot, &b) in buf.iter_mut().zip(bytes) {
                *slot = b.to_ascii_lowercase();
            }
            if let Some(slice) = buf.get(..bytes.len())
                && let Ok(lower) = std::str::from_utf8(slice)
            {
                return subject_ref_lower(lower);
            }
        }
        return subject_ref_lower(&token.to_ascii_lowercase());
    }
    subject_ref_lower(&token.to_lowercase())
}

fn subject_key_iter<'a>(tokens: impl Iterator<Item = &'a str>) -> Option<String> {
    let mut found: Option<String> = None;
    for subject in tokens.filter_map(subject_ref) {
        match &found {
            Some(first) if *first != subject => return None,
            Some(_) => {}
            None => found = Some(subject),
        }
    }
    found.map(|subject| format!("subject:{subject}"))
}

/// The fold key of the one subject a post names, if it names exactly one.
pub fn subject_key(text: &str) -> Option<String> {
    subject_key_iter(text_tokens(text))
}

fn name(s: &str) -> String {
    let trimmed = s.trim().trim_start_matches('@');
    if trimmed.is_ascii() { trimmed.to_ascii_lowercase() } else { trimmed.to_lowercase() }
}

const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

fn encode_into(out: &mut String, segment: &str) {
    let bytes = segment.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if !(b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~' | b'/')) {
            if start < i
                && let Some(clean) = segment.get(start..i)
            {
                out.push_str(clean);
            }
            out.push('%');
            out.push(HEX_UPPER.get(usize::from(b >> 4)).copied().unwrap_or(b'0') as char);
            out.push(HEX_UPPER.get(usize::from(b & 0x0F)).copied().unwrap_or(b'0') as char);
            start = i + 1;
        }
    }
    if start < bytes.len()
        && let Some(tail) = segment.get(start..)
    {
        out.push_str(tail);
    }
}

fn link(base: &str, event: &Event) -> String {
    let base = base.trim_end_matches('/');
    let mut out = String::with_capacity(base.len() + event.space.len() + event.thread.len() + 24);
    out.push_str(base);
    out.push('/');
    encode_into(&mut out, &event.space);
    out.push('/');
    encode_into(&mut out, &event.thread);
    let _ = write!(out, "#{}", event.seq);
    out
}

fn author_name(author: &Author) -> String {
    author.team_address.clone().unwrap_or_else(|| author.id.clone())
}

#[inline]
fn trim_token_punct(token: &str) -> &str {
    let is_punct = |b: u8| {
        matches!(
            b,
            b'`' | b'\''
                | b'"'
                | b'('
                | b')'
                | b'['
                | b']'
                | b'{'
                | b'}'
                | b'<'
                | b'>'
                | b','
                | b'.'
                | b';'
                | b':'
                | b'!'
                | b'?'
        )
    };
    let bytes = token.as_bytes();
    let mut start = 0usize;
    while bytes.get(start).is_some_and(|&b| is_punct(b)) {
        start += 1;
    }
    let mut end = bytes.len();
    while end > start && bytes.get(end - 1).is_some_and(|&b| is_punct(b)) {
        end -= 1;
    }
    token.get(start..end).unwrap_or_default()
}

/// Tokens in a post's text that could name a path or label.
fn text_tokens(text: &str) -> impl Iterator<Item = &str> {
    text.split_whitespace().map(trim_token_punct).filter(|t| !t.is_empty())
}

struct Matcher<'a> {
    person: &'a Person,
    person_id_norm: String,
    names: HashSet<String>,
}

impl<'a> Matcher<'a> {
    fn new(person: &'a Person) -> Self {
        let person_id_norm = name(&person.id);
        let mut names: HashSet<String> = HashSet::with_capacity(person.agents.len() + 2);
        names.extend(person.agents.iter().map(|a| name(a)));
        names.insert(name(&person.handle));
        names.insert(person_id_norm.clone());
        names.retain(|n| !n.is_empty());
        Self { person, person_id_norm, names }
    }

    fn contains_name(&self, raw: &str) -> bool {
        let trimmed = raw.trim().trim_start_matches('@');
        if trimmed.is_empty() {
            return false;
        }
        if trimmed.is_ascii() && trimmed.len() <= 64 {
            let mut buf = [0u8; 64];
            for (slot, b) in buf.iter_mut().zip(trimmed.bytes()) {
                *slot = b.to_ascii_lowercase();
            }
            if let Some(slice) = buf.get(..trimmed.len())
                && let Ok(key) = std::str::from_utf8(slice)
            {
                return self.names.contains(key);
            }
        }
        self.names.contains(&name(raw))
    }

    fn matches_person_id(&self, raw: &str) -> bool {
        let trimmed = raw.trim().trim_start_matches('@');
        if trimmed.is_ascii() {
            trimmed.eq_ignore_ascii_case(&self.person_id_norm)
        } else {
            trimmed.to_lowercase() == self.person_id_norm
        }
    }

    fn own(&self, author: &Author) -> bool {
        author.on_behalf_of.as_deref().is_some_and(|p| self.matches_person_id(p))
            || self.contains_name(&author.id)
            || author.team_address.as_deref().is_some_and(|a| self.contains_name(a))
    }

    fn reasons(&self, event: &Event, tokens: &[&str]) -> Vec<Reason> {
        let mut reasons = Vec::new();
        for to in &event.to {
            if self.contains_name(to) {
                reasons.push(Reason::Addressed { to: to.clone() });
            }
        }
        for &token in tokens {
            if token.starts_with('@') && self.contains_name(token) {
                let already = reasons
                    .iter()
                    .any(|r| matches!(r, Reason::Mentioned { name } if name == token));
                if !already {
                    reasons.push(Reason::Mentioned { name: token.to_owned() });
                }
            }
        }
        for area in &self.person.areas {
            let hit = event
                .areas
                .iter()
                .map(String::as_str)
                .chain(tokens.iter().copied())
                .find(|candidate| glob::matches(area, candidate));
            if let Some(matched) = hit {
                reasons.push(Reason::Area { area: area.clone(), matched: matched.to_owned() });
            }
        }
        reasons
    }
}

fn section(kind: PostKind, reasons: &[Reason]) -> Section {
    let addressed = reasons.iter().any(|r| matches!(r, Reason::Addressed { .. }));
    let mentioned = reasons.iter().any(|r| matches!(r, Reason::Mentioned { .. }));
    if mentioned || (addressed && matches!(kind, PostKind::Question | PostKind::Blocker)) {
        Section::Needs
    } else if reasons.is_empty() {
        Section::Rest
    } else {
        Section::Affects
    }
}

/// What a reader got from one space's feed: the events after `after`, oldest first.
#[derive(Debug, Clone, Copy)]
pub struct FeedWindow<'a> {
    pub space: &'a str,
    /// The person's cursor.
    pub after: u64,
    /// The space's head as the store reported it.
    pub head: u64,
    /// The reader stopped before `head` on purpose (its event cap), so seqs past the last event
    /// are not gaps.
    pub behind: bool,
    pub events: &'a [Event],
}

/// Build `person`'s digest of one feed window. `prior` is the person's action records (others'
/// records and other spaces' are ignored).
pub fn build(
    person: &Person,
    window: &FeedWindow<'_>,
    prior: &[ActionRecord],
    options: &DigestOptions,
) -> Digest {
    let FeedWindow { space, after, head, behind, events } = *window;
    let matcher = Matcher::new(person);
    let mut latest: HashMap<&str, Action> = HashMap::new();
    let mut settled: HashMap<&str, Action> = HashMap::new();
    let mut prior_sorted: Vec<&ActionRecord> =
        prior.iter().filter(|r| r.person == person.id && r.space == space).collect();
    prior_sorted.sort_by_key(|r| r.at);
    for record in prior_sorted {
        latest.insert(record.item.as_str(), record.action);
        if record.action.settles() {
            settled.insert(record.fold_key.as_str(), record.action);
        }
    }

    let mut groups: Vec<Group> = Vec::new();
    let mut by_key: HashMap<String, usize> = HashMap::new();
    let mut gaps = Vec::new();
    let mut tokens: Vec<&str> = Vec::new();
    let mut cursor = after;
    let mut posts_seen = 0usize;
    for event in events {
        if event.seq <= cursor || event.space != space {
            continue;
        }
        if event.seq > cursor.saturating_add(1) {
            gaps.push(SeqGap { from: cursor.saturating_add(1), to: event.seq.saturating_sub(1) });
        }
        cursor = event.seq;
        posts_seen = posts_seen.saturating_add(1);

        tokens.clear();
        tokens.extend(text_tokens(&event.text));
        let keys = fold_keys(event);
        let reasons =
            if matcher.own(&event.author) { Vec::new() } else { matcher.reasons(event, &tokens) };
        let this_section = section(event.kind, &reasons);
        let source = link(&options.link_base, event);
        let attribution = Attribution {
            author: author_name(&event.author),
            on_behalf_of: event.author.on_behalf_of.clone(),
            thread: event.thread.clone(),
            post_id: event.post_id.clone(),
            seq: event.seq,
            link: source.clone(),
        };
        let subject = subject_key_iter(tokens.iter().copied());
        let same_wording = keys.iter().find_map(|k| by_key.get(k).copied());
        let folded = same_wording.or_else(|| subject.as_ref().and_then(|k| by_key.get(k).copied()));
        let index = match folded.and_then(|i| groups.get_mut(i).map(|group| (i, group))) {
            Some((index, group)) => {
                group.entry.attributions.push(attribution);
                for reason in reasons {
                    if !group.entry.reasons.contains(&reason) {
                        group.entry.reasons.push(reason);
                    }
                }
                group.section = group.section.max(this_section);
                let wording =
                    group.wordings.iter_mut().find(|w| keys.iter().any(|k| w.contains(k)));
                match wording {
                    Some(wording) => {
                        for k in &keys {
                            if !wording.contains(k) {
                                wording.push(k.clone());
                            }
                        }
                    }
                    None => {
                        // Folded by subject alone: the newest wording is what the item says.
                        group.entry.text = cut(&event.text, crate::delivery::DIGEST_TEXT_CHARS);
                        group.entry.chars = char_count(&event.text);
                        group.wordings.push(keys.clone());
                    }
                }
                index
            }
            None => {
                let mut id = String::with_capacity(space.len() + 1 + event.post_id.len());
                id.push_str(space);
                id.push('/');
                id.push_str(&event.post_id);
                let prior_action = latest.get(id.as_str()).copied();
                groups.push(Group {
                    entry: DigestEntry {
                        id,
                        fold_key: keys.first().cloned().unwrap_or_default(),
                        space: space.to_owned(),
                        thread: event.thread.clone(),
                        seq: event.seq,
                        kind: event.kind,
                        text: cut(&event.text, crate::delivery::DIGEST_TEXT_CHARS),
                        chars: char_count(&event.text),
                        link: source,
                        attributions: vec![attribution],
                        reasons,
                        prior: prior_action,
                    },
                    section: this_section,
                    wordings: vec![keys.clone()],
                });
                groups.len().saturating_sub(1)
            }
        };
        for k in keys.into_iter().chain(subject) {
            by_key.entry(k).or_insert(index);
        }
    }
    if !behind && head > cursor {
        // The store says the space reaches `head` but returned nothing past `cursor`: those seqs
        // are gone from the feed.
        gaps.push(SeqGap { from: cursor.saturating_add(1), to: head });
    }

    let duplicates_folded = posts_seen.saturating_sub(groups.len());
    let mut needs_you = Vec::new();
    let mut affects_you = Vec::new();
    let mut rest: BTreeMap<PostKind, RestGroup> = BTreeMap::new();
    for mut group in groups {
        let settled_by =
            |wording: &Vec<String>| wording.iter().find_map(|k| settled.get(k.as_str()).copied());
        if group.wordings.iter().all(|w| settled_by(w).is_some()) {
            group.entry.prior = group.wordings.iter().rev().find_map(settled_by);
            group.section = Section::Rest;
        }
        match group.section {
            Section::Needs => needs_you.push(group.entry),
            Section::Affects => affects_you.push(group.entry),
            Section::Rest => {
                let slot = rest.entry(group.entry.kind).or_insert_with(|| RestGroup {
                    kind: group.entry.kind,
                    posts: 0,
                    items: Vec::new(),
                });
                slot.posts = slot.posts.saturating_add(group.entry.attributions.len());
                slot.items.push(group.entry);
            }
        }
    }
    let mut rest: Vec<RestGroup> = rest.into_values().collect();
    rest.sort_by(|a, b| b.posts.cmp(&a.posts).then(a.kind.cmp(&b.kind)));

    Digest {
        person: person.id.clone(),
        handle: person.handle.clone(),
        space: space.to_owned(),
        from_seq: after,
        to_seq: cursor.max(if behind { cursor } else { head.max(after) }),
        head,
        behind,
        posts_seen,
        duplicates_folded,
        gaps,
        needs_you,
        affects_you,
        rest,
    }
}

/// Events asked for per feed page by [`read`].
pub const READ_PAGE_LIMIT: usize = 500;

/// Read `space` after `after` from `store` (at most `options.max_events` events) and build
/// `person`'s digest of it.
pub fn read(
    store: &dyn TeamSpaceStore,
    person: &Person,
    space: &str,
    after: u64,
    prior: &[ActionRecord],
    options: &DigestOptions,
) -> Result<Digest, StoreError> {
    let mut events = Vec::new();
    let mut cursor = after;
    let mut head;
    loop {
        let want = READ_PAGE_LIMIT.min(options.max_events.saturating_sub(events.len()));
        let page = store.feed(space, cursor, want)?;
        head = page.head;
        let before = cursor;
        for event in page.events {
            if event.seq > cursor {
                cursor = event.seq;
                events.push(event);
            }
        }
        if cursor >= head || cursor == before || events.len() >= options.max_events {
            break;
        }
    }
    let behind = cursor < head && events.len() >= options.max_events;
    let window = FeedWindow { space, after, head, behind, events: &events };
    Ok(build(person, &window, prior, options))
}

/// One-line text of a rest item.
pub const REST_LINE_CHARS: usize = 100;

fn write_who(out: &mut String, entry: &DigestEntry) {
    out.push_str(entry.attributions.first().map(|a| a.author.as_str()).unwrap_or_default());
    if entry.attributions.len() > 1 {
        let _ = write!(out, " +{} more", entry.attributions.len().saturating_sub(1));
    }
}

/// The first line of the item's text, at most [`REST_LINE_CHARS`], with a cut marker counting
/// against the whole post.
fn write_one_line(out: &mut String, entry: &DigestEntry) {
    let line = entry.text.lines().next().unwrap_or("");
    let (kept, kept_chars) = if line.is_ascii() {
        let n = line.len().min(REST_LINE_CHARS);
        (line.get(..n).unwrap_or_default(), n)
    } else {
        let (mut count, mut end) = (0usize, line.len());
        for (byte_idx, _) in line.char_indices() {
            if count == REST_LINE_CHARS {
                end = byte_idx;
                break;
            }
            count += 1;
        }
        (line.get(..end).unwrap_or_default(), count)
    };
    out.push_str(kept);
    if kept_chars < entry.chars {
        // The item's text is cut at DIGEST_TEXT_CHARS, past REST_LINE_CHARS, so `kept` never holds
        // the item's own cut marker.
        let _ = write!(out, " [cut {}]", entry.chars.saturating_sub(kept_chars));
    }
}

fn item_line(entry: &DigestEntry, full: bool) -> String {
    let mut line =
        String::with_capacity(entry.text.len().min(REST_LINE_CHARS + 32) + entry.link.len() + 48);
    if full {
        let _ = write!(line, "- {} #{} ", entry.kind.as_str(), entry.seq);
        write_who(&mut line, entry);
        line.push_str(": ");
        line.push_str(&entry.text);
        if !entry.reasons.is_empty() {
            line.push_str(" (");
            for (idx, r) in entry.reasons.iter().enumerate() {
                if idx > 0 {
                    line.push_str("; ");
                }
                match r {
                    Reason::Addressed { to } => {
                        let _ = write!(line, "to {to}");
                    }
                    Reason::Mentioned { name } => {
                        let _ = write!(line, "mentions {name}");
                    }
                    Reason::Area { area, matched } => {
                        let _ = write!(line, "{matched} in {area}");
                    }
                }
            }
            line.push(')');
        }
    } else {
        let _ = write!(line, "  - #{} ", entry.seq);
        write_who(&mut line, entry);
        line.push_str(": ");
        write_one_line(&mut line, entry);
    }
    if let Some(action) = entry.prior {
        let _ = write!(line, " [{}]", action.as_str());
    }
    let _ = writeln!(line, " {}", entry.link);
    line
}

fn posts(entry: &DigestEntry) -> usize {
    entry.attributions.len()
}

impl Digest {
    /// Every item, needs-you first, then affects-you, then rest in group order.
    pub fn items(&self) -> impl Iterator<Item = &DigestEntry> {
        self.needs_you
            .iter()
            .chain(&self.affects_you)
            .chain(self.rest.iter().flat_map(|g| &g.items))
    }

    pub fn item(&self, id: &str) -> Option<&DigestEntry> {
        self.items().find(|e| e.id == id)
    }

    /// The JSON form.
    pub fn to_json(&self) -> serde_json::Value {
        serde_json::to_value(self).unwrap_or(serde_json::Value::Null)
    }

    fn lines(&self) -> Vec<(Option<&DigestEntry>, String, usize)> {
        let mut lines = Vec::new();
        fn push<'a>(
            lines: &mut Vec<(Option<&'a DigestEntry>, String, usize)>,
            entry: Option<&'a DigestEntry>,
            s: String,
        ) {
            let chars = char_count(&s);
            lines.push((entry, s, chars));
        }
        let range = if self.posts_seen == 0 {
            format!("no new posts after #{}", self.from_seq)
        } else {
            format!(
                "{} posts after #{} through #{}, {} duplicates folded",
                self.posts_seen, self.from_seq, self.to_seq, self.duplicates_folded
            )
        };
        push(&mut lines, None, format!("Team feed {} for {}: {range}.\n", self.space, self.handle));
        let missed: u64 = self.gaps.iter().map(SeqGap::len).sum();
        if missed > 0 {
            push(
                &mut lines,
                None,
                format!(
                    "{missed} posts are no longer in the feed (compacted) and are not in this digest.\n"
                ),
            );
        }
        if self.behind {
            push(
                &mut lines,
                None,
                format!("More posts wait past #{}; the next digest starts there.\n", self.to_seq),
            );
        }
        for (title, entries) in [("Needs you", &self.needs_you), ("Affects you", &self.affects_you)]
        {
            if entries.is_empty() {
                continue;
            }
            push(&mut lines, None, format!("{title} ({}):\n", entries.len()));
            for entry in entries {
                push(&mut lines, Some(entry), item_line(entry, true));
            }
        }
        if !self.rest.is_empty() {
            let posts: usize = self.rest.iter().map(|g| g.posts).sum();
            push(&mut lines, None, format!("Everything else ({posts} posts):\n"));
            for group in &self.rest {
                push(
                    &mut lines,
                    None,
                    format!(
                        "  {} ({} posts, {} items):\n",
                        group.kind.as_str(),
                        group.posts,
                        group.items.len()
                    ),
                );
                for entry in &group.items {
                    push(&mut lines, Some(entry), item_line(entry, false));
                }
            }
        }
        lines
    }

    /// The plain-text digest in at most `budget` characters. When items do not fit, the text
    /// ends with `[cut N items]`, and `shown` lists only the items in the text. A budget smaller
    /// than the header and the cut marker still gets the marker.
    pub fn render(&self, budget: usize) -> Rendered {
        let lines = self.lines();
        let (mut total_items, mut full) = (0usize, 0usize);
        for (entry, _, chars) in &lines {
            full = full.saturating_add(*chars);
            if entry.is_some() {
                total_items += 1;
            }
        }
        let reserve = if full <= budget { 0 } else { format!("[cut {total_items} items]").len() };
        let mut text = String::with_capacity(full.min(budget).saturating_add(24));
        let mut used = 0usize;
        let mut shown = Vec::with_capacity(total_items);
        let mut stopped = false;
        for (entry, s, len) in &lines {
            if stopped || used.saturating_add(*len).saturating_add(reserve) > budget {
                stopped = true;
                continue;
            }
            used = used.saturating_add(*len);
            text.push_str(s);
            if let Some(entry) = entry {
                shown.push(entry.id.clone());
            }
        }
        let cut = total_items.saturating_sub(shown.len());
        if cut > 0 {
            let _ = write!(text, "[cut {cut} items]");
        } else if stopped {
            // Only fixed lines were left out; still say the text is short.
            text.push_str("[cut 0 items]");
        }
        Rendered { text, shown, cut }
    }

    /// The receipt to append when `rendered` is shown to the person at `at`.
    pub fn receipt(&self, rendered: &Rendered, at: u64) -> DigestReceipt {
        let fold_keys_by_id: HashMap<&str, &str> =
            self.items().map(|e| (e.id.as_str(), e.fold_key.as_str())).collect();
        DigestReceipt {
            person: self.person.clone(),
            space: self.space.clone(),
            from_seq: self.from_seq,
            to_seq: self.to_seq,
            posts_seen: self.posts_seen,
            duplicates_folded: self.duplicates_folded,
            raised: self.needs_you.iter().chain(&self.affects_you).map(posts).sum(),
            summarized: self.rest.iter().map(|g| g.posts).sum(),
            shown: rendered.shown.clone(),
            shown_keys: rendered
                .shown
                .iter()
                .filter_map(|id| {
                    fold_keys_by_id.get(id.as_str()).map(|fk| (id.clone(), (*fk).to_owned()))
                })
                .collect(),
            cut: rendered.cut,
            at,
        }
    }

    /// The action record for the person doing `action` on item `id` at `at`, or `None` for an
    /// id this digest does not hold.
    pub fn action(&self, id: &str, action: Action, at: u64) -> Option<ActionRecord> {
        let entry = self.item(id)?;
        Some(ActionRecord {
            person: self.person.clone(),
            space: self.space.clone(),
            item: entry.id.clone(),
            fold_key: entry.fold_key.clone(),
            action,
            at,
        })
    }
}
