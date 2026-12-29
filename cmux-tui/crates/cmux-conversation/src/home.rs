//! `home-inbox` (capability `home-inbox-v1`): the Home list as one person
//! sees it, derived once here so every view (the native Messages view, the
//! Channels page, the CLI) shows the same rows. A read model, not state: it
//! adds facts to the owner's summaries (kind, display name, unread count,
//! preview, a Chief's live state) and orders them (pins first, then newest
//! activity). Views keep only layout.

use std::borrow::Cow;
use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use cmux_message_preview::{MessagePreview, Words};
use serde::{Deserialize, Serialize};

use crate::types::{AgentClass, Message, Part, Participant, ParticipantKind, Summary, WorkStatus};

/// The name of a Chief with no name of its own.
pub const CHIEF_NAME: &str = "Chief";

/// Most characters of a row's preview.
pub const PREVIEW_CHARS: usize = 200;

/// What a conversation is to the person.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum HomeKind {
    /// A direct conversation with one Chief.
    Chief,
    /// A direct conversation with one other participant.
    Direct,
    /// A titled conversation of several participants, or a titled later
    /// conversation with the same one participant as an older direct one.
    Channel,
    /// An untitled conversation of several participants.
    Group,
}

/// A Chief's live state, for its direct conversation's row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ChiefState {
    /// It types now, or its last message reports work that runs.
    Working,
    /// Its last message waits for the person (a question, an approval).
    Waiting,
    Idle,
}

/// The person's own list state of a conversation (kept beside it by the
/// owner: `conversation-inbox-state-v1`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct HomeListState {
    pub pin_position: Option<u64>,
    pub pinned: bool,
    pub marked_unread: bool,
}

/// What the projection reads besides the summaries.
#[derive(Debug, Default)]
pub struct HomeInboxInput<'a> {
    /// The person (`user_local`, `user_<id>`).
    pub me: &'a str,
    /// The person's pins and marks by conversation id.
    pub states: HashMap<String, HomeListState>,
    /// Current Chief names by participant id (the Chief registry): a Chief's
    /// direct conversation shows the Chief's name, not the title it was made
    /// with.
    pub chief_names: BTreeMap<String, String>,
    /// Participants typing now, by conversation id.
    pub typing: HashMap<String, Vec<String>>,
    /// Authors of agent runs that run now (not stale), by conversation id.
    pub running: HashMap<String, Vec<String>>,
    /// Deleted Chiefs (the registry's tombstones): a deleted Chief's direct
    /// conversation leaves the list, on every device that reads it, as Delete
    /// Chief promises.
    pub deleted_chiefs: BTreeSet<String>,
    /// The words a preview says for a table or pictures alone, in the
    /// person's language ([`Words::for_locale`]).
    pub preview_words: Words,
}

/// One row of the Home list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HomeRow {
    pub id: String,
    /// `local` (this daemon's conversations) or `cloud` (the person's Cloud
    /// inbox, through the daemon's lease).
    pub owner: &'static str,
    pub kind: HomeKind,
    /// The row's display name: a Chief's current name for its direct
    /// conversation, else the title, else the other participants' names.
    pub name: String,
    /// Messages after the person's read cursor (0 when the person wrote the
    /// last one).
    pub unread: u64,
    /// The last message's time (a deleted one too), else `updated_at`.
    pub activity_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_author: Option<String>,
    /// The Chief of a `chief` row.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub chief: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub chief_state: Option<ChiefState>,
    pub pinned: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pin_position: Option<u64>,
    pub marked_unread: bool,
    /// The person muted it (a Cloud mute; local conversations have none):
    /// a view does not count its unread messages.
    pub muted: bool,
}

fn participant<'s>(summary: &'s Summary, id: &str) -> Option<&'s Participant> {
    summary.participants.iter().find(|participant| participant.id == id)
}

/// The sole participant other than `me`, or `None` when there are zero or two+.
#[inline(always)]
pub(crate) fn sole_other<'s>(summary: &'s Summary, me: &str) -> Option<&'s Participant> {
    let mut found: Option<&'s Participant> = None;
    for participant in &summary.participants {
        if participant.id != me {
            if found.is_some() {
                return None;
            }
            found = Some(participant);
        }
    }
    found
}

