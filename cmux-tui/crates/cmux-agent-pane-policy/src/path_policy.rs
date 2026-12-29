//! The folder rule a page frame passes before it reaches acpmux (Swift
//! `AcpmuxPathPolicy.checkNow`, CmuxNextAgentPane): every folder a frame names
//! resolves inside the pane's roots, a session/new gets its folder filled
//! (product rule 1), a start on another machine gets only a shape check, and
//! the refusal says why.
//!
//! The disk stays with the host: `realpath`, the stored spelling of each
//! component and `stat` (Swift `AcpmuxPathPolicy.canonical`, `isDirectory`)
//! and making the agent-home folder (`AgentHome.ensure`). This module decides
//! everything else over what the host read. One `path_check` call either
//! answers or asks for more:
//!
//! - `{"resolve": [path]}`: the host reads each path (its canonical form, or
//!   null, and whether that is a folder) and calls again with them in
//!   `resolved`;
//! - `{"ensure_agent_home": true}`: the host makes the agent-home folder and
//!   calls again with `ensured` (its path, or null when it could not, with
//!   `unmade`: the rule that broke, Swift `AgentHome.Unmade.why`);
//! - `{"text": null|text, "gesture_roots_used": [..], "notes": [..]}` or
//!   `{"refusal": {..}, "notes": [..]}`: the answer.
//!
//! Swift's string rules hold here: `==` is canonical equivalence (NFC
//! compared), and `hasPrefix` and `split(separator: "/")` work on grapheme
//! clusters.

use serde_json::{Map, Value, json};
use std::collections::{BTreeSet, HashMap};
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

use crate::frame::raw_id;

/// The reason of a refusal for a folder that no longer exists (Swift `missingReason`).
pub const MISSING_REASON: &str = "path.missing";
/// The reason of a local start with no folder to start in and no agent-home
/// fill (Swift `noStartFolderReason`).
pub const NO_START_FOLDER_REASON: &str = "path.no_start_folder";
/// As [`NO_START_FOLDER_REASON`], with the agent-home fill known but not made
/// (Swift `agentHomeUnmadeReason`).
pub const AGENT_HOME_UNMADE_REASON: &str = "path.agent_home_unmade";
/// The reason of a session/new for a GitHub repository with no folder (Swift
/// `AgentPaneGitHubFolder.cloudOnlyReason`).
pub const CLOUD_ONLY_REASON: &str = "github.cloud_only";
/// Swift `AgentPaneGitHubFolder.prefix`.
pub const GITHUB_PREFIX: &str = "github:";
/// The longest folder a start on another machine may name, in UTF-8 bytes.
pub const PEER_FOLDER_MAX_BYTES: usize = 4096;
/// The key of the pane's workspace in a session/new's `_meta.acpmux`.
pub const WORKSPACE_ID_KEY: &str = "workspaceId";
/// The params keys that name a folder (Swift `AcpmuxPathPolicy.keys`).
pub const KEYS: [&str; 12] = [
    "cwd",
    "path",
    "additionalDirectories",
    "directory",
    "directories",
    "workingDirectory",
    "folder",
    "folders",
    "root",
    "roots",
    "worktree",
    "worktreePath",
];
/// A session/new's folder lists beside its cwd, whose gone folders are dropped.
pub const EXTRA_FOLDER_KEYS: [&str; 4] =
    ["additionalDirectories", "directories", "folders", "roots"];

pub const PATH_INVALID: &str = "transport.path_invalid";
pub const PATH_OUTSIDE_ROOTS: &str = "transport.path_outside_roots";
pub const INVALID_FRAME: &str = "transport.invalid_frame";

/// What the host read for one path: Swift `canonical(path)` and
/// `isDirectory(canonical)`, and whether the pane's agent-home folders hold
/// it as text (Swift `AgentHome.contains`, no disk read).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Resolved {
    pub canonical: Option<String>,
    pub dir: bool,
    pub in_agent_home: bool,
}

