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

use std::fmt::Write as _;
pub mod ffi;
mod index;
mod scan;

use index::{AliasEntry, HashMap, HashSet, lower_get};
use scan::{
    DASH, HASH, SLASH, SPLAT_DASH, SPLAT_HASH, SPLAT_SLASH, ascii, ascii_bytes_pair, blocks_start,
    continues_ref_list, digits, find_hash, is_alnum, is_name_or_slash, is_not_owner,
    is_utf16_whitespace, is_word, lower_bytes_into, name_shaped_bytes, number_at, pack4,
    parse_pos_u64, repository_shape_bytes, span, to_string, trim_repo_bytes, unit, zero_u16_mask,
};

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

#[derive(Default, Debug)]
struct Chat {
    /// Each number this chat named, with its repositories and where (its row), in reading order.
    known: HashMap<u64, Vec<(RepoId, u32)>>,
    folder: Option<RepoId>,
    /// The repositories it named, each with where it first did: a repository other than the
    /// folder's named before a bare number makes the folder no likelier than it, so the number
    /// stays text.
    named: Vec<(RepoId, u32)>,
    /// Smallest `at` in `named` whose repository differs from `folder` (`O(1)` lookup in
    /// [`Store::resolve_in`]).
    earliest_other: Option<u32>,
    /// Where the text being read is (`Store::observe_at`).
    at: u32,
    /// Dense table indexed by `RepoId` holding the smallest observed PR number (`0` = none yet):
    /// a bare number with fewer digits is no pull request of the folder's (Leo 2026-10-29 of
    /// "#1 / #2" in a chat of #27262).
    smallest: Vec<u64>,
    /// Bumped when what it named changes, so a view redraws only then ([`Store::chat_version`]).
    version: u32,
}

/// A chat's handle ([`Store::chat_id`]): the page asks by it, with no string per call.
pub type ChatId = u32;

#[derive(Debug)]
pub struct Store {
    repos: Vec<String>,
    /// Largest PR/issue number observed for each repository (indexed by `RepoId`, 0 = none seen).
    /// Used to prevent small bare list numbers (`#1`, `#2`) from linking as folder PRs in large
    /// repositories even in brand-new chats that have not named a PR yet.
    repo_largest: Vec<u64>,
    by_lower: HashMap<Box<[u8]>, RepoId>,
    /// Unified lowercase short-name index covering repository names (`cmux-infra`), last dash
    /// parts (`infra`, `hq`), and machine-local home repositories (which take priority so a fork
    /// some reply wrote never takes `cmux` from the person's own).
    aliases: HashMap<Box<[u8]>, AliasEntry>,
    home: HashSet<RepoId>,
    chat_ids: HashMap<String, ChatId>,
    chats: Vec<Chat>,
    dirty: bool,
    /// Scratch for [`Store::observe_in`]: what one text names, kept between texts.
    named: Vec<(usize, RepoId, Option<u64>)>,
    /// Scratch for [`Store::observe_in`]: `#` positions collected during the single SWAR pass.
    hashes: Vec<usize>,
    /// Reusable ASCII scratch buffers to avoid per-token stack zeroing under `opt-level = "z"`.
    scratch_raw: [u8; 256],
    scratch_lower: [u8; 160],
}

impl Default for Store {
    fn default() -> Self {
        Self {
            repos: Vec::new(),
            repo_largest: Vec::new(),
            by_lower: HashMap::default(),
            aliases: HashMap::default(),
            home: HashSet::default(),
            chat_ids: HashMap::default(),
            chats: Vec::new(),
            dirty: false,
            named: Vec::new(),
            hashes: Vec::new(),
            scratch_raw: [0u8; 256],
            scratch_lower: [0u8; 160],
        }
    }
}