/// An agent of class `mux`, or an agent the Chief registry knows (an adopted
/// Chief keeps its participant record).
#[inline(always)]
fn is_chief_participant(participant: &Participant, input: &HomeInboxInput<'_>) -> bool {
    participant.kind == ParticipantKind::Agent
        && (participant.agent_class == Some(AgentClass::Mux)
            || (!input.chief_names.is_empty()
                && input.chief_names.contains_key(participant.id.as_str())))
}

/// A deleted Chief's direct conversation (the one Delete Chief says leaves the
/// list): not in the list. Its channels and groups stay, with their history.
#[inline(always)]
pub(crate) fn is_deleted_chiefs_direct_flag(
    summary: &Summary,
    input: &HomeInboxInput<'_>,
    is_channel: bool,
) -> bool {
    if is_channel || input.deleted_chiefs.is_empty() {
        return false;
    }
    sole_other(summary, input.me).is_some_and(|one| input.deleted_chiefs.contains(one.id.as_str()))
}

/// Prefix of `s` containing at most `max_chars` Unicode scalar values, with an O(1)
/// fast path whenever `s.len() <= max_chars`.
#[inline]
fn truncate_chars_str(s: &str, max_chars: usize) -> &str {
    if s.len() <= max_chars {
        return s;
    }
    match s.char_indices().nth(max_chars) {
        Some((byte_idx, _)) => s.get(..byte_idx).unwrap_or(s),
        None => s,
    }
}

/// Truncates `s` in place to at most `max_chars` Unicode scalar values.
#[inline]
fn truncate_chars_in_place(s: &mut String, max_chars: usize) {
    if s.len() <= max_chars {
        return;
    }
    if let Some((byte_idx, _)) = s.char_indices().nth(max_chars) {
        s.truncate(byte_idx);
    }
}

/// Most characters of a Markdown message the preview reads: a table's header
/// and the first lines fit well inside, and a long reply costs no more.
const PREVIEW_SOURCE_CHARS: usize = 4096;

fn attachment_preview(message: &Message) -> Option<String> {
    let mut out = String::new();
    for part in &message.parts {
        let Part::Attachment { name, .. } = part else { continue };
        if !out.is_empty() {
            out.push_str(", ");
        }
        out.push_str(name);
    }
    if out.is_empty() {
        return None;
    }
    truncate_chars_in_place(&mut out, PREVIEW_CHARS);
    Some(out)
}

/// The text a row previews: the text parts, else the file names; nothing
/// for a deleted message. `markdown` (an agent's text, [`is_markdown`]): its
/// words, never its syntax ([`MessagePreview`]): a table by its columns, a
/// link by its label, pictures alone by their count, in `words`.
pub fn preview_of(message: &Message, markdown: bool, words: &Words) -> Option<String> {
    if message.retracted_at.is_some() {
        return None;
    }
    let mut first_text: Option<&str> = None;
    let mut joined: Option<String> = None;
    let sep = if markdown { "\n" } else { " " };
    for part in &message.parts {
        let Part::Text { text, .. } = part else { continue };
        match (&mut first_text, &mut joined) {
            (None, None) => first_text = Some(text.as_str()),
            (Some(first), None) => {
                let mut buf = String::with_capacity(
                    first.len().saturating_add(sep.len()).saturating_add(text.len()),
                );
                buf.push_str(first);
                buf.push_str(sep);
                buf.push_str(text);
                joined = Some(buf);
            }
            (_, Some(buf)) => {
                buf.push_str(sep);
                buf.push_str(text);
            }
        }
    }
    let raw: Cow<'_, str> = match (joined, first_text) {
        (Some(buf), _) => Cow::Owned(buf),
        (None, Some(s)) => Cow::Borrowed(s),
        (None, None) => return attachment_preview(message),
    };
    if markdown {
        let head = truncate_chars_str(&raw, PREVIEW_SOURCE_CHARS);
        let mut flat = MessagePreview::new(head).text(words);
        let trimmed = flat.trim();
        if trimmed.is_empty() {
            return attachment_preview(message);
        }
        if trimmed.len() == flat.len() {
            truncate_chars_in_place(&mut flat, PREVIEW_CHARS);
            return Some(flat);
        }
        return Some(truncate_chars_str(trimmed, PREVIEW_CHARS).to_owned());
    }
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return attachment_preview(message);
    }
    Some(truncate_chars_str(trimmed, PREVIEW_CHARS).to_owned())
}

