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

use std::hash::{BuildHasherDefault, Hasher};

/// The store's maps: keys are short names and numbers the store made, not an attacker's choice
/// of collisions, and SipHash was most of a chat's first read in wasm.
type HashMap<K, V> = std::collections::HashMap<K, V, BuildHasherDefault<Fx>>;
type HashSet<K> = std::collections::HashSet<K, BuildHasherDefault<Fx>>;

/// rustc's FxHash: one multiply per word.
#[derive(Default, Clone, Copy)]
struct Fx(u64);

impl Hasher for Fx {
    fn write(&mut self, bytes: &[u8]) {
        for chunk in bytes.chunks(8) {
            let mut word = [0u8; 8];
            for (byte, &value) in word.iter_mut().zip(chunk) {
                *byte = value;
            }
            self.write_u64(u64::from_le_bytes(word));
        }
    }
    fn write_u8(&mut self, n: u8) {
        self.write_u64(u64::from(n));
    }
    fn write_u32(&mut self, n: u32) {
        self.write_u64(u64::from(n));
    }
    fn write_u64(&mut self, n: u64) {
        self.0 = (self.0.rotate_left(5) ^ n).wrapping_mul(0x51_7c_c1_b7_27_22_0a_95);
    }
    fn write_usize(&mut self, n: usize) {
        self.write_u64(n as u64);
    }
    fn finish(&self) -> u64 {
        self.0
    }
}

pub mod ffi;
mod ids;

pub use ids::{IdKind, ProseId};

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
    /// The index (in the text's links) of the first link of its sentence or list: the links of one
    /// group are one list (`PRs: #1, #2 and #3`), which a bare `#N` reads together
    /// ([`Store::resolve_group`]).
    pub group: u32,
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
    /// Bumped when what it named changes, so a view redraws only then ([`Store::chat_version`]).
    version: u32,
    /// For each repository and digit count, the distinct numbers it named, each where it first did
    /// (reading order), for [`Store::dominant`]: a bare number in a chat that names one repository's
    /// numbers of its length (`#69996` in a chat of `cmux#7xxxx`) is that repository's.
    tally: Vec<(u32, RepoId, u32)>,
    /// The agents and helpers this chat's tool results named (`ids.rs`): each key (an id, its
    /// eight-character prefix, a `HOST/NAME`, lowercase) to its index in [`Store::agents`].
    pub(crate) agents: HashMap<String, u32>,
}

/// A chat's handle ([`Store::chat_id`]): the page asks by it, with no string per call.
pub type ChatId = u32;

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
    home: HashSet<RepoId>,
    chat_ids: HashMap<String, ChatId>,
    chats: Vec<Chat>,
    dirty: bool,
    /// Scratch for [`Store::observe_in`]: what one text names, kept between texts.
    named: Vec<(usize, RepoId, Option<u64>)>,
    /// App-wide, every number any chat named with a repository: the one repository, or `None` when
    /// two share it. A bare number reads it only for a repository the chat itself names
    /// ([`Store::resolve_in`]), so another chat's numbers never pick a repository on their own.
    global: HashMap<u64, Alias>,
    /// App-wide, the commits seen (`ids.rs`), by their first seven hex digits: their repository,
    /// or `None` (not known, or two share the prefix).
    pub(crate) commits: HashMap<u32, Alias>,
    /// App-wide, every agent or helper id the chats' tool results named (`ids.rs`).
    pub(crate) agents: Vec<String>,
    /// Each of them by its lowercase.
    pub(crate) agent_index: HashMap<String, u32>,
}

/// The most numbers the app-wide part keeps (each a few bytes saved; a coordinator chat names a few
/// thousand a month).
const MAX_GLOBAL: usize = 50_000;
/// The most commits the app-wide part keeps.
pub(crate) const MAX_COMMITS: usize = 50_000;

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

/// The unit at `at`, or NUL past the end: NUL is no name, word or `#`, so a scanner reads it as a
/// break, and no index can panic.
fn unit(text: &[u16], at: usize) -> u16 {
    text.get(at).copied().unwrap_or(0)
}

/// `text[start..end]`, or empty when that is out of range.
fn span(text: &[u16], start: usize, end: usize) -> &[u16] {
    text.get(start..end).unwrap_or(&[])
}

fn to_string(units: &[u16]) -> String {
    String::from_utf16_lossy(units)
}

