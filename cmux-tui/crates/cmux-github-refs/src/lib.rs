//! The chat's known GitHub references and the linker that reads a reply's `#N` against them.
//!
//! Leo, 2026-12-09, of a reply's "cmux-infra #3580 and #3095" drawn as `cmuxterm-hq#3095`: "this was
//! erroneously marked hq instead of infra"; of `hq#52828` left as text: "idk if we've fixed link
//! guessing yet"; of hq numbers drawn as `cmux#52790`: "like this became cmux instead of cmuxterm-hq
//! for some reason"; and the design: "we ought to have like a known db of github link refernces
//! either per chat or across the app. while making sure it's performance, of course".
//!
//! [`Store`] holds, app-wide, every repository the chats showed (an address, `owner/repo#N`, a
//! command's `-R owner/repo`, the folders' remotes) and every `owner/repo#N` they named, and per chat
//! the numbers that chat named with their repositories. Short names come from the repositories seen,
//! never a list shipped in the app: a repository's own name (`cmux-infra`) and the last dash part
//! of it (`infra`, `hq` of `cmuxterm-hq`). A name two seen repositories share names neither.
//!
//! [`Store::link`] finds `owner/repo#N`, `owner/repo #N`, `name#N`, `name #N` and bare `#N` in a
//! reply. A named one links to the repository of that name, or stays text. A bare `#N` takes, in
//! order: the repository the reference before it in the same sentence named (`cmux-infra #3580 and
//! #3095`), the one this chat named `N` with (latest), the chat folder's remote; with none it stays
//! text. Another chat's numbers are never evidence for a bare `#N`: that is how hq numbers became
//! `cmux#52790` pull requests nobody meant.
//!
//! Text is UTF-16 code units (a JavaScript string's), so spans are the webview's offsets. Every
//! lookup is one hash probe; nothing here touches the network.

use std::collections::HashMap;

pub mod ffi;

/// A repository's index in [`Store::repos`].
pub type RepoId = u32;

/// A reference in a text: `start..end` in UTF-16 units, the number and its repository.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Link {
    pub start: usize,
    pub end: usize,
    pub number: u64,
    /// `None`: a bare `#N` the text did not name (see [`Store::resolve`]).
    pub repo: Option<RepoId>,
    /// Whether the text wrote no repository (`#N`).
    pub bare: bool,
}

/// A short name: the one repository that has it, or `None` when two seen ones share it.
type Alias = Option<RepoId>;

#[derive(Default, Debug)]
struct Chat {
    /// Each number this chat named, with its repositories and where (its row), in reading order.
    known: HashMap<u64, Vec<(RepoId, u32)>>,
    folder: Option<RepoId>,
    /// The repositories it named, each with where it first did: a repository other than the
    /// folder's named before a bare number makes the folder no likelier than it, so the number
    /// stays text.
    named: Vec<(RepoId, u32)>,
    /// Where the text being read is (`Store::observe_at`).
    at: u32,
    /// The smallest number it named in each repository: a bare number with fewer digits is no
    /// pull request of the folder's (Leo 2026-10-29 of "#1 / #2" in a chat of #27262).
    smallest: HashMap<RepoId, u64>,
}

/// The most numbers kept app-wide; past it the store stops growing (a reference still links by
/// its chat's evidence).
const MAX_GLOBAL: usize = 200_000;

#[derive(Default, Debug)]
pub struct Store {
    repos: Vec<String>,
    by_lower: HashMap<String, RepoId>,
    /// A repository's own name (`cmux-infra`), lowercase.
    names: HashMap<String, Alias>,
    /// The last dash part of a name (`infra`, `hq`), lowercase.
    derived: HashMap<String, Alias>,
    /// The same two for this machine's repositories (its folders' remotes): they name first, so a
    /// fork some reply wrote (`someone/cmux#1`) never takes `cmux` from the person's own.
    home_names: HashMap<String, Alias>,
    home_derived: HashMap<String, Alias>,
    home: std::collections::HashSet<RepoId>,
    /// App-wide: each number any chat named, with its repositories.
    global: HashMap<u64, Vec<RepoId>>,
    global_count: usize,
    chats: HashMap<String, Chat>,
    dirty: bool,
}