/// Whether `message`'s text is Markdown, as the apps read it (`HomeMapping`):
/// an agent's text without mentions. A person's text stays as typed.
pub fn is_markdown(summary: &Summary, message: &Message) -> bool {
    participant(summary, &message.author).is_some_and(|p| p.kind == ParticipantKind::Agent)
        && !message.parts.iter().any(|part| match part {
            Part::Text { runs: Some(runs), .. } => runs.iter().any(|run| run.mention.is_some()),
            _ => false,
        })
}

fn last_work(message: &Message) -> Option<WorkStatus> {
    message.parts.iter().find_map(|part| match part {
        Part::Work { status, .. } => Some(*status),
        _ => None,
    })
}

/// The Home rows of `summaries` for `input.me`, in list order: pinned rows
/// by pin position, then the rest by newest activity; ties by id.
pub fn home_inbox(summaries: &[Summary], input: &HomeInboxInput<'_>) -> Vec<HomeRow> {
    let is_channel = channels_mask(summaries.iter(), summaries.len(), input.me);
    let has_states = !input.states.is_empty();
    let mut keyed: Vec<(SortKey<'_>, usize)> = Vec::with_capacity(summaries.len());
    for (idx, summary) in summaries.iter().enumerate() {
        let ch = is_channel.get(idx).copied().unwrap_or(false);
        if is_deleted_chiefs_direct_flag(summary, input, ch) {
            continue;
        }
        let state = if has_states {
            input.states.get(&summary.id).copied().unwrap_or_default()
        } else {
            HomeListState::default()
        };
        keyed.push((
            SortKey::new(
                state.pinned,
                state.pin_position.filter(|_| state.pinned),
                activity_of(summary),
                &summary.id,
            ),
            idx,
        ));
    }
    keyed.sort_unstable_by(|a, b| a.0.cmp_list(&b.0).then_with(|| a.1.cmp(&b.1)));
    let mut rows = Vec::with_capacity(keyed.len());
    for (_, idx) in keyed {
        if let Some(summary) = summaries.get(idx) {
            let ch = is_channel.get(idx).copied().unwrap_or(false);
            rows.push(build_row_with_channel(summary, input, ch));
        }
    }
    rows
}

/// Computes a positional `Vec<bool>` marking which summaries are promoted to channels
/// (second+ titled conversation with the same single participant). Zero `String` clones
/// and O(1) index lookup in callers that already hold the slice.
pub(crate) fn channels_mask<'s>(
    summaries: impl Iterator<Item = &'s Summary>,
    len_hint: usize,
    me: &str,
) -> Vec<bool> {
    let mut mask = vec![false; len_hint];
    let mut oldest_by_member: HashMap<&'s str, (usize, &'s Summary)> =
        HashMap::with_capacity(len_hint.min(256));
    for (idx, summary) in summaries.enumerate() {
        let Some(one) = sole_other(summary, me) else { continue };
        match oldest_by_member.entry(one.id.as_str()) {
            std::collections::hash_map::Entry::Vacant(slot) => {
                slot.insert((idx, summary));
            }
            std::collections::hash_map::Entry::Occupied(mut slot) => {
                let (prev_idx, prev) = *slot.get();
                let summary_older =
                    summary.created_at.cmp(&prev.created_at).then_with(|| summary.id.cmp(&prev.id))
                        == Ordering::Less;
                if summary_older {
                    if !prev.title.is_empty()
                        && let Some(flag) = mask.get_mut(prev_idx)
                    {
                        *flag = true;
                    }
                    slot.insert((idx, summary));
                } else if !summary.title.is_empty()
                    && let Some(flag) = mask.get_mut(idx)
                {
                    *flag = true;
                }
            }
        }
    }
    mask
}

/// The row's time: the last message's (a deleted one too), else `updated_at`.
#[inline(always)]
pub(crate) fn activity_of(summary: &Summary) -> &str {
    summary
        .last_message
        .as_ref()
        .map_or(summary.updated_at.as_str(), |last| last.created_at.as_str())
}