/// A name's units (ASCII: [`is_name_or_slash`]) as a `&str` in `buf`, with no allocation; `None`
/// past `buf`'s length, longer than any `owner/repo`.
fn ascii_token<'a>(units: &[u16], buf: &'a mut [u8; 160]) -> Option<&'a str> {
    let out = buf.get_mut(..units.len())?;
    for (byte, &unit) in out.iter_mut().zip(units) {
        *byte = ascii(unit)?;
    }
    std::str::from_utf8(out).ok()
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
/// `map[key.to_ascii_lowercase()]`, allocating only for a key with an uppercase letter.
fn lower_get<'a, V>(map: &'a HashMap<String, V>, key: &str) -> Option<&'a V> {
    if key.bytes().any(|b| b.is_ascii_uppercase()) {
        map.get(&key.to_ascii_lowercase())
    } else {
        map.get(key)
    }
}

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
        self.repos.get(id as usize).map_or("", String::as_str)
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
        if let Some(id) = self.known(repo) {
            return Some(id);
        }
        let lower = repo.to_ascii_lowercase();
        let id = RepoId::try_from(self.repos.len()).ok()?;
        self.repos.push(repo.to_owned());
        self.by_lower.insert(lower, id);
        Self::index(repo, id, &mut self.names, &mut self.derived);
        self.dirty = true;
        Some(id)
    }

    /// A repository this machine has (a folder's remote): its names come before any other's.
    pub fn add_home_repo(&mut self, repo: &str) -> Option<RepoId> {
        let id = self.add_repo(repo)?;
        if self.home.insert(id) {
            let (names, derived) = (&mut self.home_names, &mut self.home_derived);
            if let Some(repo) = self.repos.get(id as usize) {
                Self::index(repo, id, names, derived);
            }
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
        let name = lower.split_once('/').map_or(lower.as_str(), |(_, name)| name);
        let add = |map: &mut HashMap<String, Alias>, key: &str| {
            map.entry(key.to_owned()).and_modify(|alias| *alias = None).or_insert(Some(id));
        };
        if let Some((_, last)) = name.rsplit_once('-').filter(|(_, last)| !last.is_empty()) {
            add(derived, last);
        }
        add(names, name);
    }

    /// Whether `name` is a repository name two repositories share (it names neither).
    fn shared(&self, name: &str) -> bool {
        lower_get(&self.home_names, name).is_some() || lower_get(&self.names, name).is_some()
    }

    /// The one repository a short name names: a repository's own name first (`cmux`), then the
    /// last dash part of one (`hq`); shared or unknown is `None`.
    pub fn alias(&self, name: &str) -> Option<RepoId> {
        [&self.home_names, &self.home_derived, &self.names, &self.derived]
            .into_iter()
            .find_map(|map| lower_get(map, name))
            .copied()
            .flatten()
    }

    /// The handle of the chat called `chat`, made the first time.
    pub fn chat_id(&mut self, chat: &str) -> ChatId {
        if let Some(&id) = self.chat_ids.get(chat) {
            return id;
        }
        let id = ChatId::try_from(self.chats.len()).unwrap_or(ChatId::MAX);
        self.chats.push(Chat::default());
        self.chat_ids.insert(chat.to_owned(), id);
        id
    }

    fn chat_by_name(&self, chat: &str) -> Option<ChatId> {
        self.chat_ids.get(chat).copied()
    }

    fn state(&mut self, chat: ChatId) -> Option<&mut Chat> {
        self.chats.get_mut(chat as usize)
    }

    /// How many times what `chat` named changed: equal numbers, the same links.
    pub fn chat_version(&self, chat: ChatId) -> u32 {
        self.chats.get(chat as usize).map_or(0, |state| state.version)
    }

    /// How many repositories the store knows: short names change only when it grows.
    pub fn repo_count(&self) -> usize {
        self.repos.len()
    }

    /// Sets a chat's folder remote (`owner/repo`), or none.
    pub fn set_folder(&mut self, chat: &str, folder: Option<&str>) {
        let id = self.chat_id(chat);
        self.set_folder_id(id, folder);
    }

    /// [`Store::set_folder`] by handle.
    pub fn set_folder_id(&mut self, chat: ChatId, folder: Option<&str>) {
        let repo = folder.and_then(|repo| self.add_home_repo(repo));
        if let Some(state) = self.state(chat)
            && state.folder != repo
        {
            state.folder = repo;
            state.version = state.version.wrapping_add(1);
        }
    }

    /// Records that `chat` named `repo`.
    fn note(&mut self, chat: Option<ChatId>, repo: RepoId) {
        let Some(state) = chat.and_then(|chat| self.state(chat)) else { return };
        let at = state.at;
        match state.named.iter_mut().find(|(named, _)| *named == repo) {
            Some(first) if first.1 <= at => {}
            Some(first) => {
                first.1 = at;
                state.version = state.version.wrapping_add(1);
            }
            None => {
                state.named.push((repo, at));
                state.version = state.version.wrapping_add(1);
            }
        }
    }

    /// Records that `chat` (and so the app) named `repo#number`.
    pub fn remember(&mut self, chat: Option<&str>, repo: RepoId, number: u64) {
        let chat = chat.map(|chat| self.chat_id(chat));
        self.remember_in(chat, repo, number);
    }

    fn remember_in(&mut self, chat: Option<ChatId>, repo: RepoId, number: u64) {
        self.note(chat, repo);
        let full = self.global.len() >= MAX_GLOBAL;
        match self.global.get_mut(&number) {
            Some(alias) if *alias != Some(repo) && alias.is_some() => {
                *alias = None;
                self.dirty = true;
            }
            Some(_) => {}
            None if !full => {
                self.global.insert(number, Some(repo));
                self.dirty = true;
            }
            None => {}
        }
        if let Some(state) = chat.and_then(|chat| self.state(chat)) {
            let at = state.at;
            let least = state.smallest.entry(repo).or_insert(number);
            if number < *least {
                *least = number;
                state.version = state.version.wrapping_add(1);
            }
            let list = state.known.entry(number).or_default();
            if !list.iter().any(|&(named, _)| named == repo) {
                state.tally.push((at, repo, digits(number)));
            }
            if !list.contains(&(repo, at)) {
                let place = list.partition_point(|&(_, kept)| kept <= at);
                list.insert(place, (repo, at));
                state.version = state.version.wrapping_add(1);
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
        let chat = chat.map(|chat| self.chat_id(chat));
        self.observe_in(chat, text, at);
    }

    /// [`Store::observe_at`] by handle.
    pub fn observe_in(&mut self, chat: Option<ChatId>, text: &[u16], at: u32) {
        if let Some(state) = chat.and_then(|chat| self.state(chat)) {
            state.at = at;
        }
        // What the text names, in its own order, so its last word on a number is the one kept.
        let mut named = std::mem::take(&mut self.named);
        named.clear();
        self.observe_addresses(chat, text, &mut named);
        self.observe_repo_flags(text, &mut named);
        self.observe_ids(chat, text);
        let mut hash = 0;
        while let Some(at) =
            span(text, hash, text.len()).iter().position(|&c| c == HASH).map(|at| at + hash)
        {
            hash = at + 1;
            let Some((number, end)) = number_at(text, at) else { continue };
            if let Some(Found::Named { start, repo }) = self.prefix(text, at) {
                named.push((start, repo, Some(number)));
            }
            hash = end;
        }
        if named.len() > 1 {
            named.sort_by_key(|&(start, ..)| start);
        }
        for &(_, repo, number) in &named {
            match number {
                Some(number) => self.remember_in(chat, repo, number),
                None => self.note(chat, repo),
            }
        }
        self.named = named;
    }

    fn observe_addresses(
        &mut self,
        chat_of_text: Option<ChatId>,
        text: &[u16],
        named: &mut Vec<(usize, RepoId, Option<u64>)>,
    ) {
        const HOST: &[u8] = b"github.com/";
        let mut at = 0;
        while at + HOST.len() <= text.len() {
            // Most units are no `g`: one comparison each.
            if unit(text, at) | 0x20 != u16::from(b'g') {
                at += 1;
                continue;
            }
            if !span(text, at, at + HOST.len())
                .iter()
                .zip(HOST)
                .all(|(&c, &b)| ascii(c).map(|a| a.to_ascii_lowercase()) == Some(b))
            {
                at += 1;
                continue;
            }
            if at > 0 && (is_word(unit(text, at - 1)) || unit(text, at - 1) == u16::from(b'-')) {
                at += HOST.len();
                continue;
            }
            let start = at + HOST.len();
            let mut end = start;
            while end < text.len() && is_name_or_slash(unit(text, end)) {
                end += 1;
            }
            let path = to_string(span(text, start, end));
            let path = path.trim_end_matches('.');
            let mut parts = path.split('/');
            let (owner, repo) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""));
            let owned = !owner.is_empty()
                && !repo.is_empty()
                && !NOT_OWNERS.split(' ').any(|not| not.eq_ignore_ascii_case(owner));
            if let Some(id) = owned.then(|| self.add_repo(&format!("{owner}/{repo}"))).flatten() {
                let kind = parts.next();
                if kind == Some("commit")
                    && let Some(sha) = parts.clone().next()
                {
                    self.commit_in(chat_of_text, sha, Some(id));
                }
                let number = parts.next().and_then(|n| n.parse::<u64>().ok()).filter(|&n| n > 0);
                let number = matches!(kind, Some("pull" | "issues")).then_some(number).flatten();
                named.push((at, id, number));
            }
            at = end.max(at + 1);
        }
    }

    fn observe_repo_flags(&mut self, text: &[u16], named: &mut Vec<(usize, RepoId, Option<u64>)>) {
        let dash = u16::from(b'-');
        if !text
            .windows(2)
            .any(|pair| matches!(pair, &[first, second] if first == dash && (second == u16::from(b'R') || second == dash)))
        {
            return;
        }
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
            if unit(text, hash) != HASH {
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
            while start > 0 && is_name_or_slash(unit(text, start - 1)) {
                start -= 1;
            }
            start
        };
        let bounded = |start: usize| start == 0 || !blocks_start(unit(text, start - 1));
        let bare = (hash == 0 || !blocks_start(unit(text, hash - 1)))
            .then_some(Found::Bare { start: hash });
        // Glued: `owner/repo#N`, `name#N`.
        if hash > 0 && is_name_or_slash(unit(text, hash - 1)) {
            let start = walk_back(hash);
            if !bounded(start) || !is_alnum(unit(text, start)) {
                return None;
            }
            let mut buf = [0; 160];
            let token = ascii_token(span(text, start, hash), &mut buf)?;
            let repo = if token.contains('/') {
                self.add_repo(token)?
            } else if token.bytes().next().is_some_and(|b| b.is_ascii_alphabetic()) {
                self.alias(token)?
            } else {
                return None;
            };
            return Some(Found::Named { start, repo });
        }
        // Spaced: `owner/repo #N`, `name #N`; a name never ends in a dot ("e.g. #12").
        let space = u16::from(b' ');
        if hash >= 2
            && unit(text, hash - 1) == space
            && is_name_or_slash(unit(text, hash - 2))
            && unit(text, hash - 2) != u16::from(b'.')
        {
            let start = walk_back(hash - 1);
            if !bounded(start) || !is_alnum(unit(text, start)) {
                return bare;
            }
            let mut buf = [0; 160];
            let token = ascii_token(span(text, start, hash - 1), &mut buf)?;
            return match token.matches('/').count() {
                0 => match token
                    .bytes()
                    .next()
                    .filter(u8::is_ascii_alphabetic)
                    .and_then(|_| self.alias(token))
                {
                    Some(repo) => Some(Found::Named { start, repo }),
                    // Two seen repositories have the name: it names neither, and is no prose word.
                    None if self.shared(token) => None,
                    // An unknown repository's name (`dev-notes #12`) is text; a prose word ("PR #12") is not a name.
                    None if name_shaped(token) => None,
                    None => bare,
                },
                // `owner/repo #12` names one; "and/or #12" is prose.
                1 if repository_shape(token)
                    && (self.known(token).is_some() || name_shaped(token)) =>
                {
                    self.add_repo(token).map(|repo| Found::Named { start, repo })
                }
                1 => bare,
                _ => None,
            };
        }
        bare
    }

    fn known(&self, repo: &str) -> Option<RepoId> {
        lower_get(&self.by_lower, repo).copied()
    }

    /// The references in `text`, in order, without a chat's evidence: a named one with its
    /// repository, a bare `#N` with the repository the reference before it in the same sentence
    /// or list named (`cmux-infra #3580 and #3095`), else `None` for [`Store::resolve`].
    pub fn scan_text(&mut self, text: &[u16]) -> Vec<Link> {
        let found = self.scan(text);
        let mut out = Vec::with_capacity(found.len());
        let mut before: Option<(RepoId, usize)> = None;
        // Where the last link ended, and its group.
        let mut last: Option<(usize, u32)> = None;
        for (found, number, end) in found {
            let (start, repo, bare) = match found {
                Found::Named { start, repo } => (start, Some(repo), false),
                Found::Bare { start } => (
                    start,
                    before
                        .filter(|&(_, at)| !breaks_sentence(span(text, at, start)))
                        .map(|(repo, _)| repo),
                    true,
                ),
            };
            if let Some(repo) = repo {
                before = Some((repo, end));
            }
            let index = u32::try_from(out.len()).unwrap_or(u32::MAX);
            let group = match last {
                Some((at, group)) if !breaks_sentence(span(text, at, start)) => group,
                _ => index,
            };
            last = Some((end, group));
            out.push(Link { start, end, number, repo, bare, group });
        }
        out
    }

    /// The repository a bare `#N` no sentence named means in `chat` ([`Store::resolve_group`] with
    /// no list around it).
    pub fn resolve(&self, chat: &str, number: u64) -> Option<RepoId> {
        self.resolve_upto(chat, number, u32::MAX)
    }

    /// [`Store::resolve`] from what the chat named at or before `upto` (the end of the number's
    /// turn: a later turn never changes an earlier one's link).
    pub fn resolve_upto(&self, chat: &str, number: u64, upto: u32) -> Option<RepoId> {
        self.resolve_in(self.chat_by_name(chat)?, number, upto)
    }

    /// [`Store::resolve_upto`] by handle.
    pub fn resolve_in(&self, chat: ChatId, number: u64, upto: u32) -> Option<RepoId> {
        self.resolve_group(chat, number, &[], upto)
    }

    /// The repository a bare `#N` means in `chat`, with `siblings` the other bare numbers of its
    /// list (`PRs: #69996, #77946 and #76550`). In order:
    ///
    /// 1. The repository this chat named `N` with last.
    /// 2. The one repository this chat named the list's other numbers with: a list is one
    ///    repository's (Leo 2026-12-10, of five of six numbers left as text: "this is weird that a
    ///    lot of numbers weren't linked").
    /// 3. The one repository any chat named `N` with (the app-wide part), when this chat names that
    ///    repository too.
    /// 4. The chat folder's remote, when the chat named no other repository and `N` is as long as
    ///    its numbers the chat named.
    /// 5. The repository this chat names numbers of `N`'s length in, when it is at least four in
    ///    five of them ([`Store::dominant`]).
    ///
    /// Else `None` (text): a number is never bound to a repository the chat does not name.
    pub fn resolve_group(
        &self,
        chat: ChatId,
        number: u64,
        siblings: &[u64],
        upto: u32,
    ) -> Option<RepoId> {
        let state = self.chats.get(chat as usize)?;
        if let Some(repo) = self.named_with(state, number, upto) {
            return Some(repo);
        }
        let mut agreed: Option<RepoId> = None;
        for &sibling in siblings.iter().filter(|&&sibling| sibling != number).take(64) {
            match (self.named_with(state, sibling, upto), agreed) {
                (Some(repo), None) => agreed = Some(repo),
                (Some(repo), Some(seen)) if repo != seen => {
                    agreed = None;
                    break;
                }
                _ => {}
            }
        }
        if agreed.is_some() {
            return agreed;
        }
        if let Some(Some(repo)) = self.global.get(&number).copied()
            && (state.folder == Some(repo)
                || state.named.iter().any(|&(named, at)| named == repo && at <= upto))
        {
            return Some(repo);
        }
        let elsewhere =
            state.named.iter().any(|&(repo, at)| at <= upto && Some(repo) != state.folder);
        let in_range = |folder: &RepoId| {
            state.smallest.get(folder).is_none_or(|&least| digits(number) >= digits(least))
        };
        if let Some(folder) = state.folder.filter(|folder| !elsewhere && in_range(folder)) {
            return Some(folder);
        }
        Self::dominant(state, digits(number), upto)
    }

    /// The repository this chat named `number` with last, up to `upto`.
    fn named_with(&self, state: &Chat, number: u64, upto: u32) -> Option<RepoId> {
        state
            .known
            .get(&number)
            .and_then(|list| list.iter().rev().find(|&&(_, at)| at <= upto))
            .map(|&(repo, _)| repo)
    }

    /// The repository of at least four in five of the distinct numbers of `digits` digits the chat
    /// named up to `upto`, and at least three of them (two numbers are too few to call a chat's own). One pass over what the chat named: a chat names
    /// a few hundred numbers, and a draw resolves only the bare ones nothing else named.
    fn dominant(state: &Chat, digits: u32, upto: u32) -> Option<RepoId> {
        const SLOTS: usize = 8;
        let mut counts: [(RepoId, u32); SLOTS] = [(0, 0); SLOTS];
        let mut used = 0;
        let mut total = 0u32;
        for &(at, repo, length) in &state.tally {
            if at > upto || length != digits {
                continue;
            }
            total += 1;
            match counts.iter_mut().take(used).find(|(kept, _)| *kept == repo) {
                Some((_, count)) => *count += 1,
                None if used < SLOTS => {
                    if let Some(slot) = counts.get_mut(used) {
                        *slot = (repo, 1);
                    }
                    used += 1;
                }
                // Nine repositories with numbers of one length: none is the chat's.
                None => return None,
            }
        }
        let (repo, count) = counts.iter().take(used).copied().max_by_key(|&(_, count)| count)?;
        (count >= 3 && count * 5 >= total * 4).then_some(repo)
    }

    /// Forgets what `chat` named (its rows are read again), keeping its folder.
    pub fn forget_chat(&mut self, chat: &str) {
        if let Some(id) = self.chat_by_name(chat) {
            self.forget_in(id);
        }
    }

    /// [`Store::forget_chat`] by handle.
    pub fn forget_in(&mut self, chat: ChatId) {
        if let Some(state) = self.state(chat) {
            state.known.clear();
            state.named.clear();
            state.smallest.clear();
            state.tally.clear();
            state.agents.clear();
            state.version = state.version.wrapping_add(1);
        }
    }

    /// The references in `chat`'s `text` that link: [`Store::scan_text`], each bare one left
    /// open resolved with its list ([`Store::resolve_group`]), and the ones still open dropped.
    pub fn link(&mut self, chat: Option<&str>, text: &[u16]) -> Vec<Link> {
        let mut out = self.scan_text(text);
        let chat = chat.and_then(|chat| self.chat_by_name(chat));
        let resolved: Vec<Option<RepoId>> = out
            .iter()
            .map(|link| {
                if link.repo.is_some() {
                    return link.repo;
                }
                let siblings: Vec<u64> = out
                    .iter()
                    .filter(|other| other.group == link.group && other.bare && other.repo.is_none())
                    .map(|other| other.number)
                    .collect();
                chat.and_then(|chat| self.resolve_group(chat, link.number, &siblings, u32::MAX))
            })
            .collect();
        for (link, repo) in out.iter_mut().zip(resolved) {
            link.repo = repo;
        }
        out.retain(|link| link.repo.is_some());
        out
    }

    /// The app-wide part, one repository a line: `owner/repo`, then the numbers only it was named
    /// with and its commits (`@abc1234`), space separated.
    pub fn export(&self) -> String {
        let mut numbers: Vec<Vec<u64>> = vec![Vec::new(); self.repos.len()];
        for (&number, alias) in &self.global {
            if let Some(list) = alias.and_then(|repo| numbers.get_mut(repo as usize)) {
                list.push(number);
            }
        }
        let mut commits: Vec<Vec<u32>> = vec![Vec::new(); self.repos.len()];
        for (&prefix, alias) in &self.commits {
            if let Some(list) = alias.and_then(|repo| commits.get_mut(repo as usize)) {
                list.push(prefix);
            }
        }
        let mut out = String::new();
        for ((repo, numbers), commits) in self.repos.iter().zip(&mut numbers).zip(&mut commits) {
            use std::fmt::Write;
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str(repo);
            numbers.sort_unstable();
            for number in numbers.iter() {
                let _ = write!(out, " {number}");
            }
            commits.sort_unstable();
            for prefix in commits.iter() {
                let _ = write!(out, " @{prefix:07x}");
            }
        }
        out
    }

    /// Adds what [`Store::export`] wrote (an older store's lines hold the repository alone); what is
    /// no repository, number or commit is skipped.
    pub fn import(&mut self, saved: &str) {
        for line in saved.lines() {
            let mut words = line.split(' ');
            let Some(repo) = self.add_repo(words.next().unwrap_or("")) else { continue };
            for word in words {
                if let Some(prefix) = word.strip_prefix('@') {
                    if let Ok(key) = u32::from_str_radix(prefix, 16)
                        && self.commits.len() < MAX_COMMITS
                    {
                        self.commits.insert(key, Some(repo));
                    }
                } else if let Some(number) = word.parse::<u64>().ok().filter(|&n| n > 0) {
                    self.remember_in(None, repo, number);
                }
            }
        }
    }
}

/// How many digits `n` has, less one.
fn digits(n: u64) -> u32 {
    n.checked_ilog10().unwrap_or(0)
}

/// github.com's own pages, whose first segment is not an owner (`github.com/login/device`).
const NOT_OWNERS: &str = "about apps codespaces collections contact customer-stories enterprise enterprises \
    explore features issues join login logout marketplace new notifications orgs \
    organizations pricing pulls search security settings site sponsors topics trending users";