/// One `#N` found while scanning, before a bare one is resolved.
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
        self.add_repo_bytes(repo.as_bytes())
    }

    #[inline]
    fn add_repo_bytes(&mut self, repo: &[u8]) -> Option<RepoId> {
        let trimmed = trim_repo_bytes(repo);
        if !repository_shape_bytes(trimmed) {
            return None;
        }
        if let Some(&id) = lower_get(&self.by_lower, trimmed) {
            return Some(id);
        }
        let owned = std::str::from_utf8(trimmed).ok()?.to_owned();
        let lower: Box<[u8]> = trimmed.iter().map(u8::to_ascii_lowercase).collect();
        self.insert_repo(owned, lower)
    }

    #[cold]
    fn insert_repo(&mut self, repo: String, lower: Box<[u8]>) -> Option<RepoId> {
        let id = RepoId::try_from(self.repos.len()).ok()?;
        self.repos.push(repo);
        self.repo_largest.push(0);
        Self::index_aliases(&lower, id, false, &mut self.aliases);
        self.by_lower.insert(lower, id);
        self.dirty = true;
        Some(id)
    }

    /// Adds a repo from UTF-16 code units without allocating when it is ASCII and fits in scratch.
    fn add_repo_units(&mut self, units: &[u16]) -> Option<RepoId> {
        let len = units.len();
        if len <= self.scratch_lower.len() {
            let (raw, lower, _) =
                ascii_bytes_pair(units, &mut self.scratch_raw, &mut self.scratch_lower)?;
            let trimmed = trim_repo_bytes(raw);
            if !repository_shape_bytes(trimmed) {
                return None;
            }
            let trimmed_lower = lower.get(..trimmed.len())?;
            if let Some(&id) = self.by_lower.get(trimmed_lower) {
                return Some(id);
            }
            let owned = std::str::from_utf8(trimmed).ok()?.to_owned();
            let lower_box: Box<[u8]> = trimmed_lower.into();
            return self.insert_repo(owned, lower_box);
        }
        if units.iter().all(|&u| ascii(u).is_some()) {
            let s = to_string(units);
            self.add_repo(&s)
        } else {
            None
        }
    }

    /// A repository this machine has (a folder's remote): its names come before any other's.
    pub fn add_home_repo(&mut self, repo: &str) -> Option<RepoId> {
        let id = self.add_repo(repo)?;
        if self.home.insert(id)
            && let Some(stored) = self.repos.get(id as usize)
        {
            let mut small = [0u8; 48];
            let heap;
            let lower = match lower_bytes_into(stored.as_bytes(), &mut small) {
                Some(b) => b,
                None => {
                    heap = stored.as_bytes().iter().map(u8::to_ascii_lowercase).collect::<Vec<_>>();
                    heap.as_slice()
                }
            };
            Self::index_aliases(lower, id, true, &mut self.aliases);
        }
        Some(id)
    }

    fn index_aliases(
        lower: &[u8],
        id: RepoId,
        is_home: bool,
        aliases: &mut HashMap<Box<[u8]>, AliasEntry>,
    ) {
        let name =
            lower.iter().position(|&b| b == b'/').and_then(|i| lower.get(i + 1..)).unwrap_or(lower);
        let mut add = |key: &[u8], derived: bool| {
            let entry = if let Some(existing) = aliases.get_mut(key) {
                existing
            } else {
                aliases.entry(Box::<[u8]>::from(key)).or_default()
            };
            entry.record(id, is_home, derived);
        };
        if let Some(dash) = name.iter().rposition(|&b| b == b'-')
            && let Some(last) = name.get(dash + 1..)
            && !last.is_empty()
        {
            add(last, true);
        }
        add(name, false);
    }

    /// The one repository a short name names: a repository's own name first (`cmux`), then the
    /// last dash part of one (`hq`); shared or unknown is `None`.
    pub fn alias(&self, name: &str) -> Option<RepoId> {
        lower_get(&self.aliases, name.as_bytes()).and_then(|entry| entry.resolve())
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

    #[inline(always)]
    fn chat_by_name(&self, chat: &str) -> Option<ChatId> {
        self.chat_ids.get(chat).copied()
    }

    #[inline(always)]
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
            state.earliest_other = state
                .named
                .iter()
                .filter(|&&(r, _)| Some(r) != state.folder)
                .map(|&(_, at)| at)
                .min();
            state.version = state.version.wrapping_add(1);
        }
    }

    /// Records that `state` named `repo` at `state.at`.
    #[inline(always)]
    fn note_chat(state: &mut Chat, repo: RepoId) {
        let at = state.at;
        let mut changed = false;
        match state.named.iter_mut().find(|(named, _)| *named == repo) {
            Some(first) if first.1 <= at => {}
            Some(first) => {
                first.1 = at;
                changed = true;
            }
            None => {
                state.named.push((repo, at));
                changed = true;
            }
        }
        if changed {
            if Some(repo) != state.folder {
                state.earliest_other = Some(state.earliest_other.map_or(at, |cur| cur.min(at)));
            }
            state.version = state.version.wrapping_add(1);
        }
    }

    /// Records that `chat` (and so the app) named `repo#number`.
    pub fn remember(&mut self, chat: Option<&str>, repo: RepoId, number: u64) {
        let chat = chat.map(|chat| self.chat_id(chat));
        self.remember_in(chat, repo, number);
    }

    #[inline]
    fn remember_in(&mut self, chat: Option<ChatId>, repo: RepoId, number: u64) {
        if let Some(largest) = self.repo_largest.get_mut(repo as usize)
            && number > *largest
        {
            let old_digits = (*largest).checked_ilog10();
            let new_digits = number.checked_ilog10();
            *largest = number;
            if old_digits != new_digits {
                self.dirty = true;
            }
        }
        let Some(state) = chat.and_then(|chat| self.chats.get_mut(chat as usize)) else { return };
        Self::note_chat(state, repo);
        let at = state.at;
        let idx = repo as usize;
        if idx >= state.smallest.len() {
            state.smallest.resize(idx + 1, 0);
        }
        if let Some(least) = state.smallest.get_mut(idx) {
            if *least == 0 {
                *least = number;
            } else if number < *least {
                *least = number;
                state.version = state.version.wrapping_add(1);
            }
        }
        let list = state.known.entry(number).or_default();
        match list.last() {
            None => {
                list.push((repo, at));
                state.version = state.version.wrapping_add(1);
            }
            Some(&(_, last_at)) if at > last_at => {
                list.push((repo, at));
                state.version = state.version.wrapping_add(1);
            }
            Some(&(last_repo, last_at)) if at == last_at && repo == last_repo => {}
            Some(&(_, last_at)) if at == last_at => {
                let dup =
                    list.iter().rev().take_while(|&&(_, kept)| kept == at).any(|&(r, _)| r == repo);
                if !dup {
                    list.push((repo, at));
                    state.version = state.version.wrapping_add(1);
                }
            }
            Some(_) => {
                let place = list.partition_point(|&(_, kept)| kept <= at);
                let dup = list
                    .get(..place)
                    .unwrap_or(&[])
                    .iter()
                    .rev()
                    .take_while(|&&(_, kept)| kept == at)
                    .any(|&(r, _)| r == repo);
                if !dup {
                    list.insert(place, (repo, at));
                    state.version = state.version.wrapping_add(1);
                }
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
        // Single fused 4-lane SWAR pass collects `github.com/` URLs, `-R`/`--repo` flags, and `#`
        // positions in one scan. `#` references are resolved right after the pass so any repo
        // introduced by a URL or flag later in the same text is already registered.
        let mut named = std::mem::take(&mut self.named);
        let mut hashes = std::mem::take(&mut self.hashes);
        named.clear();
        hashes.clear();

        let mut addr_skip_until = 0usize;
        let mut flag_skip_until = 0usize;
        let (chunks, tail) = text.as_chunks::<4>();
        let mut base = 0usize;
        for &chunk in chunks {
            let w = pack4(chunk);
            let mh = zero_u16_mask(w ^ SPLAT_HASH);
            let md = zero_u16_mask(w ^ SPLAT_DASH);
            let ms = zero_u16_mask(w ^ SPLAT_SLASH);
            if (mh | md | ms) != 0 {
                if mh != 0 {
                    let first = mh.trailing_zeros() as usize >> 4;
                    if let Some(sub) = chunk.get(first..) {
                        for (off, &u) in sub.iter().enumerate() {
                            if u == HASH {
                                hashes.push(base + first + off);
                            }
                        }
                    }
                }
                if md != 0 {
                    let first = md.trailing_zeros() as usize >> 4;
                    if let Some(sub) = chunk.get(first..) {
                        for (off, &u) in sub.iter().enumerate() {
                            let pos = base + first + off;
                            if u == DASH
                                && pos >= flag_skip_until
                                && (pos == 0 || is_utf16_whitespace(unit(text, pos - 1)))
                            {
                                let next = unit(text, pos + 1);
                                if (next == u16::from(b'R') || next == DASH)
                                    && let Some(next_skip) =
                                        self.try_repo_flag(text, pos, next, &mut named)
                                {
                                    flag_skip_until = next_skip;
                                }
                            }
                        }
                    }
                }
                if ms != 0 {
                    let first = ms.trailing_zeros() as usize >> 4;
                    if let Some(sub) = chunk.get(first..) {
                        for (off, &u) in sub.iter().enumerate() {
                            let pos = base + first + off;
                            if u == SLASH
                                && pos >= 10
                                && pos - 10 >= addr_skip_until
                                && (unit(text, pos - 1) | 0x20) == u16::from(b'm')
                                && unit(text, pos - 4) == u16::from(b'.')
                                && let Some(next_skip) =
                                    self.try_github_address(text, pos - 10, &mut named)
                            {
                                addr_skip_until = next_skip;
                            }
                        }
                    }
                }
            }
            base += 4;
        }
        for (off, &u) in tail.iter().enumerate() {
            let pos = base + off;
            if u == HASH {
                hashes.push(pos);
            } else if u == DASH
                && pos >= flag_skip_until
                && (pos == 0 || is_utf16_whitespace(unit(text, pos - 1)))
            {
                let next = unit(text, pos + 1);
                if (next == u16::from(b'R') || next == DASH)
                    && let Some(next_skip) = self.try_repo_flag(text, pos, next, &mut named)
                {
                    flag_skip_until = next_skip;
                }
            } else if u == SLASH
                && pos >= 10
                && pos - 10 >= addr_skip_until
                && (unit(text, pos - 1) | 0x20) == u16::from(b'm')
                && unit(text, pos - 4) == u16::from(b'.')
                && let Some(next_skip) = self.try_github_address(text, pos - 10, &mut named)
            {
                addr_skip_until = next_skip;
            }
        }

        let mut hash_skip_until = 0usize;
        for &hash_pos in &hashes {
            if hash_pos < hash_skip_until {
                continue;
            }
            let Some((number, end)) = number_at(text, hash_pos) else { continue };
            if let Some(Found::Named { start, repo }) = self.prefix(text, hash_pos) {
                named.push((start, repo, Some(number)));
            }
            hash_skip_until = end;
        }
        if named.len() > 1 {
            named.sort_by_key(|&(start, ..)| start);
        }
        for &(_, repo, number) in &named {
            match number {
                Some(number) => self.remember_in(chat, repo, number),
                None => {
                    if let Some(state) = chat.and_then(|c| self.chats.get_mut(c as usize)) {
                        Self::note_chat(state, repo);
                    }
                }
            }
        }
        self.named = named;
        self.hashes = hashes;
    }

    fn try_github_address(
        &mut self,
        text: &[u16],
        at: usize,
        named: &mut Vec<(usize, RepoId, Option<u64>)>,
    ) -> Option<usize> {
        const HOST_PREFIX: [u8; 10] = *b"github.com";
        let host_slice = text.get(at..at + 10)?;
        for (&c, &want) in host_slice.iter().zip(&HOST_PREFIX) {
            if want == b'.' {
                if c != u16::from(b'.') {
                    return None;
                }
            } else if (c | 0x20) != u16::from(want) {
                return None;
            }
        }
        if at > 0 && (is_word(unit(text, at - 1)) || unit(text, at - 1) == DASH) {
            return Some(at + 11);
        }
        let start = at + 11;
        let mut end = start;
        while end < text.len() && is_name_or_slash(unit(text, end)) {
            end += 1;
        }
        let path_units = span(text, start, end);
        let heap_buf;
        let mut path_len = path_units.len();
        let use_scratch = path_len <= self.scratch_raw.len();
        if use_scratch {
            if let Some(out) = self.scratch_raw.get_mut(..path_len) {
                for (dst, &u) in out.iter_mut().zip(path_units) {
                    *dst = u as u8;
                }
            }
            while path_len > 0 && self.scratch_raw.get(path_len - 1) == Some(&b'.') {
                path_len -= 1;
            }
            heap_buf = String::new();
        } else {
            heap_buf = to_string(path_units);
        }
        let path: &[u8] = if use_scratch {
            self.scratch_raw.get(..path_len).unwrap_or(&[])
        } else {
            heap_buf.trim_end_matches('.').as_bytes()
        };
        let mut parts = path.split(|&b| b == b'/');
        let owner = parts.next().unwrap_or(&[]);
        let repo = parts.next().unwrap_or(&[]);
        if !owner.is_empty() && !repo.is_empty() && !is_not_owner(owner) {
            let pair_len = owner.len() + 1 + repo.len();
            let kind = parts.next();
            let number = parts.next().and_then(parse_pos_u64);
            let number = matches!(kind, Some(b"pull" | b"issues")).then_some(number).flatten();
            let id = if use_scratch {
                let raw = self.scratch_raw.get(..pair_len).unwrap_or(&[]);
                let trimmed = trim_repo_bytes(raw);
                if !repository_shape_bytes(trimmed) {
                    None
                } else if let Some(lower) = lower_bytes_into(trimmed, &mut self.scratch_lower) {
                    if let Some(&existing) = self.by_lower.get(lower) {
                        Some(existing)
                    } else {
                        let owned = std::str::from_utf8(trimmed).ok().map(str::to_owned);
                        let lower_box: Box<[u8]> = lower.into();
                        owned.and_then(|s| self.insert_repo(s, lower_box))
                    }
                } else if let Some(&existing) = lower_get(&self.by_lower, trimmed) {
                    Some(existing)
                } else {
                    let owned = std::str::from_utf8(trimmed).ok().map(str::to_owned);
                    let lower_box: Box<[u8]> = trimmed.iter().map(u8::to_ascii_lowercase).collect();
                    owned.and_then(|s| self.insert_repo(s, lower_box))
                }
            } else {
                let pair_vec =
                    heap_buf.trim_end_matches('.').as_bytes().get(..pair_len).map(<[u8]>::to_vec);
                pair_vec.and_then(|pair| self.add_repo_bytes(&pair))
            };
            if let Some(id) = id {
                named.push((at, id, number));
            }
        }
        Some(end.max(at + 1))
    }

    fn try_repo_flag(
        &mut self,
        text: &[u16],
        pos: usize,
        next: u16,
        named: &mut Vec<(usize, RepoId, Option<u64>)>,
    ) -> Option<usize> {
        if next == u16::from(b'R') {
            let after = pos + 2;
            if after < text.len() && !is_utf16_whitespace(unit(text, after)) {
                return None;
            }
            return Some(self.consume_flag_value(text, pos, after, named));
        }
        if unit(text, pos + 2) == u16::from(b'r')
            && unit(text, pos + 3) == u16::from(b'e')
            && unit(text, pos + 4) == u16::from(b'p')
            && unit(text, pos + 5) == u16::from(b'o')
        {
            let after = pos + 6;
            let sep = unit(text, after);
            if after == text.len() || is_utf16_whitespace(sep) {
                return Some(self.consume_flag_value(text, pos, after, named));
            }
            if sep == u16::from(b'=') {
                let val_start = after + 1;
                let mut val_end = val_start;
                while val_end < text.len() && !is_utf16_whitespace(unit(text, val_end)) {
                    val_end += 1;
                }
                if let Some(id) = self.add_repo_units(span(text, val_start, val_end)) {
                    named.push((pos, id, None));
                }
                return Some(val_end);
            }
        }
        None
    }

    fn consume_flag_value(
        &mut self,
        text: &[u16],
        flag_pos: usize,
        after_flag: usize,
        named: &mut Vec<(usize, RepoId, Option<u64>)>,
    ) -> usize {
        let mut val_start = after_flag;
        while val_start < text.len() && is_utf16_whitespace(unit(text, val_start)) {
            val_start += 1;
        }
        if val_start >= text.len() {
            return val_start;
        }
        let mut val_end = val_start;
        while val_end < text.len() && !is_utf16_whitespace(unit(text, val_end)) {
            val_end += 1;
        }
        if let Some(id) = self.add_repo_units(span(text, val_start, val_end)) {
            named.push((flag_pos, id, None));
        }
        val_end
    }

    /// What the `#` at `hash` was written with; `None` is text.
    #[inline]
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
            let (raw, lower, slashes) = ascii_bytes_pair(
                span(text, start, hash),
                &mut self.scratch_raw,
                &mut self.scratch_lower,
            )?;
            let repo = if slashes > 0 {
                let trimmed = trim_repo_bytes(raw);
                if !repository_shape_bytes(trimmed) {
                    return None;
                }
                let trimmed_lower = lower.get(..trimmed.len())?;
                if let Some(&id) = self.by_lower.get(trimmed_lower) {
                    id
                } else {
                    let owned = std::str::from_utf8(trimmed).ok()?.to_owned();
                    let lower_box: Box<[u8]> = trimmed_lower.into();
                    self.insert_repo(owned, lower_box)?
                }
            } else if raw.first().is_some_and(u8::is_ascii_alphabetic) {
                self.aliases.get(lower).and_then(|e| e.resolve())?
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
            let (raw, lower, slashes) = ascii_bytes_pair(
                span(text, start, hash - 1),
                &mut self.scratch_raw,
                &mut self.scratch_lower,
            )?;
            return match slashes {
                0 => {
                    let starts_alpha = raw.first().is_some_and(u8::is_ascii_alphabetic);
                    match self.aliases.get(lower) {
                        Some(&entry) => match entry.resolve() {
                            Some(repo) if starts_alpha => Some(Found::Named { start, repo }),
                            // Two seen repositories have the name: it names neither, and is no prose word.
                            _ if entry.is_repo_name() => None,
                            // An unknown repository's name (`dev-notes #12`) is text; a prose word ("PR #12") is not a name.
                            _ if name_shaped_bytes(raw) => None,
                            _ => bare,
                        },
                        None if name_shaped_bytes(raw) => None,
                        None => bare,
                    }
                }
                // `owner/repo #12` names one; "and/or #12" is prose.
                1 if repository_shape_bytes(raw)
                    && (self.by_lower.contains_key(lower) || name_shaped_bytes(raw)) =>
                {
                    let trimmed = trim_repo_bytes(raw);
                    if !repository_shape_bytes(trimmed) {
                        return None;
                    }
                    let trimmed_lower = lower.get(..trimmed.len())?;
                    let repo = if let Some(&id) = self.by_lower.get(trimmed_lower) {
                        id
                    } else {
                        let owned = std::str::from_utf8(trimmed).ok()?.to_owned();
                        let lower_box: Box<[u8]> = trimmed_lower.into();
                        self.insert_repo(owned, lower_box)?
                    };
                    Some(Found::Named { start, repo })
                }
                1 => bare,
                _ => None,
            };
        }
        bare
    }

    fn known(&self, repo: &str) -> Option<RepoId> {
        lower_get(&self.by_lower, repo.as_bytes()).copied()
    }

    /// Whether `number` is plausible as a bare `#N` for `repo` given the largest PR/issue number
    /// observed for `repo` across chats. Explicit `owner/repo#N` or a number named in the chat
    /// still links; this only guards folder/fallback linking against small list-item numbers like
    /// `#1` or `#2` in a repository with hundreds or thousands of pull requests.
    #[inline(always)]
    pub fn in_repo_range(&self, repo: RepoId, number: u64) -> bool {
        let largest = self.repo_largest.get(repo as usize).copied().unwrap_or(0);
        largest == 0 || digits(number) + 1 >= digits(largest)
    }

    /// [`Store::in_repo_range`] by repository name (`owner/repo`). Repositories with no observed
    /// PR numbers yet return `true`.
    pub fn in_repo_range_name(&self, repo: &str, number: u64) -> bool {
        self.known(repo).is_none_or(|id| self.in_repo_range(id, number))
    }

    /// Single-pass SWAR scanner invoking `emit` for every reference in `text` without an
    /// intermediate vector. When `resolve_chat` is `Some(cid)`, unresolved bare references are
    /// resolved against `cid` and dropped if still unbound.
    pub(crate) fn scan_text_with(&mut self, text: &[u16], emit: impl FnMut(Link)) {
        self.scan_text_impl(text, None, false, emit);
    }

    fn scan_text_impl(
        &mut self,
        text: &[u16],
        resolve_chat: Option<ChatId>,
        drop_unresolved: bool,
        mut emit: impl FnMut(Link),
    ) {
        let mut cursor = 0usize;
        let mut before: Option<(RepoId, u64, usize)> = None;
        while let Some(hash) = find_hash(text, cursor) {
            let Some((number, end)) = number_at(text, hash) else {
                cursor = hash + 1;
                continue;
            };
            if let Some(found) = self.prefix(text, hash) {
                let (start, mut repo, bare) = match found {
                    Found::Named { start, repo } => {
                        before = Some((repo, number, end));
                        (start, Some(repo), false)
                    }
                    Found::Bare { start } => {
                        let carried = before.filter(|&(_, prev, at)| {
                            continues_ref_list(span(text, at, start))
                                && number.saturating_mul(10) >= prev
                        });
                        if let Some((repo, prev, _)) = carried {
                            // Keep the high-water number so a descending chain (`#1000, #100, #10, #1`)
                            // cannot telescope down to small list-item numbers.
                            before = Some((repo, prev.max(number), end));
                            (start, Some(repo), true)
                        } else {
                            before = None;
                            (start, None, true)
                        }
                    }
                };
                if repo.is_none()
                    && let Some(cid) = resolve_chat
                {
                    repo = self.resolve_in(cid, number, u32::MAX);
                }
                if !drop_unresolved || repo.is_some() {
                    emit(Link { start, end, number, repo, bare });
                }
            }
            cursor = end;
        }
    }

    /// The references in `text`, in order, without a chat's evidence: a named one with its
    /// repository, a bare `#N` with the repository of the reference immediately before it in the
    /// same conjoined list (`cmux-infra #3580 and #3095`) within the same order of magnitude,
    /// else `None` for [`Store::resolve`].
    pub fn scan_text(&mut self, text: &[u16]) -> Vec<Link> {
        let mut out = Vec::new();
        self.scan_text_impl(text, None, false, |link| {
            if out.is_empty() {
                out.reserve(8);
            }
            out.push(link);
        });
        out
    }

    /// The repository a bare `#N` no list named means in `chat`: the one the chat named `N`
    /// with last, else the chat folder's remote when the chat named no other repository and `N`
    /// is in range of the folder's observed PR numbers, else `None` (text). Other chats are no
    /// evidence of which repo a number belongs to.
    pub fn resolve(&self, chat: &str, number: u64) -> Option<RepoId> {
        self.resolve_upto(chat, number, u32::MAX)
    }

    /// [`Store::resolve`] from what the chat named at or before `upto` (the end of the number's
    /// turn: a later turn never changes an earlier one's link).
    pub fn resolve_upto(&self, chat: &str, number: u64, upto: u32) -> Option<RepoId> {
        self.resolve_in(self.chat_by_name(chat)?, number, upto)
    }

    /// [`Store::resolve_upto`] by handle.
    #[inline]
    pub fn resolve_in(&self, chat: ChatId, number: u64, upto: u32) -> Option<RepoId> {
        let state = self.chats.get(chat as usize)?;
        let known = state
            .known
            .get(&number)
            .and_then(|list| list.iter().rev().find(|&&(_, at)| at <= upto));
        if let Some(&(repo, _)) = known {
            return Some(repo);
        }
        if state.earliest_other.is_some_and(|at| at <= upto) {
            return None;
        }
        let folder = state.folder?;
        let least = state.smallest.get(folder as usize).copied().unwrap_or(0);
        let in_range =
            self.in_repo_range(folder, number) && (least == 0 || digits(number) >= digits(least));
        in_range.then_some(folder)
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
            state.earliest_other = None;
            state.smallest.clear();
            state.version = state.version.wrapping_add(1);
        }
    }

    /// The references in `chat`'s `text` that link: [`Store::scan_text`], each bare one left
    /// open [`Store::resolve`]d, and the ones still open dropped.
    pub fn link(&mut self, chat: Option<&str>, text: &[u16]) -> Vec<Link> {
        let chat_id = chat.and_then(|name| self.chat_by_name(name));
        let mut out = Vec::new();
        self.scan_text_impl(text, chat_id, true, |link| {
            if out.is_empty() {
                out.reserve(8);
            }
            out.push(link);
        });
        out
    }

    /// The app-wide part, the repositories seen (their short names name across chats) and each
    /// repository's largest observed PR/issue number when non-zero, one a line.
    pub fn export(&self) -> String {
        let mut out = String::with_capacity(self.repos.len().saturating_mul(28));
        for (i, repo) in self.repos.iter().enumerate() {
            if i > 0 {
                out.push('\n');
            }
            out.push_str(repo);
            let largest = self.repo_largest.get(i).copied().unwrap_or(0);
            if largest > 0 {
                let _ = write!(out, " {largest}");
            }
        }
        out
    }

    /// Adds what [`Store::export`] wrote; a line that is no repository is skipped.
    pub fn import(&mut self, saved: &str) {
        for line in saved.lines() {
            let mut parts = line.split(' ');
            let Some(repo) = parts.next().and_then(|name| self.add_repo(name)) else { continue };
            if let Some(largest) =
                parts.next().and_then(|s| s.parse::<u64>().ok()).filter(|&n| n > 0)
                && let Some(slot) = self.repo_largest.get_mut(repo as usize)
                && largest > *slot
            {
                *slot = largest;
            }
        }
    }
}