/// The pane's folders (Swift `AcpmuxPathPolicy.Scope`, with the agent-home
/// folder's path already named by the host).
#[derive(Clone, Debug, Default)]
pub struct Scope {
    pub roots: Vec<String>,
    pub gesture_roots: Vec<String>,
    pub fill_cwd: Option<String>,
    /// The pane has an agent-home fill (Swift `agentHome != nil`).
    pub has_agent_home: bool,
    /// Its path (Swift `home.path(for: workspace)`).
    pub agent_home_path: Option<String>,
    /// Its workspace (Swift `agentHome.workspace`), for the refusal's log line.
    pub agent_home_workspace: Option<String>,
    pub home: Option<String>,
    pub granted: Vec<String>,
    pub workspace_id: Option<String>,
    pub inherited_cwds: Vec<String>,
}

/// Why a frame is refused (Swift `AcpmuxPathPolicy.Refusal`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refusal {
    pub error: &'static str,
    pub request_id: Option<String>,
    pub method: Option<String>,
    pub outside_path: Option<String>,
    pub outside_is_home_or_above: bool,
    pub reason: Option<String>,
    pub missing_path: Option<String>,
    /// Which rule refused, in words the page shows after the code (Swift `detail`).
    pub detail: Option<String>,
}

impl Refusal {
    fn new(error: &'static str) -> Self {
        Refusal {
            error,
            request_id: None,
            method: None,
            outside_path: None,
            outside_is_home_or_above: false,
            reason: None,
            missing_path: None,
            detail: None,
        }
    }

    fn with_reason(mut self, reason: &str) -> Self {
        self.reason = Some(reason.to_owned());
        self
    }
}

/// A line the host logs (Swift `logger.notice` / `logger.error`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Note {
    pub level: &'static str,
    pub text: String,
}

/// The checked frame: its text when the check changed it, and the gesture
/// roots it used (sorted).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Checked {
    pub text: Option<String>,
    pub gesture_roots_used: Vec<String>,
}

/// What one run says.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// Read these paths and call again.
    Resolve(Vec<String>),
    /// Make the agent-home folder and call again.
    EnsureAgentHome,
    Done(Result<Checked, Refusal>, Vec<Note>),
}

/// Stops a run that needs the host.
enum Stop {
    Refused(Box<Refusal>),
    Missing,
    Ensure,
}

impl From<Refusal> for Stop {
    fn from(refusal: Refusal) -> Self {
        Stop::Refused(Box::new(refusal))
    }
}

/// Swift `==` on `String`: canonical equivalence.
pub fn same(a: &str, b: &str) -> bool {
    a == b || a.nfc().eq(b.nfc())
}

/// Swift `String.hasPrefix`: whole grapheme clusters, each canonically equal.
pub fn has_prefix(text: &str, prefix: &str) -> bool {
    if text.is_ascii() && prefix.is_ascii() {
        if !text.starts_with(prefix) {
            return false;
        }
        // Only boundary split possible in ASCII UAX #29 is prefix ending in '\r' followed by '\n'.
        return !(prefix.ends_with('\r') && text.as_bytes().get(prefix.len()) == Some(&b'\n'));
    }
    let mut graphemes = text.graphemes(true);
    prefix.graphemes(true).all(|want| graphemes.next().is_some_and(|got| same(got, want)))
}

/// Swift `split(separator: "/", omittingEmptySubsequences: true)`: on the
/// grapheme clusters that are a slash alone.
fn components(path: &str) -> Vec<&str> {
    let mut parts = Vec::new();
    let mut start = 0;
    for (at, grapheme) in path.grapheme_indices(true) {
        if grapheme == "/" {
            if let Some(part) = path.get(start..at).filter(|p| !p.is_empty()) {
                parts.push(part);
            }
            start = at.saturating_add(grapheme.len());
        }
    }
    if let Some(part) = path.get(start..).filter(|p| !p.is_empty()) {
        parts.push(part);
    }
    parts
}

