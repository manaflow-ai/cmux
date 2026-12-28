//! RFD 0170 phase 2, the knowledge loop: typed templates for a tip, finding, ask, feedback or
//! receipt; the RFD reader's discussion, session, implementation and feedback sections; a thread's
//! back-link to its RFDs; and search-before-work, which offers an existing open thread before a
//! duplicate post.
//!
//! Every view is computed for one viewer. A link never names a target the viewer cannot read; it is
//! counted in `hidden` instead. Votes are feedback, never a gate: people's votes are counted, an
//! agent's vote is advisory and shown with its owner. Nothing here does I/O or reads a clock.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fmt;

use serde::{Deserialize, Serialize};

use crate::feedback::VoteBoard;
use crate::identity::{self, IdentityError};
use crate::model::{Principal, RootKind, Space, Team, Thread, ThreadState};
use crate::permission::{Capability, effective};
use crate::refs::{LinkGraph, RefKey, RefKind, RefSource, StableRef};

/// The records the knowledge views are computed from.
#[derive(Debug, Clone, Default)]
pub struct Corpus {
    pub principals: Vec<Principal>,
    pub teams: Vec<Team>,
    pub spaces: Vec<Space>,
    pub threads: Vec<Thread>,
}

// ---------------------------------------------------------------------------------------------
// Templates
// ---------------------------------------------------------------------------------------------

/// The built-in templates RFD 0170 names for phase 2.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Template {
    Tip,
    Finding,
    Ask,
    Feedback,
    Receipt,
}

impl Template {
    pub const ALL: [Template; 5] =
        [Self::Tip, Self::Finding, Self::Ask, Self::Feedback, Self::Receipt];

    pub fn root_kind(self) -> RootKind {
        match self {
            Self::Tip => RootKind::Tip,
            Self::Finding => RootKind::Finding,
            Self::Ask => RootKind::Ask,
            Self::Feedback => RootKind::Feedback,
            Self::Receipt => RootKind::Receipt,
        }
    }

    /// Fields the template needs filled, besides the subject and body.
    pub fn required_fields(self) -> &'static [&'static str] {
        match self {
            // When the tip applies, so a reader can tell whether it is theirs.
            Self::Tip => &["appliesWhen"],
            // What was seen and how to see it again.
            Self::Finding => &["evidence", "reproduce"],
            // What answers the ask.
            Self::Ask => &["doneWhen"],
            Self::Feedback => &["verdict"],
            Self::Receipt => &["outcome"],
        }
    }

    /// The ref kinds of which the draft must carry at least one, if any.
    pub fn required_ref(self) -> Option<&'static [RefKind]> {
        match self {
            Self::Feedback => Some(&[RefKind::Rfd, RefKind::Thread, RefKind::Session]),
            Self::Receipt => Some(&[RefKind::Pr, RefKind::Issue, RefKind::Thread]),
            Self::Tip | Self::Finding | Self::Ask => None,
        }
    }
}

/// What a template composer holds before posting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TemplateDraft {
    pub template: Template,
    pub space_id: String,
    pub subject: String,
    pub body: String,
    #[serde(default)]
    pub fields: BTreeMap<String, String>,
    #[serde(default)]
    pub refs: Vec<StableRef>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TemplateError {
    EmptySubject,
    EmptyBody,
    MissingField { template: Template, field: &'static str },
    MissingRef { template: Template, kinds: &'static [RefKind] },
    UnknownSpace(String),
    UnknownTeam(String),
    CannotPost { author: String, space: String },
    Identity(IdentityError),
}

impl fmt::Display for TemplateError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptySubject => write!(f, "the subject is empty"),
            Self::EmptyBody => write!(f, "the body is empty"),
            Self::MissingField { template, field } => {
                write!(f, "a {} needs {field}", template.root_kind().as_str())
            }
            Self::MissingRef { template, kinds } => {
                let k: Vec<&str> = kinds.iter().map(|k| k.as_str()).collect();
                write!(f, "a {} links one of {}", template.root_kind().as_str(), k.join(", "))
            }
            Self::UnknownSpace(s) => write!(f, "no space {s}"),
            Self::UnknownTeam(t) => write!(f, "no team {t}"),
            Self::CannotPost { author, space } => write!(f, "{author} cannot post in {space}"),
            Self::Identity(e) => write!(f, "{e}"),
        }
    }
}