/// One conversation's Home row when the caller knows its `channels` set.
pub(crate) fn build_row(
    summary: &Summary,
    input: &HomeInboxInput<'_>,
    channels: &HashSet<String>,
) -> HomeRow {
    let is_channel = !channels.is_empty() && channels.contains(summary.id.as_str());
    build_row_with_channel(summary, input, is_channel)
}

/// One conversation's Home row with precomputed `is_channel` bit.
pub(crate) fn build_row_with_channel(
    summary: &Summary,
    input: &HomeInboxInput<'_>,
    is_channel: bool,
) -> HomeRow {
    let me = input.me;
    let sole = sole_other(summary, me);
    let direct = sole.is_some() && !is_channel;
    let chief_participant =
        if direct { sole.filter(|p| is_chief_participant(p, input)) } else { None };
    let chief = chief_participant.map(|p| p.id.as_str());
    let kind = match (direct, chief.is_some(), summary.title.is_empty()) {
        (true, true, _) => HomeKind::Chief,
        (true, false, _) => HomeKind::Direct,
        (false, _, false) => HomeKind::Channel,
        (false, _, true) => HomeKind::Group,
    };
    let name = chief
        .and_then(|id| input.chief_names.get(id).filter(|name| !name.is_empty()).cloned())
        .or_else(|| (!summary.title.is_empty()).then(|| summary.title.clone()))
        .unwrap_or_else(|| {
            // A participant with no name is left out: an id is never a name.
            if let Some(p) = sole {
                if !p.display_name.is_empty() {
                    return p.display_name.clone();
                }
                return if chief.is_some() { CHIEF_NAME.to_string() } else { String::new() };
            }
            let mut joined = String::new();
            for p in &summary.participants {
                if p.id == me {
                    continue;
                }
                let piece = if !p.display_name.is_empty() {
                    p.display_name.as_str()
                } else if chief == Some(p.id.as_str()) {
                    CHIEF_NAME
                } else {
                    continue;
                };
                if !joined.is_empty() {
                    joined.push_str(", ");
                }
                joined.push_str(piece);
            }
            joined
        });
    let last = summary.last_message.as_ref();
    let mut cursor = summary.read_cursors.get(me).copied().unwrap_or(0);
    if let Some(last) = last.filter(|last| last.author == me) {
        cursor = cursor.max(last.seq);
    }
    let live = last.filter(|last| last.retracted_at.is_none());
    let chief_state = chief.map(|id| {
        let active = |map: &HashMap<String, Vec<String>>| {
            !map.is_empty() && map.get(&summary.id).is_some_and(|ids| ids.iter().any(|t| t == id))
        };
        let typing = active(&input.typing) || active(&input.running);
        let work = live.filter(|last| last.author == id).and_then(last_work);
        match (typing, work) {
            (true, _) | (false, Some(WorkStatus::Running)) => ChiefState::Working,
            (false, Some(WorkStatus::Waiting)) => ChiefState::Waiting,
            _ => ChiefState::Idle,
        }
    });
    let state = if input.states.is_empty() {
        HomeListState::default()
    } else {
        input.states.get(&summary.id).copied().unwrap_or_default()
    };
    let preview = last.and_then(|last| {
        let author_is_agent = if let Some(p) = sole
            && p.id == last.author
        {
            p.kind == ParticipantKind::Agent
        } else {
            participant(summary, &last.author).is_some_and(|p| p.kind == ParticipantKind::Agent)
        };
        let md = author_is_agent
            && !last.parts.iter().any(|part| match part {
                Part::Text { runs: Some(runs), .. } => runs.iter().any(|run| run.mention.is_some()),
                _ => false,
            });
        preview_of(last, md, &input.preview_words)
    });
    HomeRow {
        id: summary.id.clone(),
        owner: crate::OWNER_LOCAL,
        kind,
        name,
        unread: summary.last_seq.saturating_sub(cursor),
        activity_at: activity_of(summary).to_string(),
        preview,
        last_author: live.map(|last| last.author.clone()),
        chief: chief.map(str::to_string),
        chief_state,
        pinned: state.pinned,
        pin_position: state.pin_position.filter(|_| state.pinned),
        marked_unread: state.marked_unread,
        muted: false,
    }
}