/// `path` is `root` or inside it, component by component (Swift
/// `AcpmuxPathPolicy.contains(root:path:)`).
pub fn contains(root: &str, path: &str) -> bool {
    let root = components(root);
    let path = components(path);
    path.len() >= root.len() && root.iter().zip(&path).all(|(r, p)| same(r, p))
}

/// A folder on another machine: absolute, no NUL, at most 4096 bytes (Swift `isPeerFolder`).
pub fn is_peer_folder(path: &str) -> bool {
    has_prefix(path, "/") && !path.as_bytes().contains(&0) && path.len() <= PEER_FOLDER_MAX_BYTES
}

/// A start on another machine names a non-empty `peer` (Swift `startsOnPeer`).
fn starts_on_peer(acpmux: Option<&Map<String, Value>>) -> bool {
    acpmux.and_then(|a| a.get("peer")).and_then(Value::as_str).is_some_and(|p| !p.is_empty())
}

/// The workspace id as acpmux keys it: a UUID's five dash groups of ASCII hex,
/// lowercased; nil for anything else (Swift `workspaceKey`).
pub fn workspace_key(id: &str) -> Option<String> {
    let groups: Vec<&str> = id.split('-').collect();
    let sizes = [8, 4, 4, 4, 12];
    let fits = groups.len() == sizes.len()
        && groups
            .iter()
            .zip(sizes)
            .all(|(g, n)| g.len() == n && g.bytes().all(|b| b.is_ascii_hexdigit()));
    fits.then(|| id.to_ascii_lowercase())
}

/// Swift `stampWorkspace(&acpmux, id:)`: the host's workspace id replaces the
/// page's on a start on this Mac; true when `acpmux` changed.
fn stamp_workspace(acpmux: &mut Option<Map<String, Value>>, id: Option<&str>) -> bool {
    let peer = starts_on_peer(acpmux.as_ref());
    let removed = acpmux.as_mut().is_some_and(|a| a.remove(WORKSPACE_ID_KEY).is_some());
    let Some(key) = id.and_then(workspace_key).filter(|_| !peer) else { return removed };
    acpmux.get_or_insert_with(Map::new).insert(WORKSPACE_ID_KEY.to_owned(), Value::String(key));
    true
}

/// Swift `acpmux["noProject"] as? Bool == true`: a JSON true, or a number
/// equal to 1 (NSNumber bridges to Bool when it is exactly 0 or 1).
fn is_true(value: Option<&Value>) -> bool {
    match value {
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_f64() == Some(1.0),
        _ => false,
    }
}

/// The host's reads: canonical forms and folders, by the exact path asked.
struct Disk<'a> {
    resolved: &'a HashMap<String, Resolved>,
    missing: BTreeSet<String>,
}

impl Disk<'_> {
    fn read(&mut self, path: &str) -> Result<Resolved, Stop> {
        match self.resolved.get(path) {
            Some(r) => Ok(r.clone()),
            None => {
                self.missing.insert(path.to_owned());
                Err(Stop::Missing)
            }
        }
    }

    fn canonical(&mut self, path: &str) -> Result<Option<String>, Stop> {
        Ok(self.read(path)?.canonical)
    }
}

struct Context {
    roots: Vec<String>,
    gesture_roots: Vec<String>,
    home: Option<String>,
    changed: bool,
    used: BTreeSet<String>,
}

fn home_or_above(path: &str, home: Option<&str>) -> bool {
    same(path, "/") || home.is_some_and(|h| contains(path, h))
}

fn rewrite(value: Value, context: &mut Context, disk: &mut Disk) -> Result<Value, Stop> {
    match value {
        Value::Object(object) => {
            let mut out = Map::new();
            for (key, inner) in object {
                let checked = if KEYS.contains(&key.as_str()) {
                    context.changed = true;
                    folder(inner, &key, context, disk)?
                } else {
                    rewrite(inner, context, disk)?
                };
                out.insert(key, checked);
            }
            Ok(Value::Object(out))
        }
        Value::Array(list) => list
            .into_iter()
            .map(|v| rewrite(v, context, disk))
            .collect::<Result<_, _>>()
            .map(Value::Array),
        other => Ok(other),
    }
}

