//! New Tab search, filtering, ranking, and intent resolution for the native Swift overlay
//! (`newtab.install`, `newtab.query`, `newtab.rank`, `newtab.drop`).
//!
//! Snapshots are pre-normalized once on `newtab.install` so every keystroke calls `newtab.query`
//! with only `{ session, query, kind }` (~60 bytes) and runs with zero per-item lowercasing
//! allocations in Rust while Swift stays a thin presentation layer.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{LazyLock, Mutex};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::ops::{OpError, parse, reply, typed_bytes};

/// Op names under the `newtab` area (without the `newtab.` prefix).
pub const OPS: &[&str] = &["drop", "install", "query", "rank"];

const DEFAULT_LIMIT: usize = 9;
const DEFAULT_EMPTY_LIMIT: usize = 6;
const MAXIMUM_CHATS: usize = 3;
const MAXIMUM_STARTS: usize = 4;
const MAXIMUM_UNNAMED_STARTS: usize = 2;
const MINIMUM_WORD: usize = 3;
const MAX_SESSIONS: usize = 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    #[default]
    Agent,
    Terminal,
    Browser,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TabItem {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub workspace: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceItem {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub detail: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PageItem {
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub title: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActionItem {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub keywords: Vec<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatItem {
    #[serde(default)]
    pub key: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub updated_at: f64,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentItem {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    #[serde(default)]
    pub tabs: Vec<TabItem>,
    #[serde(default)]
    pub workspaces: Vec<WorkspaceItem>,
    #[serde(default)]
    pub history: Vec<PageItem>,
    #[serde(default)]
    pub bookmarks: Vec<PageItem>,
    #[serde(default)]
    pub actions: Vec<ActionItem>,
    #[serde(default)]
    pub chats: Vec<ChatItem>,
    #[serde(default)]
    pub folders: Vec<String>,
    #[serde(default)]
    pub agents: Vec<AgentItem>,
    #[serde(default)]
    pub default_agent: Option<String>,
    #[serde(default)]
    pub home: Option<String>,
    #[serde(default)]
    pub uses: HashMap<String, f64>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct QueryRequest {
    session: u64,
    #[serde(default)]
    query: String,
    #[serde(default)]
    kind: Kind,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    empty_limit: Option<usize>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RankRequest {
    snapshot: Snapshot,
    #[serde(default)]
    query: String,
    #[serde(default)]
    kind: Kind,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    empty_limit: Option<usize>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DropRequest {
    session: u64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct InstallReply {
    session: u64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct DropReply {
    dropped: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum RowRef {
    Ask { text: String },
    Run { text: String },
    Open { text: String },
    Tab { index: usize },
    Workspace { index: usize },
    Page { index: usize },
    Bookmark { index: usize },
    Action { index: usize },
    Chat { index: usize },
    Start { harness: String, agent: String, folder: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QueryReply {
    pub rows: Vec<RowRef>,
    pub resolved_kind: Kind,
}

struct IndexedTab {
    title_lower: String,
    texts: Vec<String>,
    use_boost: f64,
}

struct IndexedWorkspace {
    name_lower: String,
    texts: Vec<String>,
    use_boost: f64,
}

struct IndexedPage {
    texts: [String; 2],
}

struct IndexedAction {
    texts: Vec<String>,
    use_boost: f64,
}

struct IndexedChat {
    title_lower: String,
    updated_at: f64,
}

struct IndexedFolder {
    raw: String,
    lower: String,
    name_lower: String,
}

#[derive(Clone)]
struct IndexedAgent {
    id: String,
    id_lower: String,
    name: String,
    name_lower: String,
    first_word_lower: String,
}

struct IndexedSnapshot {
    tabs: Vec<IndexedTab>,
    workspaces: Vec<IndexedWorkspace>,
    history: Vec<IndexedPage>,
    bookmarks: Vec<IndexedPage>,
    actions: Vec<IndexedAction>,
    chats: Vec<IndexedChat>,
    folders: Vec<IndexedFolder>,
    agents: Vec<IndexedAgent>,
    default_agent: Option<String>,
    home: Option<String>,
}

struct SessionStore {
    next_id: u64,
    order: VecDeque<u64>,
    entries: HashMap<u64, IndexedSnapshot>,
}

impl SessionStore {
    fn new() -> Self {
        Self { next_id: 1, order: VecDeque::new(), entries: HashMap::new() }
    }

    fn insert(&mut self, index: IndexedSnapshot) -> u64 {
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1).max(1);
        self.entries.insert(id, index);
        self.order.push_back(id);
        while self.order.len() > MAX_SESSIONS {
            if let Some(oldest) = self.order.pop_front() {
                self.entries.remove(&oldest);
            }
        }
        id
    }

    fn get(&self, id: u64) -> Option<&IndexedSnapshot> {
        self.entries.get(&id)
    }

    fn remove(&mut self, id: u64) -> bool {
        let removed = self.entries.remove(&id).is_some();
        if removed {
            self.order.retain(|existing| *existing != id);
        }
        removed
    }
}

static STORE: LazyLock<Mutex<SessionStore>> = LazyLock::new(|| Mutex::new(SessionStore::new()));

fn use_boost(uses: &HashMap<String, f64>, key: &str) -> f64 {
    // Strictly below the 0.05/0.10 kind-weight gaps so frecency orders matches within each kind
    // without promoting a lower-priority kind over a higher-priority kind.
    uses.get(key)
        .copied()
        .filter(|v| v.is_finite() && *v > 0.0)
        .map(|v| (v * 0.005).min(0.04))
        .unwrap_or(0.0)
}

impl IndexedSnapshot {
    fn build(snapshot: Snapshot) -> Self {
        let tabs = snapshot
            .tabs
            .into_iter()
            .map(|t| {
                let title_lower = t.title.to_lowercase();
                let mut texts = Vec::with_capacity(3);
                texts.push(title_lower.clone());
                if let Some(d) = t.detail {
                    texts.push(d.to_lowercase());
                }
                if let Some(w) = t.workspace {
                    texts.push(w.to_lowercase());
                }
                let boost = use_boost(&snapshot.uses, &format!("tab:{}", t.id));
                IndexedTab { title_lower, texts, use_boost: boost }
            })
            .collect();

        let workspaces = snapshot
            .workspaces
            .into_iter()
            .map(|w| {
                let name_lower = w.name.to_lowercase();
                let mut texts = Vec::with_capacity(2);
                texts.push(name_lower.clone());
                if let Some(d) = w.detail {
                    texts.push(d.to_lowercase());
                }
                let boost = use_boost(&snapshot.uses, &format!("workspace:{}", w.id));
                IndexedWorkspace { name_lower, texts, use_boost: boost }
            })
            .collect();

        let history = snapshot
            .history
            .into_iter()
            .map(|p| IndexedPage { texts: [p.title.to_lowercase(), p.url.to_lowercase()] })
            .collect();

        let bookmarks = snapshot
            .bookmarks
            .into_iter()
            .map(|p| IndexedPage { texts: [p.title.to_lowercase(), p.url.to_lowercase()] })
            .collect();

        let actions = snapshot
            .actions
            .into_iter()
            .map(|a| {
                let mut texts = Vec::with_capacity(1 + a.keywords.len());
                texts.push(a.title.to_lowercase());
                for kw in a.keywords {
                    texts.push(kw.to_lowercase());
                }
                let boost = use_boost(&snapshot.uses, &format!("action:{}", a.id));
                IndexedAction { texts, use_boost: boost }
            })
            .collect();

        let chats = snapshot
            .chats
            .into_iter()
            .map(|c| IndexedChat { title_lower: c.title.to_lowercase(), updated_at: c.updated_at })
            .collect();

        let home_ref = snapshot.home.as_deref();
        let mut seen_folders = HashSet::new();
        let folders = snapshot
            .folders
            .into_iter()
            .map(|f| {
                if f.len() > 1 && f.ends_with('/') {
                    f[..f.len() - 1].to_owned()
                } else {
                    f
                }
            })
            .filter(|f| Some(f.as_str()) != home_ref)
            .filter(|f| seen_folders.insert(f.clone()))
            .map(|raw| {
                let lower = raw.to_lowercase();
                let name_lower = folder_name(&raw).to_lowercase();
                IndexedFolder { raw, lower, name_lower }
            })
            .collect();

        let agents = snapshot
            .agents
            .into_iter()
            .map(|a| {
                let id_lower = a.id.to_lowercase();
                let name_lower = a.name.to_lowercase();
                let first_word_lower =
                    name_lower.split(' ').next().unwrap_or_default().to_owned();
                IndexedAgent { id: a.id, id_lower, name: a.name, name_lower, first_word_lower }
            })
            .collect();

        Self {
            tabs,
            workspaces,
            history,
            bookmarks,
            actions,
            chats,
            folders,
            agents,
            default_agent: snapshot.default_agent,
            home: snapshot.home,
        }
    }

    fn query(&self, raw_query: &str, kind: Kind, limit: usize, empty_limit: usize) -> QueryReply {
        let query = raw_query.trim();
        if query.is_empty() {
            let mut rows = Vec::with_capacity(empty_limit);
            for index in 0..self.tabs.len() {
                if rows.len() >= empty_limit {
                    break;
                }
                rows.push(RowRef::Tab { index });
            }
            for index in 0..self.workspaces.len() {
                if rows.len() >= empty_limit {
                    break;
                }
                rows.push(RowRef::Workspace { index });
            }
            return QueryReply { rows, resolved_kind: kind };
        }

        // Keep `!command` on the selected kind's lead row so `NewTabSubmit` opens a terminal with
        // the command typed (never auto-executed) and the kind switch never locks against user input.
        let needle = query.to_lowercase();
        let lead = match kind {
            Kind::Agent => RowRef::Ask { text: query.to_owned() },
            Kind::Terminal => RowRef::Run { text: query.to_owned() },
            Kind::Browser => RowRef::Open { text: query.to_owned() },
        };

        let mut scored: Vec<(RowRef, f64, usize)> = Vec::new();
        for (index, tab) in self.tabs.iter().enumerate() {
            let s = score_lower(&needle, &tab.texts);
            if s > 0 {
                scored.push((RowRef::Tab { index }, f64::from(s) + 0.6 + tab.use_boost, scored.len()));
            }
        }
        for (index, ws) in self.workspaces.iter().enumerate() {
            let s = score_lower(&needle, &ws.texts);
            if s > 0 {
                scored.push((
                    RowRef::Workspace { index },
                    f64::from(s) + 0.5 + ws.use_boost,
                    scored.len(),
                ));
            }
        }
        let history_weight = if kind == Kind::Browser { 0.4 } else { 0.1 };
        for (index, page) in self.history.iter().enumerate() {
            let s = score_lower(&needle, &page.texts);
            if s > 0 {
                scored.push((RowRef::Page { index }, f64::from(s) + history_weight, scored.len()));
            }
        }
        let bookmark_weight = if kind == Kind::Browser { 0.45 } else { 0.15 };
        for (index, bm) in self.bookmarks.iter().enumerate() {
            let s = score_lower(&needle, &bm.texts);
            if s > 0 {
                scored.push((
                    RowRef::Bookmark { index },
                    f64::from(s) + bookmark_weight,
                    scored.len(),
                ));
            }
        }
        for (index, action) in self.actions.iter().enumerate() {
            let s = score_lower(&needle, &action.texts);
            if s > 0 {
                scored.push((
                    RowRef::Action { index },
                    f64::from(s) + 0.3 + action.use_boost,
                    scored.len(),
                ));
            }
        }

        scored.sort_by(|a, b| {
            b.1.partial_cmp(&a.1)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.2.cmp(&b.2))
        });

        let ranked: Vec<RowRef> = scored.into_iter().map(|(row, _, _)| row).collect();
        let chats = self.chat_rows(&needle);
        let (start_rows, mut named) = self.start_rows(query, &needle);

        // An exact tab or workspace name keeps Return ("codex" the workspace, not Codex's start).
        let exact_name = self.workspaces.iter().any(|w| w.name_lower == needle)
            || self.tabs.iter().any(|t| t.title_lower == needle);
        if kind != Kind::Agent || exact_name {
            named = false;
        }

        let (named_rows, unnamed_rows) = if named {
            (start_rows, Vec::new())
        } else {
            (Vec::new(), start_rows.into_iter().take(MAXIMUM_UNNAMED_STARTS).collect())
        };

        let room = limit.saturating_sub(1 + named_rows.len());
        if chats.is_empty() && unnamed_rows.is_empty() {
            let mut rows = named_rows;
            rows.push(lead);
            rows.extend(ranked.into_iter().take(room));
            rows.truncate(limit);
            return QueryReply { rows, resolved_kind: kind };
        }

        let mut places = Vec::new();
        let mut others = Vec::new();
        for row in ranked {
            if matches!(row, RowRef::Tab { .. } | RowRef::Workspace { .. }) {
                places.push(row);
            } else {
                others.push(row);
            }
        }
        let shared = share_sections(&[places, chats, unnamed_rows, others], room);
        let mut rows = named_rows;
        rows.push(lead);
        rows.extend(shared);
        rows.truncate(limit);
        QueryReply { rows, resolved_kind: kind }
    }

    fn chat_rows(&self, needle: &str) -> Vec<RowRef> {
        let mut scored: Vec<(usize, u8, f64)> = self
            .chats
            .iter()
            .enumerate()
            .filter_map(|(index, chat)| {
                let s = score_one(needle, &chat.title_lower);
                (s > 0).then_some((index, s, chat.updated_at))
            })
            .collect();
        scored.sort_by(|a, b| {
            b.1.cmp(&a.1)
                .then_with(|| b.2.partial_cmp(&a.2).unwrap_or(std::cmp::Ordering::Equal))
                .then_with(|| a.0.cmp(&b.0))
        });
        scored.into_iter().take(MAXIMUM_CHATS).map(|(index, _, _)| RowRef::Chat { index }).collect()
    }

    fn start_rows(&self, text: &str, folded: &str) -> (Vec<RowRef>, bool) {
        if self.agents.is_empty() {
            return (Vec::new(), false);
        }
        let Some(intent) = self.parse_start_intent(text, folded) else {
            return (Vec::new(), false);
        };
        let found = self.match_folders(&intent.path);
        let Some(best) = found.first() else {
            return (Vec::new(), false);
        };

        let mut rows = Vec::new();
        if intent.named {
            for folder in &found {
                for agent in &intent.agents {
                    rows.push(RowRef::Start {
                        harness: agent.id.clone(),
                        agent: agent.name.clone(),
                        folder: folder.raw.clone(),
                    });
                }
            }
        } else if let Some(lead) = intent.agents.first() {
            rows.push(RowRef::Start {
                harness: lead.id.clone(),
                agent: lead.name.clone(),
                folder: best.raw.clone(),
            });
            for agent in intent.agents.iter().skip(1) {
                rows.push(RowRef::Start {
                    harness: agent.id.clone(),
                    agent: agent.name.clone(),
                    folder: best.raw.clone(),
                });
            }
            for folder in found.iter().skip(1) {
                rows.push(RowRef::Start {
                    harness: lead.id.clone(),
                    agent: lead.name.clone(),
                    folder: folder.raw.clone(),
                });
            }
        }
        rows.truncate(MAXIMUM_STARTS);

        let whole = if intent.path.is_empty() || is_path(&intent.path) {
            true
        } else {
            let word = intent.path.to_lowercase();
            found.iter().any(|f| f.name_lower == word)
        };
        (rows, intent.named && whole)
    }

    fn parse_start_intent(&self, text: &str, folded: &str) -> Option<StartIntent> {
        let mut default_first: Vec<IndexedAgent> = Vec::with_capacity(self.agents.len());
        if let Some(def) = self.default_agent.as_deref()
            && let Some(first) = self.agents.iter().find(|a| a.id == def)
        {
            default_first.push(first.clone());
            for a in &self.agents {
                if a.id != def {
                    default_first.push(a.clone());
                }
            }
        } else {
            default_first.extend(self.agents.iter().cloned());
        }

        if is_path(text) {
            if text.chars().any(char::is_whitespace) {
                return None;
            }
            // "/model" is a slash command, not a folder under "/".
            if text.starts_with('/') && text != "/" && !text[1..].contains('/') {
                return None;
            }
            return Some(StartIntent { agents: default_first, path: text.to_owned(), named: false });
        }

        let whole = self.agents.iter().find(|a| {
            a.name_lower.contains(' ')
                && (folded == a.name_lower
                    || (folded.starts_with(&a.name_lower)
                        && folded.as_bytes().get(a.name_lower.len()) == Some(&b' ')))
        });

        let (word_chars, matched_agents, exact) = if let Some(agent) = whole {
            (agent.name.chars().count(), vec![agent.clone()], true)
        } else {
            let word = text.split_whitespace().next().unwrap_or("");
            let (agents, exact) = self.agents_named(word);
            (word.chars().count(), agents, exact)
        };

        if matched_agents.is_empty() {
            let first = default_first.into_iter().next()?;
            if self.default_agent.is_none()
                || text.chars().any(char::is_whitespace)
                || text.chars().count() < MINIMUM_WORD
            {
                return None;
            }
            return Some(StartIntent { agents: vec![first], path: text.to_owned(), named: false });
        }

        let tail: String = text.chars().skip(word_chars).collect();
        let mut rest = tail.trim();
        if rest.eq_ignore_ascii_case("in") {
            rest = "";
        } else if rest.len() > 3 && rest.is_char_boundary(3) && rest[..3].eq_ignore_ascii_case("in ") {
            rest = rest[3..].trim();
        }
        if !rest.is_empty()
            && (rest.chars().any(char::is_whitespace)
                || (!is_path(rest) && rest.chars().count() < MINIMUM_WORD))
        {
            return None;
        }
        Some(StartIntent { agents: matched_agents, path: rest.to_owned(), named: exact })
    }

    fn agents_named(&self, word: &str) -> (Vec<IndexedAgent>, bool) {
        let needle = word.to_lowercase();
        if needle.chars().count() < MINIMUM_WORD {
            return (Vec::new(), false);
        }
        let exact: Vec<IndexedAgent> = self
            .agents
            .iter()
            .filter(|a| a.id_lower == needle || a.first_word_lower == needle)
            .cloned()
            .collect();
        if !exact.is_empty() {
            return (exact, true);
        }
        let prefix: Vec<IndexedAgent> = self
            .agents
            .iter()
            .filter(|a| a.id_lower.starts_with(&needle) || a.first_word_lower.starts_with(&needle))
            .cloned()
            .collect();
        (prefix, false)
    }

    fn match_folders(&self, path: &str) -> Vec<&IndexedFolder> {
        if path.is_empty() {
            return self.folders.iter().take(MAXIMUM_STARTS).collect();
        }
        let mut scored: Vec<(&IndexedFolder, u8, usize)> = Vec::new();
        if is_path(path) {
            let full = expand_path(path, self.home.as_deref()).to_lowercase();
            let bare =
                if full.len() > 1 && full.ends_with('/') { &full[..full.len() - 1] } else { &full };
            for (idx, folder) in self.folders.iter().enumerate() {
                if folder.lower == bare {
                    scored.push((folder, 3, idx));
                } else if folder.lower.starts_with(&full) {
                    scored.push((folder, 2, idx));
                }
            }
        } else {
            let needle = path.to_lowercase();
            for (idx, folder) in self.folders.iter().enumerate() {
                let s = score_one(&needle, &folder.name_lower);
                if s >= 2 {
                    scored.push((folder, s, idx));
                }
            }
        }
        scored.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.2.cmp(&b.2)));
        scored.into_iter().take(MAXIMUM_STARTS).map(|(f, _, _)| f).collect()
    }
}

struct StartIntent {
    agents: Vec<IndexedAgent>,
    path: String,
    named: bool,
}

fn is_path(text: &str) -> bool {
    text == "~" || text.starts_with("~/") || text.starts_with('/')
}

fn expand_path(path: &str, home: Option<&str>) -> String {
    let Some(home) = home else {
        return path.to_owned();
    };
    if path == "~" {
        return home.to_owned();
    }
    if let Some(rest) = path.strip_prefix("~/") {
        return format!("{home}/{rest}");
    }
    path.to_owned()
}

fn folder_name(folder: &str) -> &str {
    folder.rsplit('/').find(|seg| !seg.is_empty()).unwrap_or(folder)
}

fn score_lower(needle: &str, texts: &[String]) -> u8 {
    let mut best = 0u8;
    for hay in texts {
        let s = score_one(needle, hay);
        if s == 3 {
            return 3;
        }
        if s > best {
            best = s;
        }
    }
    best
}

fn score_one(needle: &str, hay: &str) -> u8 {
    let Some(pos) = hay.find(needle) else {
        return 0;
    };
    if pos == 0 {
        return 3;
    }
    let before = hay[..pos].chars().next_back().unwrap_or(' ');
    if matches!(before, ' ' | '/' | '.' | '_' | ':' | '@' | '#' | '-') {
        2
    } else if needle.chars().count() >= 3 {
        1
    } else {
        0
    }
}

fn share_sections(sections: &[Vec<RowRef>], room: usize) -> Vec<RowRef> {
    let mut counts = vec![0usize; sections.len()];
    let mut taken = 0usize;
    let mut more = true;
    while more && taken < room {
        more = false;
        for (index, section) in sections.iter().enumerate() {
            if taken < room && counts[index] < section.len() {
                counts[index] += 1;
                taken += 1;
                more = true;
            }
        }
    }
    let mut out = Vec::with_capacity(taken);
    for (index, section) in sections.iter().enumerate() {
        out.extend(section.iter().take(counts[index]).cloned());
    }
    out
}

fn run_install(snapshot: Snapshot) -> Result<InstallReply, OpError> {
    let indexed = IndexedSnapshot::build(snapshot);
    let mut store = STORE.lock().unwrap_or_else(|e| e.into_inner());
    let session = store.insert(indexed);
    Ok(InstallReply { session })
}

fn run_query(req: QueryRequest) -> Result<QueryReply, OpError> {
    let limit = req.limit.unwrap_or(DEFAULT_LIMIT);
    let empty_limit = req.empty_limit.unwrap_or(DEFAULT_EMPTY_LIMIT);
    let store = STORE.lock().unwrap_or_else(|e| e.into_inner());
    let Some(index) = store.get(req.session) else {
        return Err(OpError::Invalid(format!("unknown newtab session {}", req.session)));
    };
    Ok(index.query(&req.query, req.kind, limit, empty_limit))
}

fn run_rank(req: RankRequest) -> Result<QueryReply, OpError> {
    let limit = req.limit.unwrap_or(DEFAULT_LIMIT);
    let empty_limit = req.empty_limit.unwrap_or(DEFAULT_EMPTY_LIMIT);
    let indexed = IndexedSnapshot::build(req.snapshot);
    Ok(indexed.query(&req.query, req.kind, limit, empty_limit))
}

fn run_drop(req: DropRequest) -> Result<DropReply, OpError> {
    let mut store = STORE.lock().unwrap_or_else(|e| e.into_inner());
    Ok(DropReply { dropped: store.remove(req.session) })
}

/// Fast typed-bytes path for `newtab.*` ops (zero intermediate `serde_json::Value` allocation).
pub fn call_bytes(name: &str, bytes: &[u8]) -> Option<Result<Vec<u8>, OpError>> {
    match name {
        "install" => typed_bytes(bytes, run_install),
        "query" => typed_bytes(bytes, run_query),
        "rank" => typed_bytes(bytes, run_rank),
        "drop" => typed_bytes(bytes, run_drop),
        _ => None,
    }
}

/// Dispatches `newtab.<name>` on a JSON `Value`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "install" => reply(&run_install(parse(request)?)?),
        "query" => reply(&run_query(parse(request)?)?),
        "rank" => reply(&run_rank(parse(request)?)?),
        "drop" => reply(&run_drop(parse(request)?)?),
        _ => Err(OpError::Unknown),
    }
}

#[cfg(test)]
#[path = "newtab_tests.rs"]
mod tests;
