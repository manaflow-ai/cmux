//! The onboarding system gates' decisions, moved out of the app's Swift
//! (`SessionLinkGate`, `ExternalLinkGate`, `DefaultHandlerClaim`, `OpenedURLRouting`,
//! `FirstRunChoicesSettingsSource`, `BrowserImportOfferService` with its `BrowserImportOfferState`,
//! and `PasswordConflictHold`; step A of the Swift-to-Rust move, the Swift stays until step B):
//! whether a `cmux://session/<id>` or `ssh://` link opens, asks or is refused, which macOS
//! default-handler claims a Make Default runs, where a URL macOS hands cmux goes, how the
//! Make cmux Yours picks map to settings writes (and how Skip puts them back), when the Import
//! Cookies banner offers itself, and what a password Replace adds up to. Pure: the app looks
//! sessions and hosts up, asks the person, writes the settings and the Keychain, and asks here.
//!
//! The classic import is the `onboarding_classic` module's; the first run's launch and the
//! Opacity step are `onboarding_first_run`'s; what an opened URL routes to is `external_open`'s.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeSet;
use unicode_general_category::{GeneralCategory as G, get_general_category};
use unicode_segmentation::UnicodeSegmentation;

use crate::external_open::trust_key;
use crate::onboarding_first_run::clamped_opacity;

// MARK: - cmux://session/<id> links

/// `text` on one line for the session question (Swift `SessionLinkSubject.clean`): control,
/// format (bidi overrides, zero-width), separator, private-use and unassigned characters
/// dropped, white space runs made one space, at most `limit` characters (then an ellipsis).
/// Combining marks stack on one character, so the scalars are capped too (four per character).
pub fn clean(text: &str, limit: usize) -> String {
    let mut out = String::new();
    let mut space = false;
    let mut kept = 0;
    let mut cut_short = false;
    let cut = limit * 4;
    for scalar in text.chars() {
        match get_general_category(scalar) {
            G::Control
            | G::Format
            | G::LineSeparator
            | G::ParagraphSeparator
            | G::SpaceSeparator
            | G::Surrogate
            | G::PrivateUse
            | G::Unassigned => {
                if scalar.is_whitespace() {
                    space = !out.is_empty();
                }
            }
            _ => {
                // Room for this scalar, and for the space before it when one is pending.
                let needed = if space { 2 } else { 1 };
                if kept + needed > cut {
                    cut_short = true;
                    break;
                }
                if space {
                    out.push(' ');
                    space = false;
                }
                out.push(scalar);
                kept += needed;
            }
        }
    }
    if out.graphemes(true).count() > limit || cut_short {
        let mut short: String = out.graphemes(true).take(limit.saturating_sub(1)).collect();
        short.push('…');
        return short;
    }
    out
}

/// The agent session a `cmux://session/<id>` link names, each text cleaned for the question:
/// a title, harness or machine name comes from an agent or a peer, so it cannot fake a line.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Subject {
    pub id: String,
    pub title: Option<String>,
    pub harness: Option<String>,
    pub host: String,
}

fn clean_present(text: Option<&str>, limit: usize) -> Option<String> {
    text.map(|text| clean(text, limit)).filter(|text| !text.is_empty())
}

impl Subject {
    pub fn new(id: &str, title: Option<&str>, harness: Option<&str>, host: &str) -> Subject {
        Subject {
            id: clean(id, 80),
            title: clean_present(title, 80),
            harness: clean_present(harness, 32),
            host: clean(host, 64),
        }
    }

    /// What the question names: the title, else the harness, else the id.
    pub fn name(&self) -> &str {
        self.title.as_deref().or(self.harness.as_deref()).unwrap_or(&self.id)
    }

    /// The question's facts, one per line: the agent (when named), the machine, and always
    /// the session id, which an agent cannot rename. The app words each line.
    pub fn details(&self) -> Vec<Detail> {
        let mut lines = Vec::new();
        if let Some(harness) = &self.harness {
            lines.push(Detail::Agent { harness: harness.clone() });
        }
        lines.push(Detail::Machine { host: self.host.clone() });
        lines.push(Detail::Session { id: self.id.clone() });
        lines
    }
}