const HASH: u16 = b'#' as u16;

fn ascii(c: u16) -> Option<u8> {
    u8::try_from(c).ok().filter(u8::is_ascii)
}
fn is_alnum(c: u16) -> bool {
    ascii(c).is_some_and(|b| b.is_ascii_alphanumeric())
}
fn is_word(c: u16) -> bool {
    ascii(c).is_some_and(|b| b.is_ascii_alphanumeric() || b == b'_')
}
/// A character of a repository's (or an owner's) name.
fn is_name(c: u16) -> bool {
    ascii(c).is_some_and(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}
fn is_name_or_slash(c: u16) -> bool {
    is_name(c) || c == u16::from(b'/')
}
/// What a reference never follows: a word, a path or URL (`x.com/#12`), an entity (`&#123;`).
fn blocks_start(c: u16) -> bool {
    is_word(c) || matches!(ascii(c), Some(b'.' | b'/' | b'&' | b'-'))
}
fn is_space(c: u16) -> bool {
    matches!(ascii(c), Some(b' ' | b'\t' | b'\n' | b'\r'))
}

fn to_string(units: &[u16]) -> String {
    String::from_utf16_lossy(units)
}

/// Whether `owner/repo` is shaped like one: one slash, both parts start with a letter or digit.
fn repository_shape(token: &str) -> bool {
    let mut parts = token.split('/');
    let (Some(owner), Some(repo), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    let starts = |s: &str| s.bytes().next().is_some_and(|b| b.is_ascii_alphanumeric());
    starts(owner)
        && starts(repo)
        && owner.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
        && repo.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

/// A word with a letter and a dash, underscore, dot or digit (`dev-notes`, `v2_tools`): a
/// repository's name, where "PR", "issue" and "and" are prose.
fn name_shaped(token: &str) -> bool {
    token.bytes().any(|b| b.is_ascii_alphabetic())
        && token.bytes().any(|b| matches!(b, b'-' | b'_' | b'.' | b'0'..=b'9'))
}

/// Whether `between` ends a sentence or a list: a line break, a semicolon, or `.`, `!`, `?` before a
/// space.
fn breaks_sentence(between: &[u16]) -> bool {
    between.iter().enumerate().any(|(at, &c)| match ascii(c) {
        Some(b'\n' | b';') => true,
        Some(b'.' | b'!' | b'?') => between.get(at + 1).is_none_or(|&next| is_space(next)),
        _ => false,
    })
}

/// The number after the `#` at `hash`, and where it ends: 1 to 10 digits, no leading zero, not
/// glued to a word after it.
fn number_at(text: &[u16], hash: usize) -> Option<(u64, usize)> {
    let mut end = hash + 1;
    let first = ascii(*text.get(end)?)?;
    if !(b'1'..=b'9').contains(&first) {
        return None;
    }
    let mut number = 0u64;
    while let Some(digit) = text.get(end).and_then(|&c| ascii(c)).filter(u8::is_ascii_digit) {
        if end - hash > 10 {
            return None;
        }
        number = number * 10 + u64::from(digit - b'0');
        end += 1;
    }
    if text.get(end).is_some_and(|&c| is_word(c)) {
        return None;
    }
    Some((number, end))
}

/// One `#N` found by [`scan`], before a bare one is resolved.
#[derive(Debug)]
enum Found {
    /// The text named its repository (`owner/repo#N`, a known short name).
    Named { start: usize, repo: RepoId },
    /// `#N` alone (or after a prose word: "PR #12").
    Bare { start: usize },
}

impl Store {
    pub fn new() -> Self {
        Self::default()
    }

    /// The repository of an id.
    pub fn repo(&self, id: RepoId) -> &str {
        &self.repos[id as usize]
    }

    /// Whether the app-wide part changed since the last call (it is worth saving).
    pub fn take_dirty(&mut self) -> bool {
        std::mem::take(&mut self.dirty)
    }

    /// The id of `owner/repo`, adding it (and its short names) when new.
    pub fn add_repo(&mut self, repo: &str) -> Option<RepoId> {
        let repo = repo.trim_end_matches('.').trim_end_matches(".git");
        if !repository_shape(repo) {
            return None;
        }
        let lower = repo.to_ascii_lowercase();
        if let Some(&id) = self.by_lower.get(&lower) {
            return Some(id);
        }
        let id = RepoId::try_from(self.repos.len()).ok()?;
        self.repos.push(repo.to_owned());
        self.by_lower.insert(lower, id);
        let (names, derived) = (&mut self.names, &mut self.derived);
        Self::index(&self.repos[id as usize], id, names, derived);
        self.dirty = true;
        Some(id)
    }

    /// A repository this machine has (a folder's remote): its names come before any other's.
    pub fn add_home_repo(&mut self, repo: &str) -> Option<RepoId> {
        let id = self.add_repo(repo)?;
        if self.home.insert(id) {
            let (names, derived) = (&mut self.home_names, &mut self.home_derived);
            Self::index(&self.repos[id as usize], id, names, derived);
        }
        Some(id)
    }

    fn index(
        repo: &str,
        id: RepoId,
        names: &mut HashMap<String, Alias>,
        derived: &mut HashMap<String, Alias>,
    ) {
        let lower = repo.to_ascii_lowercase();
        let name = &lower[lower.find('/').map_or(0, |at| at + 1)..];
        let add = |map: &mut HashMap<String, Alias>, key: &str| {
            map.entry(key.to_owned()).and_modify(|alias| *alias = None).or_insert(Some(id));
        };
        if let Some(dash) = name.rfind('-').filter(|&at| at + 1 < name.len()) {
            add(derived, &name[dash + 1..]);
        }
        add(names, name);
    }

    /// Whether `name` is a repository name two repositories share (it names neither).
    fn shared(&self, name: &str) -> bool {
        let key = name.to_ascii_lowercase();
        self.home_names.contains_key(&key) || self.names.contains_key(&key)
    }

    /// The one repository a short name names: a repository's own name first (`cmux`), then the
    /// last dash part of one (`hq`); shared or unknown is `None`.
    pub fn alias(&self, name: &str) -> Option<RepoId> {
        let key = name.to_ascii_lowercase();
        [&self.home_names, &self.home_derived, &self.names, &self.derived]
            .into_iter()
            .find_map(|map| map.get(&key))
            .copied()
            .flatten()
    }

    /// Sets a chat's folder remote (`owner/repo`), or none.
    pub fn set_folder(&mut self, chat: &str, folder: Option<&str>) {
        let id = folder.and_then(|repo| self.add_home_repo(repo));
        self.chats.entry(chat.to_owned()).or_default().folder = id;
    }

    /// Records that `chat` named `repo`.
    fn note(&mut self, chat: Option<&str>, repo: RepoId) {
        let Some(chat) = chat else { return };
        let state = self.chats.entry(chat.to_owned()).or_default();
        let at = state.at;
        match state.named.iter_mut().find(|(named, _)| *named == repo) {
            Some(first) => first.1 = first.1.min(at),
            None => state.named.push((repo, at)),
        }
    }

    /// Records that `chat` (and so the app) named `repo#number`.
    pub fn remember(&mut self, chat: Option<&str>, repo: RepoId, number: u64) {
        self.note(chat, repo);
        let push = |list: &mut Vec<RepoId>| {
            if list.last() == Some(&repo) {
                return false;
            }
            list.retain(|&kept| kept != repo);
            list.push(repo);
            true
        };
        if let Some(chat) = chat {
            let state = self.chats.entry(chat.to_owned()).or_default();
            let at = state.at;
            let least = state.smallest.entry(repo).or_insert(number);
            *least = (*least).min(number);
            let list = state.known.entry(number).or_default();
            if !list.contains(&(repo, at)) {
                let place = list.partition_point(|&(_, kept)| kept <= at);
                list.insert(place, (repo, at));
            }
        }
        if self.global_count < MAX_GLOBAL || self.global.contains_key(&number) {
            let list = self.global.entry(number).or_default();
            let was = list.len();
            if push(list) {
                self.global_count += list.len() - was;
                self.dirty = true;
            }
        }
    }

    /// Reads what `text` names into the store: github.com addresses (with their pull request or
    /// issue number), `-R owner/repo`, `owner/repo#N` and a known short name's `name#N`. A bare
    /// `#N` is not evidence of anything.
    pub fn observe(&mut self, chat: Option<&str>, text: &[u16]) {
        self.observe_at(chat, text, u32::MAX);
    }

    /// [`Store::observe`] of the text at `at` in the chat (its row), so a bare number reads only
    /// what was named up to its own turn ([`Store::resolve_upto`]).
    pub fn observe_at(&mut self, chat: Option<&str>, text: &[u16], at: u32) {
        if let Some(chat) = chat {
            self.chats.entry(chat.to_owned()).or_default().at = at;
        }
        // What the text names, in its own order, so its last word on a number is the one kept.
        let mut named: Vec<(usize, RepoId, Option<u64>)> = Vec::new();
        self.observe_addresses(text, &mut named);
        self.observe_repo_flags(text, &mut named);
        for (found, number, _) in self.scan(text) {
            if let Found::Named { start, repo } = found {
                named.push((start, repo, Some(number)));
            }
        }
        named.sort_by_key(|&(start, ..)| start);
        for (_, repo, number) in named {
            match number {
                Some(number) => self.remember(chat, repo, number),
                None => self.note(chat, repo),
            }
        }
    }

    fn observe_addresses(&mut self, text: &[u16], named: &mut Vec<(usize, RepoId, Option<u64>)>) {
        const HOST: &[u8] = b"github.com/";
        let mut at = 0;
        while at + HOST.len() <= text.len() {
            if !text[at..at + HOST.len()]
                .iter()
                .zip(HOST)
                .all(|(&c, &b)| ascii(c).map(|a| a.to_ascii_lowercase()) == Some(b))
            {
                at += 1;
                continue;
            }
            if at > 0 && (is_word(text[at - 1]) || text[at - 1] == u16::from(b'-')) {
                at += HOST.len();
                continue;
            }
            let start = at + HOST.len();
            let mut end = start;
            while end < text.len() && is_name_or_slash(text[end]) {
                end += 1;
            }
            let path = to_string(&text[start..end]);
            let path = path.trim_end_matches('.');
            let mut parts = path.split('/');
            let (owner, repo) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""));
            let owned = !owner.is_empty()
                && !repo.is_empty()
                && !NOT_OWNERS.contains(&owner.to_ascii_lowercase().as_str());
            if let Some(id) = owned.then(|| self.add_repo(&format!("{owner}/{repo}"))).flatten() {
                let kind = parts.next();
                let number = parts.next().and_then(|n| n.parse::<u64>().ok()).filter(|&n| n > 0);
                let number = matches!(kind, Some("pull" | "issues")).then_some(number).flatten();
                named.push((at, id, number));
            }
            at = end.max(at + 1);
        }
    }

    fn observe_repo_flags(&mut self, text: &[u16], named: &mut Vec<(usize, RepoId, Option<u64>)>) {
        let text = to_string(text);
        // Byte offsets, not UTF-16: only their order against the text's other names matters, and
        // a flag's value is ASCII after whatever came before it, so order holds.
        let mut words = text
            .split_whitespace()
            .map(|word| (word.as_ptr() as usize - text.as_ptr() as usize, word));
        while let Some((start, word)) = words.next() {
            let value = match word {
                "-R" | "--repo" => words.next().map(|(_, value)| value),
                _ => word.strip_prefix("--repo="),
            };
            if let Some(id) = value.and_then(|repo| self.add_repo(repo)) {
                named.push((start, id, None));
            }
        }
    }

    /// Every `#N` in `text` with what it was written with, in order. An `owner/repo` written out is
    /// added to the store.
    fn scan(&mut self, text: &[u16]) -> Vec<(Found, u64, usize)> {
        let mut out = Vec::new();
        let mut hash = 0;
        while hash < text.len() {
            if text[hash] != HASH {
                hash += 1;
                continue;
            }
            let Some((number, end)) = number_at(text, hash) else {
                hash += 1;
                continue;
            };
            if let Some(found) = self.prefix(text, hash) {
                out.push((found, number, end));
            }
            hash = end;
        }
        out
    }

    /// What the `#` at `hash` was written with; `None` is text.
    fn prefix(&mut self, text: &[u16], hash: usize) -> Option<Found> {
        let walk_back = |from: usize| {
            let mut start = from;
            while start > 0 && is_name_or_slash(text[start - 1]) {
                start -= 1;
            }
            start
        };
        let bounded = |start: usize| start == 0 || !blocks_start(text[start - 1]);
        let bare =
            (hash == 0 || !blocks_start(text[hash - 1])).then_some(Found::Bare { start: hash });
        // Glued: `owner/repo#N`, `name#N`.
        if hash > 0 && is_name_or_slash(text[hash - 1]) {
            let start = walk_back(hash);
            if !bounded(start) || !is_alnum(text[start]) {
                return None;
            }
            let token = to_string(&text[start..hash]);
            let repo = if token.contains('/') {
                self.add_repo(&token)?
            } else if token.bytes().next().is_some_and(|b| b.is_ascii_alphabetic()) {
                self.alias(&token)?
            } else {
                return None;
            };
            return Some(Found::Named { start, repo });
        }
        // Spaced: `owner/repo #N`, `name #N`; a name never ends in a dot ("e.g. #12").
        let space = u16::from(b' ');
        if hash >= 2
            && text[hash - 1] == space
            && is_name_or_slash(text[hash - 2])
            && text[hash - 2] != u16::from(b'.')
        {
            let start = walk_back(hash - 1);
            if !bounded(start) || !is_alnum(text[start]) {
                return bare;
            }
            let token = to_string(&text[start..hash - 1]);
            return match token.matches('/').count() {
                0 => match token
                    .bytes()
                    .next()
                    .filter(u8::is_ascii_alphabetic)
                    .and_then(|_| self.alias(&token))
                {
                    Some(repo) => Some(Found::Named { start, repo }),
                    // Two seen repositories have the name: it names neither, and is no prose word.
                    None if self.shared(&token) => None,
                    // An unknown repository's name (`dev-notes #12`) is text; a prose word ("PR #12") is not a name.
                    None if name_shaped(&token) => None,
                    None => bare,
                },
                // `owner/repo #12` names one; "and/or #12" is prose.
                1 if repository_shape(&token)
                    && (self.known(&token).is_some() || name_shaped(&token)) =>
                {
                    self.add_repo(&token).map(|repo| Found::Named { start, repo })
                }
                1 => bare,
                _ => None,
            };
        }
        bare
    }

    fn known(&self, repo: &str) -> Option<RepoId> {
        self.by_lower.get(&repo.to_ascii_lowercase()).copied()
    }

    /// The references in `text`, in order, without a chat's evidence: a named one with its
    /// repository, a bare `#N` with the repository the reference before it in the same sentence
    /// or list named (`cmux-infra #3580 and #3095`), else `None` for [`Store::resolve`].
    pub fn scan_text(&mut self, text: &[u16]) -> Vec<Link> {
        let found = self.scan(text);
        let mut out = Vec::with_capacity(found.len());
        let mut before: Option<(RepoId, usize)> = None;
        for (found, number, end) in found {
            let (start, repo, bare) = match found {
                Found::Named { start, repo } => (start, Some(repo), false),
                Found::Bare { start } => (
                    start,
                    before
                        .filter(|&(_, at)| !breaks_sentence(&text[at..start]))
                        .map(|(repo, _)| repo),
                    true,
                ),
            };
            if let Some(repo) = repo {
                before = Some((repo, end));
            }
            out.push(Link { start, end, number, repo, bare });
        }
        out
    }

    /// The repository a bare `#N` no sentence named means in `chat`: the one the chat named `N`
    /// with last, else the chat folder's remote when the chat named no other repository, else
    /// `None` (text). Other chats are no evidence.
    pub fn resolve(&self, chat: &str, number: u64) -> Option<RepoId> {
        self.resolve_upto(chat, number, u32::MAX)
    }

    /// [`Store::resolve`] from what the chat named at or before `upto` (the end of the number's
    /// turn: a later turn never changes an earlier one's link).
    pub fn resolve_upto(&self, chat: &str, number: u64, upto: u32) -> Option<RepoId> {
        let state = self.chats.get(chat)?;
        let known = state
            .known
            .get(&number)
            .and_then(|list| list.iter().rev().find(|&&(_, at)| at <= upto));
        if let Some(&(repo, _)) = known {
            return Some(repo);
        }
        let elsewhere =
            state.named.iter().any(|&(repo, at)| at <= upto && Some(repo) != state.folder);
        let digits = |n: u64| n.checked_ilog10().unwrap_or(0);
        let in_range = |folder: &RepoId| {
            state.smallest.get(folder).is_none_or(|&least| digits(number) >= digits(least))
        };
        state.folder.filter(|folder| !elsewhere && in_range(folder))
    }

    /// Forgets what `chat` named (its rows are read again), keeping its folder.
    pub fn forget_chat(&mut self, chat: &str) {
        if let Some(state) = self.chats.get_mut(chat) {
            state.known.clear();
            state.named.clear();
            state.smallest.clear();
        }
    }

    /// The references in `chat`'s `text` that link: [`Store::scan_text`], each bare one left
    /// open [`Store::resolve`]d, and the ones still open dropped.
    pub fn link(&mut self, chat: Option<&str>, text: &[u16]) -> Vec<Link> {
        let mut out = self.scan_text(text);
        for link in &mut out {
            if link.repo.is_none() {
                link.repo = chat.and_then(|chat| self.resolve(chat, link.number));
            }
        }
        out.retain(|link| link.repo.is_some());
        out
    }

    /// The app-wide part, compactly: one line per repository, `owner/repo` then its numbers.
    pub fn export(&self) -> String {
        let mut numbers: Vec<Vec<u64>> = vec![Vec::new(); self.repos.len()];
        for (&number, repos) in &self.global {
            for &repo in repos {
                numbers[repo as usize].push(number);
            }
        }
        let mut out = String::new();
        for (repo, mut list) in self.repos.iter().zip(numbers) {
            list.sort_unstable();
            out.push_str(repo);
            for number in list {
                out.push(' ');
                out.push_str(&number.to_string());
            }
            out.push('\n');
        }
        out
    }

    /// Adds what [`Store::export`] wrote; a line it cannot read is skipped.
    pub fn import(&mut self, saved: &str) {
        for line in saved.lines() {
            let mut words = line.split(' ');
            let Some(repo) = words.next().and_then(|repo| self.add_repo(repo)) else { continue };
            for number in words.filter_map(|word| word.parse::<u64>().ok()).filter(|&n| n > 0) {
                self.remember(None, repo, number);
            }
        }
    }
}

/// github.com's own pages, whose first segment is not an owner (`github.com/login/device`).
const NOT_OWNERS: &[&str] = &[
    "about",
    "apps",
    "codespaces",
    "collections",
    "contact",
    "customer-stories",
    "enterprise",
    "enterprises",
    "explore",
    "features",
    "issues",
    "join",
    "login",
    "logout",
    "marketplace",
    "new",
    "notifications",
    "orgs",
    "organizations",
    "pricing",
    "pulls",
    "search",
    "security",
    "settings",
    "site",
    "sponsors",
    "topics",
    "trending",
    "users",
];