fn folder(value: Value, key: &str, context: &mut Context, disk: &mut Disk) -> Result<Value, Stop> {
    if let Value::Array(list) = value {
        return list
            .into_iter()
            .map(|v| folder(v, key, context, disk))
            .collect::<Result<_, _>>()
            .map(Value::Array);
    }
    let Value::String(path) = value else { return Err(Refusal::new(PATH_INVALID).into()) };
    let read = disk.read(&path)?;
    let Some(resolved) = read.canonical.filter(|_| key == "path" || read.dir) else {
        // A folder that is gone names itself, so the page can say which and offer another.
        if has_prefix(&path, "/")
            && !path.as_bytes().contains(&0)
            && disk.canonical(&path)?.is_none()
        {
            let mut refusal = Refusal::new(PATH_INVALID).with_reason(MISSING_REASON);
            refusal.missing_path = Some(path);
            return Err(refusal.into());
        }
        return Err(Refusal::new(PATH_INVALID).into());
    };
    if context.roots.iter().any(|root| contains(root, &resolved)) {
        return Ok(Value::String(resolved));
    }
    if let Some(root) = context.gesture_roots.iter().find(|root| contains(root, &resolved)) {
        context.used.insert(root.clone());
        return Ok(Value::String(resolved));
    }
    let mut refusal = Refusal::new(PATH_OUTSIDE_ROOTS);
    refusal.outside_is_home_or_above = home_or_above(&resolved, context.home.as_deref());
    refusal.outside_path = Some(resolved);
    Err(refusal.into())
}

/// Every path a run may read: the scope's folders and each string under a
/// folder key of the params. Asked for in one round, so a frame takes one read
/// of the disk however many folders it names.
fn wanted(scope: &Scope, params: Option<&Value>) -> BTreeSet<String> {
    fn walk(value: &Value, under_key: bool, out: &mut BTreeSet<String>) {
        match value {
            Value::Object(object) if !under_key => {
                for (key, inner) in object {
                    walk(inner, KEYS.contains(&key.as_str()), out);
                }
            }
            Value::Array(list) => list.iter().for_each(|v| walk(v, under_key, out)),
            Value::String(path) if under_key => {
                out.insert(path.clone());
            }
            _ => {}
        }
    }
    let mut out: BTreeSet<String> = scope
        .roots
        .iter()
        .chain(&scope.gesture_roots)
        .chain(&scope.granted)
        .chain(&scope.fill_cwd)
        .chain(&scope.agent_home_path)
        .chain(&scope.home)
        .cloned()
        .collect();
    if let Some(params) = params {
        walk(params, false, &mut out);
    }
    out
}

/// The host's answer to [`Outcome::EnsureAgentHome`]: the folder made, or why
/// not (None when the host named no rule).
pub type Ensured<'a> = Result<&'a str, Option<&'a str>>;

/// One run of the folder rule on `text` (Swift `AcpmuxPathPolicy.checkNow`)
/// over the host's reads. `ensured` is the agent-home folder once the host
/// was asked to make it: `Some(Err(why))` when it could not.
pub fn check(
    text: &str,
    scope: &Scope,
    resolved: &HashMap<String, Resolved>,
    ensured: Option<Ensured>,
) -> Outcome {
    // Parsed every time: a substring test would miss an escaped key ("cwd").
    let Ok(Value::Object(mut object)) = serde_json::from_str::<Value>(text) else {
        return Outcome::Done(
            Ok(Checked { text: None, gesture_roots_used: Vec::new() }),
            Vec::new(),
        );
    };
    let method = object.get("method").and_then(Value::as_str).map(str::to_owned);
    let id = object.get("id").and_then(raw_id);
    let ask: Vec<String> = wanted(scope, object.get("params"))
        .into_iter()
        .filter(|p| !resolved.contains_key(p))
        .collect();
    if !ask.is_empty() {
        return Outcome::Resolve(ask);
    }
    let mut disk = Disk { resolved, missing: BTreeSet::new() };
    let mut notes = Vec::new();
    let run = run(&mut object, method.as_deref(), scope, &mut disk, ensured, &mut notes);
    let stamp = |mut refusal: Refusal| {
        refusal.request_id = id.clone();
        refusal.method = method.clone();
        refusal
    };
    let done = match run {
        Err(Stop::Missing) => return Outcome::Resolve(disk.missing.into_iter().collect()),
        Err(Stop::Ensure) => return Outcome::EnsureAgentHome,
        Err(Stop::Refused(refusal)) => Err(stamp(*refusal)),
        Ok(None) => Ok(Checked { text: None, gesture_roots_used: Vec::new() }),
        Ok(Some((changed, used))) => match changed.then(|| serde_json::to_string(&object)) {
            None => Ok(Checked { text: None, gesture_roots_used: used }),
            Some(Ok(text)) => Ok(Checked { text: Some(text), gesture_roots_used: used }),
            Some(Err(_)) => Err(stamp(Refusal::new(INVALID_FRAME))),
        },
    };
    Outcome::Done(done, notes)
}