/// One line of the session question's details.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Detail {
    Agent { harness: String },
    Machine { host: String },
    Session { id: String },
}

/// What a `cmux://session/<id>` link did.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionOutcome {
    /// A tab already showed the session: it was shown, nothing was created.
    Revealed,
    /// The person pressed Open and a new tab opened on it.
    Opened,
    /// Cancelled, no window to ask in, or the pane gone by Open: nothing opened.
    Cancelled,
    /// Neither this Mac's acpmux nor its peers have the session: nothing opened.
    Refused,
}

/// What the app has learned so far while opening a session link; each answer is None until
/// the step that asks it ran.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SessionFacts {
    /// The first reveal: a tab showed the session.
    pub revealed: Option<bool>,
    /// The lookup found the session.
    pub found: Option<bool>,
    /// The person pressed Open.
    pub open: Option<bool>,
    /// The reveal after Open (a tab may have opened while the question was up).
    pub revealed_after: Option<bool>,
    /// The new tab opened (false: its pane was gone).
    pub opened_new: Option<bool>,
}

/// The next thing a session link does.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "step", rename_all = "camelCase")]
pub enum SessionStep {
    Reveal,
    LookUp,
    Ask,
    RevealAgain,
    OpenNew,
    Done { outcome: SessionOutcome },
}

/// A session link only reveals a tab that already shows the session; a new tab opens only after
/// the person answers, a session acpmux does not have is refused without a question, and a tab
/// that opened while asking is revealed, not duplicated.
pub fn session_step(facts: &SessionFacts) -> SessionStep {
    let done = |outcome| SessionStep::Done { outcome };
    match *facts {
        SessionFacts { revealed: None, .. } => SessionStep::Reveal,
        SessionFacts { revealed: Some(true), .. } => done(SessionOutcome::Revealed),
        SessionFacts { found: None, .. } => SessionStep::LookUp,
        SessionFacts { found: Some(false), .. } => done(SessionOutcome::Refused),
        SessionFacts { open: None, .. } => SessionStep::Ask,
        SessionFacts { open: Some(false), .. } => done(SessionOutcome::Cancelled),
        SessionFacts { revealed_after: None, .. } => SessionStep::RevealAgain,
        SessionFacts { revealed_after: Some(true), .. } => done(SessionOutcome::Revealed),
        SessionFacts { opened_new: None, .. } => SessionStep::OpenNew,
        SessionFacts { opened_new: Some(true), .. } => done(SessionOutcome::Opened),
        SessionFacts { opened_new: Some(false), .. } => done(SessionOutcome::Cancelled),
    }
}

/// The button id of the session question's Open.
pub const SESSION_OPEN_BUTTON: &str = "open";
/// The button id of the SSH question's Connect, and its "Always allow" check.
pub const SSH_CONNECT_BUTTON: &str = "connect";
pub const SSH_ALWAYS_FIELD: &str = "always";

/// How a question's dialog ended. No window to ask in (none, or one that closed while the
/// app looked things up) asks nothing: `window_visible` false answers Cancel.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DialogEnd {
    pub window_visible: bool,
    /// Closed without a press.
    pub dismissed: bool,
    pub button: Option<String>,
    /// The "Always allow this host" check (SSH only).
    pub always: bool,
}

fn pressed(end: &DialogEnd, button: &str) -> bool {
    end.window_visible && !end.dismissed && end.button.as_deref() == Some(button)
}

/// Whether the session question opens the tab.
pub fn session_answer(end: &DialogEnd) -> bool {
    pressed(end, SESSION_OPEN_BUTTON)
}

// MARK: - ssh:// links

/// The person's answer to an `ssh://` link's question.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum SshAnswer {
    Cancel,
    /// Connect; `always` adds the host to the always-allowed hosts.
    Connect {
        always: bool,
    },
}