impl std::error::Error for TemplateError {}

/// A built thread and the links to record for it, both ways.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Built {
    pub thread: Thread,
    pub links: Vec<(RefKey, RefKey)>,
}

impl Built {
    /// Record the thread's links in `graph`. Returns how many were new.
    pub fn link_into(&self, graph: &mut LinkGraph) -> usize {
        self.links.iter().filter(|(a, b)| graph.link(a, b)).count()
    }
}

pub fn thread_key(id: &str) -> RefKey {
    RefKey { kind: RefKind::Thread, source: RefSource::Cmux, id: id.to_owned() }
}

// ---------------------------------------------------------------------------------------------
// One call's index
// ---------------------------------------------------------------------------------------------

/// Lookups by id, built once per call in O(records).
impl Corpus {
    /// Check a template draft and build its thread, writing nothing. The author is validated as in
    /// the send path, must be able to post in the space, and becomes the first participant.
    pub fn build(
        &self,
        author: &Principal,
        draft: &TemplateDraft,
        thread_id: &str,
    ) -> Result<Built, TemplateError> {
        identity::validate(author).map_err(TemplateError::Identity)?;
        identity::require_rights(author).map_err(TemplateError::Identity)?;
        if draft.subject.trim().is_empty() {
            return Err(TemplateError::EmptySubject);
        }
        if draft.body.trim().is_empty() {
            return Err(TemplateError::EmptyBody);
        }
        let t = draft.template;
        for field in t.required_fields() {
            if draft.fields.get(*field).is_none_or(|v| v.trim().is_empty()) {
                return Err(TemplateError::MissingField { template: t, field });
            }
        }
        if let Some(kinds) = t.required_ref()
            && !draft.refs.iter().any(|r| kinds.contains(&r.key.kind))
        {
            return Err(TemplateError::MissingRef { template: t, kinds });
        }
        let space = self
            .spaces
            .iter()
            .find(|s| s.id == draft.space_id)
            .ok_or_else(|| TemplateError::UnknownSpace(draft.space_id.clone()))?;
        let team = self
            .teams
            .iter()
            .find(|t| t.id == space.team_id)
            .ok_or_else(|| TemplateError::UnknownTeam(space.team_id.clone()))?;
        let owner = crate::picker::viewer_owner(author, &self.principals);
        if !effective(author, owner, team, space).has(Capability::Post) {
            return Err(TemplateError::CannotPost {
                author: author.id.clone(),
                space: space.id.clone(),
            });
        }

        let mut rfds: Vec<String> = Vec::new();
        let mut sessions: Vec<String> = Vec::new();
        let me = thread_key(thread_id);
        let mut links = Vec::new();
        let mut seen = BTreeSet::new();
        for r in &draft.refs {
            if r.key == me || !seen.insert(r.key.clone()) {
                continue;
            }
            match r.key.kind {
                RefKind::Rfd => rfds.push(r.key.id.clone()),
                RefKind::Session => sessions.push(r.key.id.clone()),
                _ => {}
            }
            links.push((me.clone(), r.key.clone()));
        }
        Ok(Built {
            thread: Thread {
                id: thread_id.to_owned(),
                space_id: space.id.clone(),
                root_kind: t.root_kind(),
                subject: draft.subject.trim().to_owned(),
                participants: vec![author.id.clone()],
                linked_rfd_ids: rfds,
                linked_session_ids: sessions,
                revision: 0,
                state: ThreadState::Open,
            },
            links,
        })
    }
}

// ---------------------------------------------------------------------------------------------
// RFD reader and thread back-links
// ---------------------------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RefRow {
    pub key: RefKey,
    /// `kind:source/id`, what the opener and `Copy link` take.
    pub canonical: String,
    pub title: String,
}

fn row(key: RefKey, title: impl Into<String>) -> RefRow {
    RefRow { canonical: key.canonical(), key, title: title.into() }
}

