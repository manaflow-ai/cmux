//! A reply's hex ids and agent names: which are commits, which are the chat's own agents and
//! helpers, and which are neither (text).
//!
//! Leo, 2026-12-10, of "went to helper e1719a86" drawn as a GitHub commit link: "this shouldn't be
//! linked to the github then. linking to helpers maybe can be special? idk". Every 7 to 40 hex
//! characters used to link as a commit of the chat's repository. Now a hex word is:
//!
//! - an agent, when it is an id (or its eight-character prefix) or a `HOST/NAME` this chat's tool
//!   results named (`agentId: …`, `session_id: …`, `cmux://agent/<harness>/<id>`), or when a
//!   helper, agent or session word comes right before it ("helper e1719a86");
//! - a commit, when the store saw it as one (a `…/commit/<sha>` address, `owner/repo@sha`, git's
//!   `[branch sha]` line, a commit word before it), or a commit word comes right before it
//!   ("commit", "sha", "head", "merged");
//! - else text.
//!
//! Every check is a hash probe or a look at the few words before the id; nothing touches the
//! network. Spans are UTF-16 units, as in `lib.rs`.

use crate::{Alias, ChatId, MAX_COMMITS, RepoId, Store, ascii, span, unit};

/// What a [`ProseId`] is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IdKind {
    /// A commit, in its repository when the store knows it (else the caller's).
    Commit { repo: Option<RepoId> },
    /// An agent or helper: its index in the store's agents ([`Store::agent`]).
    Agent { agent: u32 },
}

/// An id in a reply's text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ProseId {
    pub start: usize,
    pub end: usize,
    pub kind: IdKind,
}

/// Words that make the hex after them a commit.
const COMMIT_WORDS: &[&str] = &[
    "commit",
    "commits",
    "sha",
    "shas",
    "head",
    "merged",
    "merge",
    "squashed",
    "reverted",
    "revert",
    "rebased",
    "cherry-picked",
    "picked",
    "landed",
    "tip",
    "fixed",
    "fix",
    "pushed",
    "amended",
    "committed",
];
/// Words that make the id after them an agent or helper.
const AGENT_WORDS: &[&str] = &[
    "helper",
    "helpers",
    "agent",
    "agents",
    "subagent",
    "subagents",
    "session",
    "sessions",
    "lane",
    "worker",
    "fork",
    "chat",
    "subsession",
    "chief",
];
/// Keys a tool result names an agent's id with (`agentId: e1719a86…`, `"session_id": "…"`).
const AGENT_KEYS: &[&str] = &[
    "agentid",
    "agent_id",
    "sessionid",
    "session_id",
    "subagent",
    "helper",
    "subsession",
    "session",
];

/// Words before a `HOST/NAME` or a UUID that name a session (`started cmux34/opus-lane`).
const LOOSE_KEYS: &[&str] =
    &["started", "spawned", "created", "name", "id", "resumed", "opened", "to"];
/// The most agent ids the store keeps.
const MAX_AGENTS: usize = 100_000;

/// A character of an id or a `HOST/NAME` token.
fn is_token(c: u16) -> bool {
    ascii(c).is_some_and(|b| {
        b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-' | b'/' | b':' | b'@')
    })
}

/// Lowercase hex, 7 to 40 characters, a digit and a letter among them (`deadbeef`, `1234567` and
/// `facade` are words and numbers).
fn hex_shaped(token: &str) -> bool {
    (7..=40).contains(&token.len())
        && token.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        && token.bytes().any(|b| b.is_ascii_digit())
        && token.bytes().any(|b| b.is_ascii_alphabetic())
}

/// A commit's key: its first seven hex digits.
fn commit_key(sha: &str) -> Option<u32> {
    let head = sha.get(..7)?;
    hex_shaped(sha).then(|| u32::from_str_radix(head, 16).ok()).flatten()
}