pub fn ssh_answer(end: &DialogEnd) -> SshAnswer {
    if pressed(end, SSH_CONNECT_BUTTON) {
        SshAnswer::Connect { always: end.always }
    } else {
        SshAnswer::Cancel
    }
}

/// What the app has learned while opening an `ssh://` link.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SshFacts {
    /// The link's host as parsed.
    pub host: String,
    /// `ssh.linkAllowedHosts` as written.
    pub allowed: Vec<String>,
    /// The acpmux peers' and saved SSH machines' hosts; None until read.
    pub known: Option<Vec<String>>,
    pub answer: Option<SshAnswer>,
    /// The terminal opened (false: its pane closed while the question was up).
    pub ran: Option<bool>,
    pub remembered: bool,
}

/// The next thing an `ssh://` link does.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "step", rename_all = "camelCase")]
pub enum SshStep {
    ReadKnown,
    Ask,
    Run,
    /// Add this trust key to `ssh.linkAllowedHosts` (after the writes before it).
    Remember {
        key: String,
    },
    Done,
}

fn trusts(hosts: &[String], key: &str) -> bool {
    hosts.iter().any(|host| trust_key(host) == key)
}

/// A host this Mac knows (an always-allowed one, or a peer or saved machine) opens at once;
/// any other asks first. The known hosts are read before the question, never after, and a
/// Connect whose terminal did not open remembers nothing, whatever "Always allow" said.
pub fn ssh_step(facts: &SshFacts) -> SshStep {
    let key = trust_key(&facts.host);
    let trusted = trusts(&facts.allowed, &key)
        || match &facts.known {
            None => return SshStep::ReadKnown,
            Some(known) => trusts(known, &key),
        };
    if trusted {
        return if facts.ran.is_none() { SshStep::Run } else { SshStep::Done };
    }
    let always = match facts.answer {
        None => return SshStep::Ask,
        Some(SshAnswer::Cancel) => return SshStep::Done,
        Some(SshAnswer::Connect { always }) => always,
    };
    match facts.ran {
        None => SshStep::Run,
        Some(true) if always && !facts.remembered => SshStep::Remember { key },
        Some(_) => SshStep::Done,
    }
}

fn percent_decoded(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0;
    while at < bytes.len() {
        if bytes[at] == b'%' {
            let hex = text.get(at + 1..at + 3)?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            at += 3;
        } else {
            out.push(bytes[at]);
            at += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// The trust key of an acpmux peer URL's host (`ssh://cosmic-gray`, from `_acpmux/peers`);
/// None for a URL that is not `ssh://` with a host.
pub fn peer_host(url: &str) -> Option<String> {
    let (scheme, rest) = url.split_once("://")?;
    if !scheme.eq_ignore_ascii_case("ssh") {
        return None;
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let host_port = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    let host = if let Some(bracketed) = host_port.strip_prefix('[') {
        bracketed.split_once(']')?.0
    } else {
        host_port.split(':').next().unwrap_or_default()
    };
    let host = percent_decoded(host)?;
    (!host.is_empty() && !host.contains(char::is_whitespace)).then(|| trust_key(&host))
}

pub fn peer_hosts(urls: &[String]) -> Vec<String> {
    urls.iter().filter_map(|url| peer_host(url)).collect()
}

// MARK: - Default handler claims

/// Something cmux can be the macOS default for. macOS has a default web browser but no
/// "default terminal"; the terminal claims are the schemes and file types Terminal handles.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Claim {
    /// `http`, `https` (and HTML files, which follow the browser choice).
    WebBrowser,
    Ssh,
    /// `x-man-page://` links.
    ManPage,
    /// `.command`, `.tool`, `.sh`, `.zsh` and `.bash` files opened from Finder.
    ShellScripts,
}

pub const CLAIMS: [Claim; 4] = [Claim::WebBrowser, Claim::Ssh, Claim::ManPage, Claim::ShellScripts];
/// What Make Default Terminal claims, in order.
pub const TERMINAL_CLAIMS: [Claim; 3] = [Claim::Ssh, Claim::ManPage, Claim::ShellScripts];

impl Claim {
    pub fn schemes(self) -> &'static [&'static str] {
        match self {
            Claim::WebBrowser => &["http", "https"],
            Claim::Ssh => &["ssh"],
            Claim::ManPage => &["x-man-page"],
            Claim::ShellScripts => &[],
        }
    }

    /// The content types' identifiers; the app drops one its macOS does not know.
    pub fn content_types(self) -> &'static [&'static str] {
        match self {
            Claim::ShellScripts => &[
                "com.apple.terminal.shell-script",
                "public.shell-script",
                "public.zsh-script",
                "public.bash-script",
            ],
            _ => &[],
        }
    }
}

/// Whether a claim is cmux's: every scheme and type of it opens in this app (one bool per
/// scheme, then per type, as the registry answered). A claim with none is never claimed.
pub fn is_claimed(handlers: &[bool]) -> bool {
    !handlers.is_empty() && handlers.iter().all(|&ours| ours)
}

/// An app the registry names, beside this one: the same bundle, or (a tagged build) the same
/// bundle id.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AppIdentity {
    /// The standardized bundle path.
    pub path: String,
    pub bundle_id: Option<String>,
}