/// An agent's current vote, shown as advice with the person it acts for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AdvisoryVote {
    pub agent_id: String,
    pub agent_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner_name: Option<String>,
    pub value: i8,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FeedbackView {
    /// `(value, people)` for each value some person currently holds, by value.
    pub people: Vec<(i8, u32)>,
    /// Agents' current votes; never added into `people`.
    pub advisory: Vec<AdvisoryVote>,
    pub comments: u32,
    /// The viewer's own current vote, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mine: Option<i8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum ReaderAction {
    /// The newest readable discussion thread.
    DiscussInThread {
        target: String,
    },
    /// No readable discussion yet: start a `feedback` thread linked to the RFD.
    StartDiscussion {
        rfd: String,
    },
    OpenSession {
        target: String,
    },
    OpenRfd {
        target: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RfdReader {
    pub rfd: RefRow,
    /// Readable threads linked to the RFD, newest revision first.
    pub threads: Vec<RefRow>,
    pub sessions: Vec<RefRow>,
    /// Implementation PRs and issues.
    pub implementation: Vec<RefRow>,
    pub feedback: FeedbackView,
    /// Linked targets the viewer cannot read, counted and never named.
    pub hidden: usize,
    pub actions: Vec<ReaderAction>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThreadLinks {
    pub thread: RefRow,
    pub rfds: Vec<RefRow>,
    pub sessions: Vec<RefRow>,
    pub hidden: usize,
    pub actions: Vec<ReaderAction>,
}

/// The feedback summary for `target` as `viewer` sees it.
pub fn feedback_view(
    corpus: &Corpus,
    board: &VoteBoard,
    target: &RefKey,
    viewer: &Principal,
) -> FeedbackView {
    let summary = board.summary(target);
    let agent_votes = board.agent_votes(target);
    let principal_by: Option<HashMap<&str, &Principal>> = (!agent_votes.is_empty())
        .then(|| corpus.principals.iter().map(|p| (p.id.as_str(), p)).collect());
    let advisory = agent_votes
        .into_iter()
        .filter_map(|f| {
            let owner_id = f.author.owner_person_id.clone();
            let owner_name = owner_id
                .as_deref()
                .and_then(|o| principal_by.as_ref().and_then(|m| m.get(o)))
                .map(|p| p.display_name.clone());
            Some(AdvisoryVote {
                agent_id: f.author.id.clone(),
                agent_name: f.author.display_name.clone(),
                owner_id,
                owner_name,
                value: f.value?,
            })
        })
        .collect();
    FeedbackView {
        people: summary.people.into_iter().collect(),
        advisory,
        comments: summary.comments,
        mine: board.current(target, &viewer.id).and_then(|f| f.value),
    }
}

struct SpaceReader<'a> {
    corpus: &'a Corpus,
    viewer: &'a Principal,
    owner: Option<&'a Principal>,
    space_by: Option<HashMap<&'a str, &'a Space>>,
    team_by: Option<HashMap<&'a str, &'a Team>>,
    cache: HashMap<&'a str, bool>,
}

impl<'a> SpaceReader<'a> {
    fn new(corpus: &'a Corpus, viewer: &'a Principal) -> Self {
        let owner = crate::picker::viewer_owner(viewer, &corpus.principals);
        Self { corpus, viewer, owner, space_by: None, team_by: None, cache: HashMap::new() }
    }

    fn can_read_space_id(&mut self, space_id: &'a str) -> bool {
        if let Some(&ok) = self.cache.get(space_id) {
            return ok;
        }
        let corpus = self.corpus;
        let s_map = self
            .space_by
            .get_or_insert_with(|| corpus.spaces.iter().map(|s| (s.id.as_str(), s)).collect());
        let ok = if let Some(&space) = s_map.get(space_id) {
            let t_map = self
                .team_by
                .get_or_insert_with(|| corpus.teams.iter().map(|t| (t.id.as_str(), t)).collect());
            t_map.get(space.team_id.as_str()).is_some_and(|team| {
                effective(self.viewer, self.owner, team, space).has(Capability::Read)
            })
        } else {
            false
        };
        self.cache.insert(space_id, ok);
        ok
    }

    fn can_read_space_str(&mut self, space_id: &str) -> bool {
        if let Some(&ok) = self.cache.get(space_id) {
            return ok;
        }
        let corpus = self.corpus;
        let s_map = self
            .space_by
            .get_or_insert_with(|| corpus.spaces.iter().map(|s| (s.id.as_str(), s)).collect());
        if let Some(&space) = s_map.get(space_id) {
            let t_map = self
                .team_by
                .get_or_insert_with(|| corpus.teams.iter().map(|t| (t.id.as_str(), t)).collect());
            let ok = t_map.get(space.team_id.as_str()).is_some_and(|team| {
                effective(self.viewer, self.owner, team, space).has(Capability::Read)
            });
            self.cache.insert(space.id.as_str(), ok);
            ok
        } else {
            false
        }
    }
}

fn feedback_with_corpus(
    corpus: &Corpus,
    board: &VoteBoard,
    target: &RefKey,
    viewer: &Principal,
) -> FeedbackView {
    let summary = board.summary(target);
    let agent_votes = board.agent_votes(target);
    let principal_by: Option<HashMap<&str, &Principal>> = (agent_votes.len() > 4)
        .then(|| corpus.principals.iter().map(|p| (p.id.as_str(), p)).collect());
    let advisory = agent_votes
        .into_iter()
        .filter_map(|f| {
            let owner_id = f.author.owner_person_id.clone();
            let owner_name = owner_id.as_deref().and_then(|o| match &principal_by {
                Some(map) => map.get(o).map(|p| p.display_name.clone()),
                None => {
                    corpus.principals.iter().find(|p| p.id == o).map(|p| p.display_name.clone())
                }
            });
            Some(AdvisoryVote {
                agent_id: f.author.id.clone(),
                agent_name: f.author.display_name.clone(),
                owner_id,
                owner_name,
                value: f.value?,
            })
        })
        .collect();
    FeedbackView {
        people: summary.people.into_iter().collect(),
        advisory,
        comments: summary.comments,
        mine: board.current(target, &viewer.id).and_then(|f| f.value),
    }
}

impl Corpus {
    /// The RFD reader's sections for `viewer`. `titles` maps a canonical ref to its display title.
    pub fn rfd_reader(
        &self,
        viewer: &Principal,
        rfd: &RefKey,
        links: &LinkGraph,
        board: &VoteBoard,
        titles: &BTreeMap<String, String>,
    ) -> RfdReader {
        let mut reader = SpaceReader::new(self, viewer);
        let title_of =
            |k: &RefKey| titles.get(&k.canonical()).cloned().unwrap_or_else(|| k.id.clone());
        let mut hidden = 0usize;
        let mut linked_thread_ids: HashSet<&str> = HashSet::new();
        let mut sessions: Vec<RefRow> = Vec::new();
        let mut implementation: Vec<RefRow> = Vec::new();
        for k in links.links_iter(rfd) {
            match k.kind {
                RefKind::Thread => {
                    linked_thread_ids.insert(k.id.as_str());
                }
                RefKind::Space if !reader.can_read_space_str(&k.id) => {
                    hidden = hidden.saturating_add(1);
                }
                RefKind::Session => sessions.push(row(k.clone(), title_of(k))),
                RefKind::Pr | RefKind::Issue => implementation.push(row(k.clone(), title_of(k))),
                _ => {}
            }
        }
        // Single pass over `self.threads` resolves both graph-linked threads and threads whose
        // `linked_rfd_ids` name this RFD, without building an O(N) HashMap over all threads.
        let target_rfd_num = (rfd.kind == RefKind::Rfd && rfd.source == RefSource::Hq)
            .then(|| crate::refs::parse_rfd_number(&rfd.id))
            .flatten()
            .filter(|&n| format!("{n:04}") == rfd.id);
        let mut found_linked = 0usize;
        let mut threads: Vec<&Thread> = Vec::new();
        for t in &self.threads {
            let is_linked =
                !linked_thread_ids.is_empty() && linked_thread_ids.contains(t.id.as_str());
            if is_linked {
                found_linked = found_linked.saturating_add(1);
                if reader.can_read_space_id(&t.space_id) {
                    threads.push(t);
                } else {
                    hidden = hidden.saturating_add(1);
                }
                continue;
            }
            let names = match target_rfd_num {
                Some(want_num) => t
                    .linked_rfd_ids
                    .iter()
                    .any(|id| crate::refs::parse_rfd_number(id) == Some(want_num)),
                None => false,
            };
            if !names {
                continue;
            }
            if reader.can_read_space_id(&t.space_id) {
                threads.push(t);
            } else {
                hidden = hidden.saturating_add(1);
            }
        }
        // Any graph-linked thread id missing from `self.threads` is unreadable -> counts as hidden.
        hidden = hidden.saturating_add(linked_thread_ids.len().saturating_sub(found_linked));

        threads.sort_by(|a, b| b.revision.cmp(&a.revision).then_with(|| a.id.cmp(&b.id)));
        let threads: Vec<RefRow> =
            threads.iter().map(|t| row(thread_key(&t.id), t.subject.clone())).collect();

        let mut actions = Vec::new();
        match threads.first() {
            Some(t) => actions.push(ReaderAction::DiscussInThread { target: t.canonical.clone() }),
            None => actions.push(ReaderAction::StartDiscussion { rfd: rfd.canonical() }),
        }
        if let Some(s) = sessions.first() {
            actions.push(ReaderAction::OpenSession { target: s.canonical.clone() });
        }
        RfdReader {
            rfd: row(rfd.clone(), title_of(rfd)),
            threads,
            sessions,
            implementation,
            feedback: feedback_with_corpus(self, board, rfd, viewer),
            hidden,
            actions,
        }
    }

    /// A thread's back-links to its RFDs and sessions, from the graph and its own record. `None`
    /// when the viewer cannot read the thread.
    pub fn thread_links(
        &self,
        viewer: &Principal,
        thread_id: &str,
        links: &LinkGraph,
        titles: &BTreeMap<String, String>,
    ) -> Option<ThreadLinks> {
        let t = self.threads.iter().find(|t| t.id == thread_id)?;
        let mut reader = SpaceReader::new(self, viewer);
        if !reader.can_read_space_id(&t.space_id) {
            return None;
        }
        let title_of =
            |k: &RefKey| titles.get(&k.canonical()).cloned().unwrap_or_else(|| k.id.clone());
        let me = thread_key(thread_id);
        let mut rfds: BTreeSet<RefKey> = BTreeSet::new();
        let mut sessions: BTreeSet<RefKey> = BTreeSet::new();
        let mut hidden = 0usize;
        let mut thread_by: Option<HashMap<&str, &Thread>> = None;
        for k in links.links_iter(&me) {
            let readable = match k.kind {
                RefKind::Thread => {
                    let map = thread_by.get_or_insert_with(|| {
                        self.threads.iter().map(|th| (th.id.as_str(), th)).collect()
                    });
                    map.get(k.id.as_str()).is_some_and(|th| reader.can_read_space_id(&th.space_id))
                }
                RefKind::Space => reader.can_read_space_str(&k.id),
                _ => true,
            };
            if !readable {
                hidden = hidden.saturating_add(1);
                continue;
            }
            match k.kind {
                RefKind::Rfd => {
                    rfds.insert(k.clone());
                }
                RefKind::Session => {
                    sessions.insert(k.clone());
                }
                _ => {}
            }
        }
        for id in &t.linked_rfd_ids {
            if let Ok(k) = RefKey::new(RefKind::Rfd, RefSource::Hq, id) {
                rfds.insert(k);
            }
        }
        for id in &t.linked_session_ids {
            if let Ok(k) = RefKey::new(RefKind::Session, RefSource::Cmux, id) {
                sessions.insert(k);
            }
        }
        let rfds: Vec<RefRow> = rfds
            .into_iter()
            .map(|k| {
                let t = title_of(&k);
                row(k, t)
            })
            .collect();
        let sessions: Vec<RefRow> = sessions
            .into_iter()
            .map(|k| {
                let t = title_of(&k);
                row(k, t)
            })
            .collect();
        let mut actions = Vec::new();
        if let Some(r) = rfds.first() {
            actions.push(ReaderAction::OpenRfd { target: r.canonical.clone() });
        }
        if let Some(s) = sessions.first() {
            actions.push(ReaderAction::OpenSession { target: s.canonical.clone() });
        }
        Some(ThreadLinks { thread: row(me, t.subject.clone()), rfds, sessions, hidden, actions })
    }
}

// ---------------------------------------------------------------------------------------------
// Search before work
// ---------------------------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Similar {
    pub thread: RefRow,
    pub space_id: String,
    /// Shared tokens over the union, in thousandths.
    pub score: u32,
}

#[inline]
fn is_stop(w: &str) -> bool {
    matches!(
        w,
        "a" | "an"
            | "and"
            | "are"
            | "as"
            | "at"
            | "be"
            | "by"
            | "for"
            | "from"
            | "in"
            | "is"
            | "it"
            | "of"
            | "on"
            | "or"
            | "the"
            | "to"
            | "with"
    )
}

fn tokens(s: &str) -> HashSet<String> {
    s.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
        .filter(|w| !is_stop(w))
        .collect()
}

/// Computes `(shared, have_distinct)` token counts for `subject` against `want` without
/// allocating per-word `String`s or per-thread `HashSet`s on ASCII subjects.
#[inline]
fn ascii_word_bit(b: u8) -> u64 {
    let idx = match b {
        b'a'..=b'z' => b.saturating_sub(b'a'),
        b'0'..=b'9' => 26u8.saturating_add(b.saturating_sub(b'0')),
        _ => 63,
    };
    1u64 << idx
}

struct PreparedWant {
    set: HashSet<String>,
    ascii_words: Vec<String>,
    first_mask: u64,
    len_mask: u64,
}

impl PreparedWant {
    fn new(set: HashSet<String>) -> Self {
        let mut first_mask = 0u64;
        let mut len_mask = 0u64;
        let mut ascii_words = Vec::with_capacity(set.len());
        for w in &set {
            if w.is_ascii()
                && let Some(&b0) = w.as_bytes().first()
            {
                first_mask |= ascii_word_bit(b0);
                let l = w.len().min(63);
                len_mask |= 1u64 << l;
                ascii_words.push(w.clone());
            }
        }
        Self { set, ascii_words, first_mask, len_mask }
    }

    #[inline]
    fn contains_ascii(&self, word: &[u8]) -> bool {
        let Some(&b0) = word.first() else { return false };
        let l = word.len().min(63);
        if (self.first_mask & ascii_word_bit(b0.to_ascii_lowercase())) == 0
            || (self.len_mask & (1u64 << l)) == 0
        {
            return false;
        }
        if self.ascii_words.len() <= 8 {
            return self.ascii_words.iter().any(|w| w.as_bytes().eq_ignore_ascii_case(word));
        }
        if word.len() <= 64 {
            let mut stack = [0u8; 64];
            for (dst, &src) in stack.iter_mut().zip(word) {
                *dst = src.to_ascii_lowercase();
            }
            if let Some(slice) = stack.get(..word.len())
                && let Ok(s) = std::str::from_utf8(slice)
            {
                return self.set.contains(s);
            }
        }
        let lower: String = word.iter().map(|b| b.to_ascii_lowercase() as char).collect();
        self.set.contains(lower.as_str())
    }
}

fn token_overlap(
    subject: &str,
    want: &PreparedWant,
    ascii_buf: &mut String,
    seen_spans: &mut Vec<(usize, usize)>,
    unicode_seen: &mut HashSet<String>,
) -> (usize, usize) {
    if subject.is_ascii() {
        let bytes = subject.as_bytes();
        let len = bytes.len();
        // Fast pass: check if ANY word in `subject` matches `want` before copying/lowercasing or
        // building `seen_spans` (skips ~99% of non-matching threads with zero copies/allocs).
        let mut any_match = false;
        let mut i = 0usize;
        while i < len {
            while i < len && bytes.get(i).is_some_and(|b| !b.is_ascii_alphanumeric()) {
                i = i.saturating_add(1);
            }
            let start = i;
            while i < len && bytes.get(i).is_some_and(u8::is_ascii_alphanumeric) {
                i = i.saturating_add(1);
            }
            if start < i
                && let Some(word) = bytes.get(start..i)
                && want.contains_ascii(word)
            {
                any_match = true;
                break;
            }
        }
        if !any_match {
            return (0, 0);
        }

        ascii_buf.clear();
        ascii_buf.push_str(subject);
        ascii_buf.make_ascii_lowercase();
        seen_spans.clear();
        let lower_bytes = ascii_buf.as_bytes();
        let mut shared = 0usize;
        let mut j = 0usize;
        while j < len {
            while j < len && lower_bytes.get(j).is_some_and(|b| !b.is_ascii_alphanumeric()) {
                j = j.saturating_add(1);
            }
            let start = j;
            while j < len && lower_bytes.get(j).is_some_and(u8::is_ascii_alphanumeric) {
                j = j.saturating_add(1);
            }
            if start == j {
                continue;
            }
            let Some(word) = ascii_buf.get(start..j) else { continue };
            if is_stop(word) {
                continue;
            }
            if seen_spans.iter().any(|&(s, e)| ascii_buf.get(s..e) == Some(word)) {
                continue;
            }
            seen_spans.push((start, j));
            if want.set.contains(word) {
                shared = shared.saturating_add(1);
            }
        }
        return (shared, seen_spans.len());
    }
    unicode_seen.clear();
    let mut shared = 0usize;
    for raw in subject.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()) {
        let lower = raw.to_lowercase();
        if is_stop(&lower) {
            continue;
        }
        let in_want = want.set.contains(lower.as_str());
        if unicode_seen.insert(lower) && in_want {
            shared = shared.saturating_add(1);
        }
    }
    (shared, unicode_seen.len())
}