/// `Summary.owner`-style name of the Cloud owner's rows.
pub const OWNER_CLOUD: &str = "cloud";

/// One entry of the person's Cloud inbox (UserDO, `cloud-inbox-list`): the
/// Cloud owner keeps the counts, the preview and the person's list state.
#[derive(Debug, Clone, Deserialize)]
pub struct CloudInboxEntry {
    pub conversation: String,
    /// `chief`, `dm` or `group`.
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub last_at: String,
    #[serde(default)]
    pub preview: String,
    #[serde(default)]
    pub dm_peer: Option<String>,
    #[serde(default)]
    pub unread: u64,
    #[serde(default)]
    pub removed: bool,
    #[serde(default)]
    pub archived: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub pin_position: Option<u64>,
    #[serde(default)]
    pub marked_unread: bool,
    #[serde(default)]
    pub muted: bool,
    /// Unix ms; absent with `muted` = muted until unmuted.
    #[serde(default)]
    pub muted_until: Option<u64>,
}

/// A Cloud inbox entry as a Home row; none for a removed or archived entry.
/// The Cloud owner's kind (`dm` is `direct`; a `group` is a `channel` when it
/// has a title); the name is the title, else "Chief" for a Chief, else empty
/// (the entry has no names, and an id is never a name: the page fills it from
/// the people once it reads the head); a Cloud Chief's live state is not
/// known here (no `chief_state`).
pub fn cloud_row(entry: &CloudInboxEntry, now_ms: u64) -> Option<HomeRow> {
    if entry.removed || entry.archived {
        return None;
    }
    let kind = match entry.kind.as_str() {
        "chief" => HomeKind::Chief,
        "dm" => HomeKind::Direct,
        _ if entry.title.is_empty() => HomeKind::Group,
        _ => HomeKind::Channel,
    };
    let name = if !entry.title.is_empty() {
        entry.title.clone()
    } else if kind == HomeKind::Chief {
        CHIEF_NAME.to_string()
    } else {
        String::new()
    };
    Some(HomeRow {
        id: entry.conversation.clone(),
        owner: OWNER_CLOUD,
        kind,
        name,
        unread: entry.unread,
        activity_at: entry.last_at.clone(),
        preview: (!entry.preview.is_empty())
            .then(|| truncate_chars_str(&entry.preview, PREVIEW_CHARS).to_owned()),
        last_author: None,
        chief: (kind == HomeKind::Chief).then(|| entry.dm_peer.clone()).flatten(),
        chief_state: None,
        pinned: entry.pinned,
        pin_position: entry.pin_position.filter(|_| entry.pinned),
        marked_unread: entry.marked_unread,
        muted: entry.muted && entry.muted_until.is_none_or(|until| until > now_ms),
    })
}

/// Local and Cloud rows in one list order.
pub fn merge_rows(mut rows: Vec<HomeRow>, cloud: Vec<HomeRow>) -> Vec<HomeRow> {
    rows.extend(cloud);
    rows.sort_by(order);
    rows
}

fn order(a: &HomeRow, b: &HomeRow) -> Ordering {
    SortKey::of_row(a).cmp_list(&SortKey::of_row(b))
}

#[inline(always)]
fn pack_be_24(bytes: [u8; 24]) -> [u64; 3] {
    let (chunks, _) = bytes.as_chunks::<8>();
    match chunks {
        [a, b, c] => [u64::from_be_bytes(*a), u64::from_be_bytes(*b), u64::from_be_bytes(*c)],
        _ => [0; 3],
    }
}

#[inline(always)]
fn unpack_be_24([w0, w1, w2]: [u64; 3]) -> [u8; 24] {
    let mut out = [0u8; 24];
    if let Some(dst) = out.get_mut(0..8) {
        dst.copy_from_slice(&w0.to_be_bytes());
    }
    if let Some(dst) = out.get_mut(8..16) {
        dst.copy_from_slice(&w1.to_be_bytes());
    }
    if let Some(dst) = out.get_mut(16..24) {
        dst.copy_from_slice(&w2.to_be_bytes());
    }
    out
}