pub fn is_this_app(handler: &AppIdentity, this: &AppIdentity) -> bool {
    handler.path == this.path
        || handler.bundle_id.as_ref().is_some_and(|id| this.bundle_id.as_ref() == Some(id))
}

/// The terminal claims Make Default Terminal still makes: the ones not yet cmux's, in order.
pub fn terminal_claims_to_make(claimed: &[Claim]) -> Vec<Claim> {
    TERMINAL_CLAIMS.into_iter().filter(|claim| !claimed.contains(claim)).collect()
}

// MARK: - A URL macOS hands cmux

/// Where `AppDelegate` sends a URL: the sign-in callback goes to Cloud auth first, so it never
/// reaches `link.open`; anything else is opened, or ignored when nothing opened it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OpenedUrlStep {
    /// Cloud auth's `handleCallback`.
    Auth,
    /// Ask `ExternalOpenController` to open it.
    Open,
    Opened,
    Ignored,
}

pub fn opened_url(auth_callback: bool, opened: Option<bool>) -> OpenedUrlStep {
    match (auth_callback, opened) {
        (true, _) => OpenedUrlStep::Auth,
        (false, None) => OpenedUrlStep::Open,
        (false, Some(true)) => OpenedUrlStep::Opened,
        (false, Some(false)) => OpenedUrlStep::Ignored,
    }
}

// MARK: - Make cmux Yours: the picks as settings

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WorkStyle {
    #[default]
    Gui,
    Terminal,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Material {
    None,
    Frosted,
    Glass,
    GlassClear,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ChatsRunIn {
    #[default]
    Local,
    Cloud,
}

/// Settings' Default density.
pub const DEFAULT_DENSITY: &str = "cozy";

/// The step's choices (Swift `FirstRunChoices`); the default is `.recommended`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Choices {
    pub work_style: WorkStyle,
    pub density: String,
    /// `appearance.background`; None: none.
    pub background: Option<String>,
    /// 0...1; None: unset (the theme's).
    pub opacity: Option<f64>,
    pub material: Option<Material>,
    pub chats_run_in: ChatsRunIn,
}

impl Default for Choices {
    fn default() -> Self {
        Choices {
            work_style: WorkStyle::Gui,
            density: DEFAULT_DENSITY.to_owned(),
            background: None,
            opacity: None,
            material: None,
            chats_run_in: ChatsRunIn::Local,
        }
    }
}

/// The settings a step reads its choices from, as the snapshot has them.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ChoiceSettings {
    /// `tabs.newTabTemplate`.
    pub new_tab_template: Option<String>,
    /// `appearance.density`.
    pub density: Option<String>,
    /// `appearance.background`.
    pub background: Option<String>,
    /// The window background's opacity and material as the snapshot parsed them.
    pub opacity: Option<f64>,
    pub material: Option<String>,
    /// `agentPane.newChatsIn`.
    pub new_chats_in: Option<String>,
}