impl Corpus {
    /// Before posting a `template` with `subject`, the open threads of the same kind the viewer can
    /// read, ranked by token overlap (at least `min_score` thousandths), best first, at most `limit`.
    pub fn search_before_work(
        &self,
        viewer: &Principal,
        template: Template,
        subject: &str,
        min_score: u32,
        limit: usize,
    ) -> Vec<Similar> {
        let want_set = tokens(subject);
        if want_set.is_empty() {
            return Vec::new();
        }
        let want = PreparedWant::new(want_set);
        let want_len = want.set.len();
        let kind = template.root_kind();
        let owner = crate::picker::viewer_owner(viewer, &self.principals);
        let mut team_by: Option<HashMap<&str, &Team>> = None;
        let mut space_by: Option<HashMap<&str, &Space>> = None;
        // Readability is per space: decide each space once, lazily on first candidate hit.
        let mut readable: HashMap<&str, bool> = HashMap::new();
        let mut ascii_buf = String::with_capacity(128);
        let mut seen_spans: Vec<(usize, usize)> = Vec::with_capacity(16);
        let mut unicode_seen: HashSet<String> = HashSet::new();
        let mut out: Vec<Similar> = Vec::new();
        for t in &self.threads {
            if t.root_kind != kind || t.state != ThreadState::Open {
                continue;
            }
            let (shared, have_len) = token_overlap(
                &t.subject,
                &want,
                &mut ascii_buf,
                &mut seen_spans,
                &mut unicode_seen,
            );
            if shared == 0 {
                continue;
            }
            let union = want_len.saturating_add(have_len).saturating_sub(shared);
            let score = u32::try_from(shared.saturating_mul(1000) / union).unwrap_or(u32::MAX);
            if score < min_score {
                continue;
            }
            let ok = *readable.entry(t.space_id.as_str()).or_insert_with(|| {
                let s_map = space_by.get_or_insert_with(|| {
                    self.spaces.iter().map(|s| (s.id.as_str(), s)).collect()
                });
                let t_map = team_by.get_or_insert_with(|| {
                    self.teams.iter().map(|tm| (tm.id.as_str(), tm)).collect()
                });
                s_map.get(t.space_id.as_str()).is_some_and(|s| {
                    t_map
                        .get(s.team_id.as_str())
                        .is_some_and(|team| effective(viewer, owner, team, s).has(Capability::Read))
                })
            });
            if !ok {
                continue;
            }
            out.push(Similar {
                thread: row(thread_key(&t.id), t.subject.clone()),
                space_id: t.space_id.clone(),
                score,
            });
        }
        let cmp = |a: &Similar, b: &Similar| {
            b.score.cmp(&a.score).then_with(|| a.thread.key.id.cmp(&b.thread.key.id))
        };
        if out.len() > limit {
            out.select_nth_unstable_by(limit, cmp);
            out.truncate(limit);
        }
        out.sort_by(cmp);
        out
    }
}