/// Zero-allocation normalized RFC 3339 sort key.
///
/// Packs normalized 24-byte UTC keys `{seconds}.{d0}{d1}{d2}Z` into three
/// big-endian `u64` words so comparisons execute in 1-3 integer instructions
/// with exact lexicographical byte ordering and zero `memcmp` calls.
#[derive(Debug, Clone, Copy)]
pub(crate) enum ActivityKey<'a> {
    Norm([u64; 3]),
    Raw(&'a [u8]),
}

impl<'a> ActivityKey<'a> {
    #[inline(always)]
    pub(crate) fn of(at: &'a str) -> Self {
        let Some(body) = at.strip_suffix('Z').filter(|body| body.len() >= 19) else {
            return Self::Raw(at.as_bytes());
        };
        let Some((seconds, fraction)) = body.split_at_checked(19) else {
            return Self::Raw(at.as_bytes());
        };
        let digits = fraction.strip_prefix('.').unwrap_or(fraction);
        if !digits.bytes().all(|byte| byte.is_ascii_digit()) {
            return Self::Raw(at.as_bytes());
        }
        if digits.len() == 3 {
            if let Ok(exact) = <[u8; 24]>::try_from(at.as_bytes())
                && fraction.starts_with('.')
            {
                return Self::Norm(pack_be_24(exact));
            }
            return Self::Raw(at.as_bytes());
        }
        let db = digits.as_bytes();
        let mut buf = [b'0'; 24];
        if let Some(dst) = buf.get_mut(..19) {
            dst.copy_from_slice(seconds.as_bytes());
        }
        if let Some(dot) = buf.get_mut(19) {
            *dot = b'.';
        }
        if let Some(&b0) = db.first()
            && let Some(dst) = buf.get_mut(20)
        {
            *dst = b0;
        }
        if let Some(&b1) = db.get(1)
            && let Some(dst) = buf.get_mut(21)
        {
            *dst = b1;
        }
        if let Some(&b2) = db.get(2)
            && let Some(dst) = buf.get_mut(22)
        {
            *dst = b2;
        }
        if let Some(z) = buf.get_mut(23) {
            *z = b'Z';
        }
        Self::Norm(pack_be_24(buf))
    }

    #[inline(always)]
    pub(crate) fn cmp_bytes(&self, other: &Self) -> Ordering {
        match (*self, *other) {
            (Self::Norm(a), Self::Norm(b)) => a.cmp(&b),
            (Self::Raw(a), Self::Raw(b)) => a.cmp(b),
            (Self::Norm(a), Self::Raw(b)) => unpack_be_24(a).as_slice().cmp(b),
            (Self::Raw(a), Self::Norm(b)) => a.cmp(unpack_be_24(b).as_slice()),
        }
    }
}

/// What a row's place in the list depends on, and nothing else: a window is
/// cut by these alone, before any row is built (`home_window.rs`).
#[derive(Debug, Clone, Copy)]
pub(crate) struct SortKey<'a> {
    pub(crate) pinned: bool,
    pub(crate) pin_position: Option<u64>,
    pub(crate) activity_key: ActivityKey<'a>,
    pub(crate) id: &'a str,
}

impl<'a> SortKey<'a> {
    #[inline(always)]
    pub(crate) fn new(
        pinned: bool,
        pin_position: Option<u64>,
        activity_at: &'a str,
        id: &'a str,
    ) -> Self {
        Self { pinned, pin_position, activity_key: ActivityKey::of(activity_at), id }
    }

    #[inline(always)]
    fn of_row(row: &'a HomeRow) -> Self {
        Self::new(row.pinned, row.pin_position, &row.activity_at, &row.id)
    }

    /// List order: pinned rows by pin position, then the rest by newest
    /// activity; ties by id.
    #[inline(always)]
    pub(crate) fn cmp_list(&self, b: &Self) -> Ordering {
        let a = self;
        match (a.pinned, b.pinned) {
            (true, false) => return Ordering::Less,
            (false, true) => return Ordering::Greater,
            (true, true) => {
                let by =
                    a.pin_position.unwrap_or(u64::MAX).cmp(&b.pin_position.unwrap_or(u64::MAX));
                if by != Ordering::Equal {
                    return by;
                }
            }
            (false, false) => {}
        }
        b.activity_key.cmp_bytes(&a.activity_key).then_with(|| a.id.cmp(b.id))
    }
}