/// The choices the settings make; None (no settings owner yet) is the recommended ones.
pub fn current_choices(settings: Option<&ChoiceSettings>) -> Choices {
    let Some(settings) = settings else { return Choices::default() };
    Choices {
        work_style: if settings.new_tab_template.as_deref() == Some("terminal") {
            WorkStyle::Terminal
        } else {
            WorkStyle::Gui
        },
        // Unset is Settings' Default; a custom density keeps its id.
        density: settings.density.clone().unwrap_or_else(|| DEFAULT_DENSITY.to_owned()),
        background: settings.background.clone().filter(|id| id != "none"),
        opacity: settings.opacity.map(clamped_opacity),
        material: settings
            .material
            .as_deref()
            .and_then(|raw| serde_json::from_value(Value::String(raw.to_owned())).ok()),
        chats_run_in: if settings.new_chats_in.as_deref() == Some("cloud") {
            ChatsRunIn::Cloud
        } else {
            ChatsRunIn::Local
        },
    }
}

/// One settings write; `value` None removes the key.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Write {
    pub path: Vec<String>,
    pub value: Option<Value>,
}

pub const NEW_TAB_TEMPLATE_PATH: [&str; 2] = ["tabs", "newTabTemplate"];
pub const DENSITY_PATH: [&str; 2] = ["appearance", "density"];
pub const BACKGROUND_PATH: [&str; 2] = ["appearance", "background"];
pub const OPACITY_PATH: [&str; 2] = ["appearance", "backgroundOpacity"];
pub const MATERIAL_PATH: [&str; 2] = ["appearance", "backgroundBlur"];
pub const NEW_CHATS_IN_PATH: [&str; 2] = ["agentPane", "newChatsIn"];

/// Every path a pick writes.
pub const PICK_PATHS: [&[&str]; 6] = [
    &NEW_TAB_TEMPLATE_PATH,
    &DENSITY_PATH,
    &BACKGROUND_PATH,
    &OPACITY_PATH,
    &MATERIAL_PATH,
    &NEW_CHATS_IN_PATH,
];

/// Every other path the intro walk writes (looks, trust, noise, the finish chime, Tidy, chat
/// feel, and the desktop agent and Studio look tiles).
pub const WALK_PATHS: [&[&str]; 22] = [
    &["agents", "defaultPermissionMode"],
    &["computerUse", "mode"],
    &["agentPane", "display", "finishSound"],
    &["agentPane", "display", "sendPop"],
    &["notifications", "desktop"],
    &["notifications", "sound"],
    &["notifications", "sounds", "when"],
    &["appearance", "twoTone"],
    &["ui", "calm"],
    &["ui", "animations", "enabled"],
    &["agents", "chats", "archiveInactive"],
    &["workspaces", "autoArchive", "style"],
    &["sidebar", "settleFinished"],
    &["agentPane", "display", "sendScrollsToTop"],
    &["agentPane", "composerLook"],
    &["agentPane", "emptyChatComposerPosition"],
    &["agentPane", "display", "presentation"],
    &["sidebar", "groupBy"],
    &["sidebar", "density"],
    &["sidebar", "showTimestamps"],
    &["sidebar", "drawnMenus"],
    &["sidebar", "workspaceRow", "directory"],
];

/// Every path the setups shelf may write (`experiments.setupShelf`).
pub const SETUP_PATHS: [&[&str]; 18] = [
    &["notifications", "attention", "flash"],
    &["notifications", "attention", "flashOnTyping"],
    &["notifications", "dockBadge"],
    &["notifications", "sounds", "volume"],
    &["notifications", "suppressWhileTypingSeconds"],
    &["appearance", "agentGlow"],
    &["agentPane", "display", "thinking", "shimmer"],
    &["layout", "mainPane"],
    &["agentPane", "display", "presentation"],
    &["agentPane", "display", "transcriptView"],
    &["sidebar", "style"],
    &["sidebar", "density"],
    &["tabs", "barPosition"],
    &["agentPane", "display", "minimap"],
    &["layout", "panePadding"],
    &["layout", "newPanePlacement"],
    &["layout", "focusFollowsMouse"],
    &["layout", "splitSizing"],
];