/// The rule on the parsed frame; `object["params"]` holds the checked params
/// when it returns whether they changed. None: no params, nothing to check.
#[allow(clippy::too_many_lines)]
fn run(
    object: &mut Map<String, Value>,
    method: Option<&str>,
    scope: &Scope,
    disk: &mut Disk,
    ensured: Option<Ensured>,
    notes: &mut Vec<Note>,
) -> Result<Option<(bool, Vec<String>)>, Stop> {
    let is = |name: &str| method.is_some_and(|m| same(m, name));
    let user_home = match &scope.home {
        Some(home) => disk.canonical(home)?,
        None => None,
    };
    let home = user_home.as_deref();
    let mut roots = Vec::new();
    for root in &scope.roots {
        if let Some(real) = disk.canonical(root)?.filter(|r| !home_or_above(r, home)) {
            roots.push(real);
        }
    }
    // The home folder is a root only when the user granted it, and nothing above it ever is.
    for granted in &scope.granted {
        if let Some(real) = disk
            .canonical(granted)?
            .filter(|r| home.is_some_and(|h| same(r, h)) || !home_or_above(r, home))
        {
            roots.push(real);
        }
    }
    let mut gesture_roots = Vec::new();
    for root in &scope.gesture_roots {
        if let Some(real) = disk.canonical(root)?.filter(|r| !home_or_above(r, home)) {
            gesture_roots.push(real);
        }
    }
    let mut context = Context {
        roots,
        gesture_roots,
        home: user_home.clone(),
        changed: false,
        used: BTreeSet::new(),
    };
    // The agent-home folder is a root once it exists (a running chat may still name it).
    if let Some(path) = scope.agent_home_path.as_deref().filter(|_| scope.has_agent_home)
        && disk.canonical(path)?.is_some_and(|c| same(&c, path))
        && !home_or_above(path, home)
    {
        context.roots.push(path.to_owned());
    }
    let mut params = object.get("params").cloned();
    let mut peer_cwd: Option<String> = None;
    let mut peer_folders: Option<Vec<Value>> = None;
    let refused = || Stop::from(Refusal::new(PATH_INVALID));
    // Trust questions on a peer carry the owner at the top level: shape only, as named.
    if is("acp.trust.get") || is("acp.trust.set") {
        let mut fields = params.as_ref().and_then(Value::as_object).cloned().unwrap_or_default();
        if fields.get("peer").and_then(Value::as_str).is_some_and(|p| !p.is_empty()) {
            match fields.remove("cwd") {
                Some(Value::String(cwd)) if is_peer_folder(&cwd) => peer_cwd = Some(cwd),
                _ => return Err(refused()),
            }
            params = Some(Value::Object(fields));
        } else if is("acp.trust.get")
            && let Some(cwd) = fields.get("cwd").and_then(Value::as_str).map(str::to_owned)
        {
            // A read of a folder's trust answer reaches nothing in it (cmux#66062).
            if !is_peer_folder(&cwd) {
                return Err(refused());
            }
            fields.remove("cwd");
            peer_cwd = Some(cwd);
            params = Some(Value::Object(fields));
        }
    }
    // Product rule 1: session/new without a cwd gets the pane's workspace root; without
    // one, the workspace's agent-home folder, made now. Never the home folder.
    if is("session/new") {
        let mut fields = params.as_ref().and_then(Value::as_object).cloned().unwrap_or_default();
        if fields.get("cwd").and_then(Value::as_str).is_some_and(|c| has_prefix(c, GITHUB_PREFIX)) {
            return Err(Refusal::new(PATH_INVALID).with_reason(CLOUD_ONLY_REASON).into());
        }
        let meta = fields.get("_meta").and_then(Value::as_object).cloned();
        let mut acpmux =
            meta.as_ref().and_then(|m| m.get("acpmux")).and_then(Value::as_object).cloned();
        let no_project = is_true(acpmux.as_ref().and_then(|a| a.get("noProject")));
        let on_peer = starts_on_peer(acpmux.as_ref());
        let had_no_project = acpmux.as_mut().is_some_and(|a| a.remove("noProject").is_some());
        if stamp_workspace(&mut acpmux, scope.workspace_id.as_deref()) || had_no_project {
            let mut m = meta.unwrap_or_default();
            if let Some(a) = acpmux {
                m.insert("acpmux".to_owned(), Value::Object(a));
            }
            fields.insert("_meta".to_owned(), Value::Object(m));
            context.changed = true;
        }
        // A folder that no longer exists on this Mac: one the host handed the page re-resolves
        // as no folder; an extra folder is dropped; only a cwd the person named is refused.
        if !on_peer {
            if let Some(cwd) = fields.get("cwd").and_then(Value::as_str).map(str::to_owned)
                && disk.canonical(&cwd)?.is_none()
            {
                // A cwd in the agent-home folders is "No folder", never the person's pick:
                // made again rather than refused (cmux#66940).
                if !scope.inherited_cwds.iter().any(|c| same(c, &cwd))
                    && !disk.read(&cwd)?.in_agent_home
                {
                    notes.push(Note {
                        level: "error",
                        text: format!("agent pane start refused: folder {cwd} no longer exists"),
                    });
                    let mut refusal = Refusal::new(PATH_INVALID).with_reason(MISSING_REASON);
                    refusal.missing_path = Some(cwd);
                    return Err(refusal.into());
                }
                notes.push(Note {
                    level: "notice",
                    text: format!(
                        "agent pane start: inherited folder {cwd} no longer exists, re-resolving"
                    ),
                });
                fields.remove("cwd");
                context.changed = true;
            }
            for key in EXTRA_FOLDER_KEYS {
                let Some(list) = fields.get(key).and_then(Value::as_array).cloned() else {
                    continue;
                };
                let mut kept = Vec::with_capacity(list.len());
                for item in &list {
                    if let Value::String(path) = item
                        && disk.canonical(path)?.is_none()
                    {
                        notes.push(Note {
                            level: "notice",
                            text: format!(
                                "agent pane start: dropped extra folder {path}, it no longer exists"
                            ),
                        });
                        continue;
                    }
                    kept.push(item.clone());
                }
                if kept.len() == list.len() {
                    continue;
                }
                if kept.is_empty() {
                    fields.remove(key);
                } else {
                    fields.insert(key.to_owned(), Value::Array(kept));
                }
                context.changed = true;
            }
        }
        // A peer without an explicit folder chooses its own default.
        if !fields.contains_key("cwd") && !on_peer {
            let fill = match scope.fill_cwd.as_deref().filter(|_| !no_project) {
                Some(fill) => {
                    disk.canonical(fill)?.filter(|real| !home_or_above(real, home)).map(|_| fill)
                }
                None => None,
            };
            if let Some(fill) = fill {
                fields.insert("cwd".to_owned(), Value::String(fill.to_owned()));
            } else if scope.has_agent_home {
                let Some(made) = ensured else {
                    // Every read first: the folder is made only by a run that reaches here.
                    return Err(if disk.missing.is_empty() { Stop::Ensure } else { Stop::Missing });
                };
                let path = match made {
                    Ok(path) => path,
                    Err(why) => {
                        return Err(no_start_folder(
                            scope,
                            no_project,
                            home,
                            disk,
                            Some(why),
                            notes,
                        )?);
                    }
                };
                fields.insert("cwd".to_owned(), Value::String(path.to_owned()));
                if !context.roots.iter().any(|r| same(r, path)) {
                    context.roots.push(path.to_owned());
                }
            } else {
                return Err(no_start_folder(scope, no_project, home, disk, None, notes)?);
            }
            context.changed = true;
        } else if on_peer && fields.contains_key("cwd") {
            // A start on another machine: its folder is that machine's; shape only (cx-k21v).
            match fields.remove("cwd") {
                Some(Value::String(cwd)) if is_peer_folder(&cwd) => peer_cwd = Some(cwd),
                _ => return Err(refused()),
            }
        }
        // The folders a chat on another machine sees beside its own: shape only.
        if on_peer {
            match fields.get("additionalDirectories") {
                None | Some(Value::Null) => {}
                Some(Value::Array(list))
                    if list.iter().all(|v| v.as_str().is_some_and(is_peer_folder)) =>
                {
                    peer_folders = Some(list.clone());
                    fields.remove("additionalDirectories");
                }
                Some(_) => return Err(refused()),
            }
        }
        params = Some(Value::Object(fields));
    }
    let Some(params) = params else { return Ok(None) };
    let mut checked = rewrite(params, &mut context, disk)?;
    if let Value::Object(fields) = &mut checked {
        if let Some(cwd) = peer_cwd {
            fields.insert("cwd".to_owned(), Value::String(cwd));
        }
        if let Some(list) = peer_folders {
            fields.insert("additionalDirectories".to_owned(), Value::Array(list));
        }
    }
    object.insert("params".to_owned(), checked);
    Ok(Some((context.changed, context.used.into_iter().collect())))
}