/// An id an agent's tool result may name: a letter or digit first, a digit in it, 6 to 200
/// characters (`e1719a86-…`, `cmux34/opus-lane`).
fn id_shaped(token: &str) -> bool {
    (6..=200).contains(&token.len())
        && token.bytes().next().is_some_and(|b| b.is_ascii_alphanumeric())
        && token.bytes().any(|b| b.is_ascii_digit() || b == b'/')
        && !token.contains("://")
}

/// The tokens of `text`: maximal runs of [`is_token`] not after a `#` or `&` (a color, an entity),
/// with trailing `.`, `:` and `/` dropped (the end of a sentence), as `(start, end)`.
fn tokens(text: &[u16]) -> impl Iterator<Item = (usize, usize)> + '_ {
    let mut at = 0;
    std::iter::from_fn(move || {
        while at < text.len() {
            if !is_token(unit(text, at)) {
                at += 1;
                continue;
            }
            let start = at;
            while at < text.len() && is_token(unit(text, at)) {
                at += 1;
            }
            let mut end = at;
            while end > start && matches!(ascii(unit(text, end - 1)), Some(b'.' | b':' | b'/')) {
                end -= 1;
            }
            let glued = start > 0 && matches!(ascii(unit(text, start - 1)), Some(b'#' | b'&'));
            if end > start && !glued {
                return Some((start, end));
            }
        }
        None
    })
}

/// The ASCII text of `units`, lowercase; `None` when it is not ASCII or longer than an id.
fn lower(units: &[u16]) -> Option<String> {
    if units.len() > 256 {
        return None;
    }
    units.iter().map(|&c| ascii(c).map(|b| char::from(b.to_ascii_lowercase()))).collect()
}