fn owned(path: &[&str]) -> Vec<String> {
    path.iter().map(|&part| part.to_owned()).collect()
}

fn string(text: &str) -> Option<Value> {
    Some(Value::String(text.to_owned()))
}

/// The writes a pick makes: only what changed, in the order the step lists them. GUI-first,
/// no background, unset opacity or material and this Mac remove their keys.
pub fn choice_writes(new: &Choices, old: &Choices) -> Vec<Write> {
    let mut writes = Vec::new();
    let mut put = |path: &[&str], value| writes.push(Write { path: owned(path), value });
    if new.work_style != old.work_style {
        put(
            &NEW_TAB_TEMPLATE_PATH,
            (new.work_style == WorkStyle::Terminal).then(|| string("terminal")).flatten(),
        );
    }
    if new.density != old.density {
        put(&DENSITY_PATH, string(&new.density));
    }
    if new.background != old.background {
        put(&BACKGROUND_PATH, new.background.as_deref().and_then(string));
    }
    if new.opacity != old.opacity {
        put(&OPACITY_PATH, new.opacity.map(Value::from));
    }
    if new.material != old.material {
        put(&MATERIAL_PATH, new.material.and_then(|material| serde_json::to_value(material).ok()));
    }
    if new.chats_run_in != old.chats_run_in {
        put(
            &NEW_CHATS_IN_PATH,
            (new.chats_run_in == ChatsRunIn::Cloud).then(|| string("cloud")).flatten(),
        );
    }
    writes
}

/// The paths the page reads and the walk may write: the picks', the walk's, and the shelf's
/// only while `experiments.setupShelf` is on.
pub fn walk_paths(shelf: bool, with_picks: bool) -> Vec<Vec<String>> {
    let mut paths: Vec<Vec<String>> = Vec::new();
    let picks: &[&[&str]] = if with_picks { &PICK_PATHS } else { &[] };
    let setups: &[&[&str]] = if shelf { &SETUP_PATHS } else { &[] };
    for path in picks.iter().chain(&WALK_PATHS).chain(setups) {
        let path = owned(path);
        if !paths.contains(&path) {
            paths.push(path);
        }
    }
    paths
}

/// What a walk's writes do: refused (nothing written) when one names a path it may not write;
/// else the work style the last `tabs.newTabTemplate` write picks, if any.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WalkCheck {
    pub allowed: bool,
    pub picked_work_style: Option<WorkStyle>,
}

pub fn walk_check(writes: &[Write], shelf: bool) -> WalkCheck {
    let allowed = walk_paths(shelf, true);
    if !writes.iter().all(|write| allowed.contains(&write.path)) {
        return WalkCheck { allowed: false, picked_work_style: None };
    }
    let picked_work_style =
        writes.iter().rev().find(|write| write.path == owned(&NEW_TAB_TEMPLATE_PATH)).map(
            |write| match write.value.as_ref().and_then(Value::as_str) {
                Some("terminal") => WorkStyle::Terminal,
                _ => WorkStyle::Gui,
            },
        );
    WalkCheck { allowed: true, picked_work_style }
}

/// One queued step of the step's settings writer.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Work {
    /// Read the file's values at every path a pick may write.
    Capture,
    Write {
        writes: Vec<Write>,
    },
    /// Skip: put back what the capture read.
    Restore,
}

/// The step opened: one capture, queued after a restore still waiting from the window before
/// (a quick reopen), so that Skip puts back its own snapshot before this one is taken.
pub fn queue_opened(queue: &mut Vec<Work>) {
    queue.retain(|work| *work != Work::Capture);
    let after_restore =
        queue.iter().rposition(|work| *work == Work::Restore).map_or(0, |at| at + 1);
    queue.insert(after_restore, Work::Capture);
}