/// The refusal of a local start with no folder to fill, named so the page and
/// `chat.composer.get`'s start_refused say which fill failed (cmux#67246), with
/// the agent-home rule that broke (cmux#68711). `unmade`: the host could not
/// make the agent-home folder, and why when it said.
fn no_start_folder(
    scope: &Scope,
    no_project: bool,
    home: Option<&str>,
    disk: &mut Disk,
    unmade: Option<Option<&str>>,
    notes: &mut Vec<Note>,
) -> Result<Stop, Stop> {
    let reason =
        if scope.has_agent_home { AGENT_HOME_UNMADE_REASON } else { NO_START_FOLDER_REASON };
    let workspace_folder = match scope.fill_cwd.as_deref() {
        None => "none".to_owned(),
        Some(fill) if no_project => format!("{fill} (no project asked)"),
        Some(fill) => match disk.canonical(fill)? {
            Some(real) if home_or_above(&real, home) => {
                format!("{real} (the home folder or above)")
            }
            Some(real) => real,
            None => format!("{fill} (gone)"),
        },
    };
    let mut agent_home = "unknown (no workspace holds the chat)".to_owned();
    let mut detail = None;
    if scope.has_agent_home
        && let Some(why) = unmade
    {
        let workspace = scope.agent_home_workspace.as_deref().unwrap_or("");
        let why = why.unwrap_or("not made");
        agent_home = format!("{workspace} not made: {why}");
        detail = Some(format!("agent-home not made: {why}"));
    }
    notes.push(Note {
        level: "error",
        text: format!(
            "agent pane start refused: {reason}, workspace folder {workspace_folder}, agent-home {agent_home}"
        ),
    });
    let mut refusal = Refusal::new(PATH_INVALID).with_reason(reason);
    refusal.detail = detail;
    Ok(refusal.into())
}