/// The words right before `start`, nearest first, lowercase: at most `max`, none past a sentence's
/// end (a line break, `;`, or `.`, `!`, `?` before a space).
fn words_before(text: &[u16], start: usize, max: usize) -> Vec<String> {
    let mut out = Vec::new();
    let mut at = start;
    while out.len() < max {
        // Spaces and the punctuation between a word and its id: "helper `e1719a86`", "(sha: …)",
        // "MERGED #23825 (4c656ea8)".
        while at > 0 {
            match ascii(unit(text, at - 1)) {
                Some(b' ' | b'\t' | b'`' | b'*' | b'(' | b'"' | b'\'' | b'=' | b',' | b'#') => {
                    at -= 1;
                }
                Some(b':') => at -= 1,
                _ => break,
            }
        }
        if at == 0 {
            break;
        }
        let end = at;
        while at > 0
            && ascii(unit(text, at - 1))
                .is_some_and(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        {
            at -= 1;
        }
        if at == end {
            // `.`, `;`, a line break: the sentence ends.
            break;
        }
        match lower(span(text, at, end)) {
            Some(word) => out.push(word),
            None => break,
        }
    }
    out
}

/// What the words before an id say it is: `Some(true)` an agent, `Some(false)` a commit. A SHA in
/// parentheses right after a pull request (`hq#2563 (db0677c6)`) is its commit.
fn context(text: &[u16], start: usize) -> Option<bool> {
    let mut at = start;
    while at > 0 && matches!(ascii(unit(text, at - 1)), Some(b'`')) {
        at -= 1;
    }
    if at >= 2 && unit(text, at - 1) == u16::from(b'(') && unit(text, at - 2) == u16::from(b' ') {
        let mut digit = at - 2;
        while digit > 0 && ascii(unit(text, digit - 1)).is_some_and(|b| b.is_ascii_digit()) {
            digit -= 1;
        }
        if digit < at - 2 && digit > 0 && unit(text, digit - 1) == u16::from(b'#') {
            return Some(false);
        }
    }
    for word in words_before(text, start, 3) {
        if AGENT_WORDS.contains(&word.as_str()) {
            return Some(true);
        }
        if COMMIT_WORDS.contains(&word.as_str()) {
            return Some(false);
        }
    }
    None
}

impl Store {
    /// The id (`owner/repo`-free) of agent `index` ([`IdKind::Agent`]).
    pub fn agent(&self, index: u32) -> &str {
        self.agents.get(index as usize).map_or("", String::as_str)
    }

    /// The index of agent `id` (`key`: its lowercase), added when new; `None` past the cap.
    fn intern_agent(&mut self, id: &str, key: &str) -> Option<u32> {
        if let Some(&index) = self.agent_index.get(key) {
            return Some(index);
        }
        if self.agents.len() >= MAX_AGENTS {
            return None;
        }
        let index = u32::try_from(self.agents.len()).ok()?;
        self.agents.push(id.to_owned());
        self.agent_index.insert(key.to_owned(), index);
        Some(index)
    }

    /// Records commit `sha` (at least its first seven hex digits), of `repo` if known; whether
    /// that changed what the store knows.
    pub fn remember_commit(&mut self, sha: &str, repo: Option<RepoId>) -> bool {
        let Some(key) = commit_key(&sha.to_ascii_lowercase()) else { return false };
        let full = self.commits.len() >= MAX_COMMITS;
        match self.commits.get_mut(&key) {
            Some(kept @ None) if repo.is_some() => {
                *kept = repo;
                self.dirty = true;
                true
            }
            Some(kept) if repo.is_some() && *kept != repo => {
                *kept = None;
                true
            }
            Some(_) => false,
            None if !full => {
                self.commits.insert(key, repo);
                self.dirty = repo.is_some() || self.dirty;
                true
            }
            None => false,
        }
    }

    /// A commit `chat`'s rows named: a reply's ids read again ([`Store::chat_version`]).
    pub(crate) fn commit_in(&mut self, chat: Option<ChatId>, sha: &str, repo: Option<RepoId>) {
        if self.remember_commit(sha, repo)
            && let Some(state) = chat.and_then(|chat| self.chats.get_mut(chat as usize))
        {
            state.version = state.version.wrapping_add(1);
        }
    }

    /// Whether the store saw commit `sha`, and its repository.
    pub fn known_commit(&self, sha: &str) -> Option<Alias> {
        self.commits.get(&commit_key(sha)?).copied()
    }

    /// Records that `chat`'s tool results named agent `id` (an acpmux session id, a helper's id, a
    /// `HOST/NAME`): its whole id and, for a longer hex one, its first eight characters, which is
    /// how a reply writes it.
    pub fn remember_agent(&mut self, chat: ChatId, id: &str) {
        let Some(key) = lower(&id.encode_utf16().collect::<Vec<_>>()) else { return };
        if !id_shaped(&key) {
            return;
        }
        let Some(index) = self.intern_agent(id, &key) else { return };
        let agents = &self.agents;
        let Some(state) = self.chats.get_mut(chat as usize) else { return };
        let prefix = key.get(..8).filter(|prefix| {
            key.len() > 8 && prefix.bytes().all(|b| b.is_ascii_hexdigit()) && !key.contains('/')
        });
        let mut changed = false;
        for key in [Some(key.as_str()), prefix].into_iter().flatten() {
            // A short id a reply wrote ("helper e1719a86") never displaces the whole id a tool
            // result named under it (`agentId: e1719a86f3b24c0d`).
            let fuller =
                |kept: u32| agents.get(kept as usize).is_some_and(|kept| kept.len() > id.len());
            match state.agents.get(key) {
                Some(&kept) if kept == index || fuller(kept) => {}
                _ => {
                    state.agents.insert(key.to_owned(), index);
                    changed = true;
                }
            }
        }
        if changed {
            state.version = state.version.wrapping_add(1);
        }
    }

    /// Reads the commits and agents `text` names into the store (from [`Store::observe_in`]).
    pub(crate) fn observe_ids(&mut self, chat: Option<ChatId>, text: &[u16]) {
        let found: Vec<(usize, usize)> = tokens(text).collect();
        for (start, end) in found {
            let Some(token) = lower(span(text, start, end)) else { continue };
            // `cmux://agent/<harness>/<id>`: tokens stop at no `/`, so it is one.
            if let Some(rest) = token.strip_prefix("cmux://agent/") {
                if let (Some(chat), Some(id)) = (chat, rest.split(['/', '?']).nth(1)) {
                    let id = id.to_owned();
                    self.remember_agent(chat, &id);
                }
                continue;
            }
            // `owner/repo@sha`.
            if let Some((repo, sha)) = token.rsplit_once('@')
                && hex_shaped(sha)
            {
                let repo = self.add_repo(repo);
                self.commit_in(chat, sha, repo);
                continue;
            }
            // git's `[branch abc1234] subject`.
            let bracketed = unit(text, end) == u16::from(b']')
                && start > 0
                && unit(text, start - 1) == u16::from(b' ')
                && words_before(text, start, 1).len() == 1
                && span(text, 0, start).iter().rposition(|&c| c == u16::from(b'[')).is_some_and(
                    |open| !span(text, open, start).iter().any(|&c| c == u16::from(b'\n')),
                );
            if hex_shaped(&token) && (bracketed || context(text, start) == Some(false)) {
                self.commit_in(chat, &token, None);
                continue;
            }
            let Some(chat) = chat else { continue };
            if id_shaped(&token) && Self::agent_key_before(text, start, &token) {
                let id = String::from_utf16_lossy(span(text, start, end));
                self.remember_agent(chat, &id);
            }
        }
    }

    /// Whether a key that names an agent's id comes right before `start` (`agentId: `,
    /// `"session_id": "`, `helper `).
    fn agent_key_before(text: &[u16], start: usize, token: &str) -> bool {
        let words = words_before(text, start, 2);
        let joined = match words.as_slice() {
            [id, kind, ..] if id == "id" => format!("{kind}_id"),
            [word, ..] => word.clone(),
            [] => return false,
        };
        if AGENT_KEYS.contains(&joined.as_str()) {
            return true;
        }
        // Looser words name only what is shaped like a session: `HOST/NAME` or a UUID.
        let session_shaped = token.contains('/')
            || (token.len() >= 32 && token.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-'));
        session_shaped && LOOSE_KEYS.contains(&joined.as_str())
    }

    /// The commits and agents in `chat`'s `text`, in order ([`ids.rs`](self)); a hex word neither
    /// is left out (text).
    pub fn prose_ids(&mut self, chat: Option<ChatId>, text: &[u16]) -> Vec<ProseId> {
        let mut out = Vec::new();
        let found: Vec<(usize, usize)> = tokens(text).collect();
        for (start, end) in found {
            let Some(token) = lower(span(text, start, end)) else { continue };
            let state = chat.and_then(|chat| self.chats.get(chat as usize));
            if let Some(&agent) = state.and_then(|state| state.agents.get(&token)) {
                out.push(ProseId { start, end, kind: IdKind::Agent { agent } });
                continue;
            }
            if let Some((repo, sha)) = token.rsplit_once('@') {
                if hex_shaped(sha) && crate::repository_shape(repo) {
                    let repo = self.add_repo(repo);
                    out.push(ProseId { start, end, kind: IdKind::Commit { repo } });
                }
                continue;
            }
            if !hex_shaped(&token) {
                continue;
            }
            match (context(text, start), self.known_commit(&token)) {
                (Some(true), _) => {
                    if let Some(agent) = self.intern_agent(&token, &token) {
                        out.push(ProseId { start, end, kind: IdKind::Agent { agent } });
                    }
                }
                (_, Some(repo)) => out.push(ProseId { start, end, kind: IdKind::Commit { repo } }),
                (Some(false), None) => {
                    out.push(ProseId { start, end, kind: IdKind::Commit { repo: None } });
                }
                (None, None) => {}
            }
        }
        out
    }
}