/// A pick's writes, merged into a write batch still waiting (the last value per path wins).
pub fn queue_writes(queue: &mut Vec<Work>, writes: Vec<Write>) {
    if writes.is_empty() {
        return;
    }
    if let Some(Work::Write { writes: queued }) = queue.last_mut() {
        for write in writes {
            queued.retain(|old| old.path != write.path);
            queued.push(write);
        }
    } else {
        queue.push(Work::Write { writes });
    }
}

/// Skip: false when the step never read the file (no settings owner, or the read threw), and
/// the caller writes the old choices instead. Picks not yet written are dropped: the restore
/// puts their paths back anyway.
pub fn queue_restore(queue: &mut Vec<Work>, capture_asked: bool, capture_failed: bool) -> bool {
    if !capture_asked || capture_failed {
        return false;
    }
    queue.retain(|work| !matches!(work, Work::Write { .. }));
    queue.push(Work::Restore);
    true
}

// MARK: - The Import Cookies banner

/// How long a Not Now keeps the card away: 30 days.
pub const NOT_NOW_SECONDS: f64 = 30.0 * 24.0 * 60.0 * 60.0;
/// The agent browser profile's wire id: never the person's own.
pub const AGENT_PROFILE_ID: &str = "a9e70000-0000-4000-8000-00000000c0de";

/// What the banner remembers outside cmux.json (Swift `BrowserImportOfferState`, its JSON as the
/// app's defaults hold it: dates in seconds since 2001-01-01).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct OfferState {
    /// Cookies came over: the banner is done.
    pub imported: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub not_now_until: Option<f64>,
    /// The profiles the card already showed on; None: an older record.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shown_on: Option<BTreeSet<String>>,
}

/// The facts about one browser tab's finished page that decide the offer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct OfferPage {
    pub is_personal: bool,
    pub shows_other_notice: bool,
    pub asks_sign_in: bool,
    pub profile: Option<String>,
}

impl Default for OfferPage {
    fn default() -> Self {
        OfferPage {
            is_personal: false,
            shows_other_notice: false,
            asks_sign_in: true,
            profile: None,
        }
    }
}

/// The person's own tab: not incognito, not agent-driven, not the agent profile.
pub fn is_personal(off_the_record: bool, agent_driven: bool, profile: &str) -> bool {
    !off_the_record && !agent_driven && profile != AGENT_PROFILE_ID
}

impl OfferState {
    pub fn waits_after_not_now(&self, now: f64) -> bool {
        self.not_now_until.is_some_and(|until| now < until)
    }

    /// Whether the card showed on `profile` (None: never held back).
    pub fn has_shown(&self, profile: Option<&str>) -> bool {
        profile.is_some_and(|profile| {
            self.shown_on.as_ref().is_some_and(|shown| shown.contains(profile))
        })
    }

    /// Whether a page may show the banner: the person's own tab on a page that asks to sign in,
    /// with no other notice on it, until cookies came over, not in the 30 days after a Not Now,
    /// and never on a profile it already showed on.
    pub fn offers(&self, page: &OfferPage, now: f64) -> bool {
        !self.imported
            && !self.waits_after_not_now(now)
            && page.is_personal
            && !page.shows_other_notice
            && page.asks_sign_in
            && !self.has_shown(page.profile.as_deref())
    }

    pub fn record_shown(&mut self, profile: Option<&str>) {
        if let Some(profile) = profile {
            self.shown_on.get_or_insert_with(BTreeSet::new).insert(profile.to_owned());
        }
    }

    /// Show Import Cookies Banner: a Not Now or showing no longer holds the card back.
    pub fn ask_again(&mut self) {
        self.not_now_until = None;
        self.shown_on = None;
    }

    pub fn record_not_now(&mut self, now: f64) {
        self.not_now_until = Some(now + NOT_NOW_SECONDS);
    }