fn strings(value: Option<&Value>) -> Option<Vec<String>> {
    match value {
        None | Some(Value::Null) => Some(Vec::new()),
        Some(Value::Array(list)) => list.iter().map(|v| v.as_str().map(str::to_owned)).collect(),
        Some(_) => None,
    }
}

fn text(value: Option<&Value>) -> Option<Option<String>> {
    match value {
        None | Some(Value::Null) => Some(None),
        Some(Value::String(s)) => Some(Some(s.clone())),
        Some(_) => None,
    }
}

/// The scope a `path_check` request names; None when it is malformed.
pub fn scope_of(value: &Value) -> Option<Scope> {
    let agent_home = value.get("agent_home");
    let has_agent_home = matches!(agent_home, Some(Value::Object(_)));
    Some(Scope {
        roots: strings(value.get("roots"))?,
        gesture_roots: strings(value.get("gesture_roots"))?,
        fill_cwd: text(value.get("fill_cwd"))?,
        has_agent_home,
        agent_home_path: if has_agent_home {
            text(agent_home.and_then(|a| a.get("path")))?
        } else {
            None
        },
        agent_home_workspace: if has_agent_home {
            text(agent_home.and_then(|a| a.get("workspace")))?
        } else {
            None
        },
        home: text(value.get("home"))?,
        granted: strings(value.get("granted"))?,
        workspace_id: text(value.get("workspace_id"))?,
        inherited_cwds: strings(value.get("inherited_cwds"))?,
    })
}

/// The host's reads in a request: `[{path, canonical, dir}]`, a list so two
/// spellings Swift's dictionary keys would merge stay two.
pub fn resolved_of(value: Option<&Value>) -> Option<HashMap<String, Resolved>> {
    let Some(value) = value.filter(|v| !v.is_null()) else { return Some(HashMap::new()) };
    value
        .as_array()?
        .iter()
        .map(|entry| {
            let path = entry.get("path")?.as_str()?.to_owned();
            let canonical = text(entry.get("canonical"))?;
            let dir = entry.get("dir").and_then(Value::as_bool).unwrap_or(false);
            let in_agent_home =
                entry.get("in_agent_home").and_then(Value::as_bool).unwrap_or(false);
            Some((path, Resolved { canonical, dir, in_agent_home }))
        })
        .collect()
}

pub fn refusal_json(refusal: &Refusal) -> Value {
    json!({
        "error": refusal.error,
        "id": refusal.request_id,
        "method": refusal.method,
        "outside_path": refusal.outside_path,
        "outside_is_home_or_above": refusal.outside_is_home_or_above,
        "reason": refusal.reason,
        "missing_path": refusal.missing_path,
        "detail": refusal.detail,
    })
}

pub fn outcome_json(outcome: &Outcome) -> Value {
    match outcome {
        Outcome::Resolve(paths) => json!({"resolve": paths}),
        Outcome::EnsureAgentHome => json!({"ensure_agent_home": true}),
        Outcome::Done(result, notes) => {
            let notes: Vec<Value> =
                notes.iter().map(|n| json!({"level": n.level, "text": n.text})).collect();
            match result {
                Ok(checked) => json!({
                    "text": checked.text,
                    "gesture_roots_used": checked.gesture_roots_used,
                    "notes": notes,
                }),
                Err(refusal) => json!({"refusal": refusal_json(refusal), "notes": notes}),
            }
        }
    }
}

/// The `path_check` op: `{frame, scope, resolved, ensured?}` to one [`Outcome`].
/// `ensured` absent: not made yet; null: could not be made, `unmade` naming why.
pub fn call(request: &Value) -> Option<Value> {
    let frame = request.get("frame")?.as_str()?;
    let scope = scope_of(request.get("scope")?)?;
    let resolved = resolved_of(request.get("resolved"))?;
    let ensured = match request.get("ensured") {
        None => None,
        Some(Value::Null) => Some(Err(request.get("unmade").and_then(Value::as_str))),
        Some(Value::String(path)) => Some(Ok(path.as_str())),
        Some(_) => return None,
    };
    Some(outcome_json(&check(frame, &scope, &resolved, ensured)))
}