    /// Only cookies end it; bookmarks or history alone keep it.
    pub fn record_import(&mut self, cookies: i64) {
        if cookies > 0 {
            self.imported = true;
        }
    }
}

/// A `cmux app try` copy's bundle id: a part `side-<name>-<6 lowercase hex>` after the first.
pub fn is_side_instance(bundle_id: Option<&str>) -> bool {
    let Some(bundle_id) = bundle_id else { return false };
    bundle_id.split('.').skip(1).any(|part| {
        let chars: Vec<char> = part.chars().collect();
        let hash = &chars[chars.len().saturating_sub(7)..];
        part.starts_with("side-")
            && chars.len() > "side-".len() + hash.len()
            && hash.first() == Some(&'-')
            && hash[1..].iter().all(|c| c.is_ascii_hexdigit() && !c.is_uppercase())
    })
}

/// Whether this launch offers the card by itself: a normal launch, or one forced; never a
/// launch that does not activate (a test) and never a `cmux app try` copy.
pub fn launch_offers(no_activate: Option<bool>, bundle_id: Option<&str>, forced: bool) -> bool {
    forced || (no_activate == Some(false) && !is_side_instance(bundle_id))
}

/// Whether the settings and the record let the banner show: browser import on,
/// `browser.import.cookieBanner` on (None: not loaded yet) and no cookies imported yet.
pub fn is_offered(import_enabled: Option<bool>, banner_on: Option<bool>, imported: bool) -> bool {
    import_enabled != Some(false) && banner_on != Some(false) && !imported
}

/// The person's answer on the card.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OfferChoice {
    NotNow,
    Never,
    ImportCookies,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OfferAction {
    /// Keep the card away 30 days (kept across relaunches).
    RecordNotNow,
    /// Turn `browser.import.cookieBanner` off.
    TurnBannerOff,
    /// Open Import from Browser with cookies checked, into the tab's profile, and detect.
    OpenImport,
    /// A card left from before browser import was turned off: nothing.
    Nothing,
}

pub fn offer_answer(choice: OfferChoice, import_enabled: Option<bool>) -> OfferAction {
    match choice {
        OfferChoice::NotNow => OfferAction::RecordNotNow,
        OfferChoice::Never => OfferAction::TurnBannerOff,
        OfferChoice::ImportCookies if import_enabled == Some(false) => OfferAction::Nothing,
        OfferChoice::ImportCookies => OfferAction::OpenImport,
    }
}

// MARK: - Password conflicts' Replace

/// The store's reply to one Replace write; any count below 0 is the store's failure.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ReplaceCounts {
    pub updated: i64,
    pub missing: i64,
    pub rejected: i64,
}

impl ReplaceCounts {
    pub fn store_failed(&self) -> bool {
        self.updated.min(self.missing).min(self.rejected) < 0
    }
}

/// One profile's held logins and its write's reply (None: the write threw).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ReplaceBatch {
    pub logins: i64,
    pub reply: Option<ReplaceCounts>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplaceTotal {
    pub total: ReplaceCounts,
    /// Nothing was replaced and a write failed: the Replace is a failure, never "everything
    /// replaced".
    pub failed: bool,
}

/// Adds up a Replace, one write per profile: a profile whose write failed (or replied with the
/// store's failure) counts all its logins rejected and the next one still goes.
pub fn replace_total(batches: &[ReplaceBatch]) -> ReplaceTotal {
    let mut total = ReplaceCounts::default();
    let mut failure = false;
    for batch in batches {
        match batch.reply {
            Some(reply) if !reply.store_failed() => {
                total.updated += reply.updated;
                total.missing += reply.missing;
                total.rejected += reply.rejected;
            }
            _ => {
                failure = true;
                total.rejected += batch.logins;
            }
        }
    }
    ReplaceTotal { total, failed: failure && total.updated == 0 }
}

#[cfg(test)]
#[path = "onboarding_gates_tests.rs"]
mod tests;
