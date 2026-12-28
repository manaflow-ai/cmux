//! The few settings-file keys the daemon reads itself. The app owns the
//! file (it writes it, `CmuxConfigFile`); the daemon and the CLI only read
//! it, so every client that talks to this daemon gets the same value
//! (plans/cmux-next/settings-react.md: preferences belong to the config
//! layer of the machine). The managed (MDM) layer is not read here, except
//! where a reader says so (AutoCloud, the resume offer).

use std::cell::Cell;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use serde::de::{
    self, Deserialize, DeserializeOwned, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor,
};
use serde_json::Value;

/// Environment variable that names another settings file, as in the app
/// (`CmuxConfigFile.overrideKey`), so test launches never read the user's.
pub const CONFIG_OVERRIDE: &str = "CMUX_NEXT_CONFIG_FILE";

/// Parses JSON directly first (zero extra copy when the file has no comments
/// or trailing commas), falling back to `strip_jsonc` only on JSONC syntax.
fn parse_jsonc<T: DeserializeOwned>(text: &str) -> Result<T, serde_json::Error> {
    serde_json::from_str(text).or_else(|_| serde_json::from_str(&strip_jsonc(text)))
}

/// Zero-copy JSON object key: borrows directly from the input `&str` when
/// unescaped, allocating only if the key contains JSON escape sequences.
struct BorrowedKey<'de>(std::borrow::Cow<'de, str>);

impl<'de> Deserialize<'de> for BorrowedKey<'de> {
    #[inline]
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = BorrowedKey<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object key")
            }
            #[inline]
            fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(BorrowedKey(std::borrow::Cow::Borrowed(v)))
            }
            #[inline]
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(BorrowedKey(std::borrow::Cow::Owned(v.to_owned())))
            }
            #[inline]
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(BorrowedKey(std::borrow::Cow::Owned(v)))
            }
        }
        deserializer.deserialize_str(V)
    }
}

/// Macro generating the non-map `Visitor` methods so a valid non-object JSON
/// value (array, scalar, null) drains cleanly and returns `Default::default()`,
/// matching `serde_json::from_str::<Value>(text).ok()` followed by `.get(...)`.
macro_rules! ignore_non_map {
    () => {
        fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok(Self::Value::default())
        }
    };
}

/// A tri/quad-state JSON boolean field that distinguishes missing, null, bool,
/// and other valid JSON types without building a `Value` DOM.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum OptBool {
    #[default]
    Missing,
    Null,
    Bool(bool),
    Other,
}

impl<'de> Deserialize<'de> for OptBool {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptBool;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_bool<E: de::Error>(self, v: bool) -> Result<OptBool, E> {
                Ok(OptBool::Bool(v))
            }
            fn visit_unit<E: de::Error>(self) -> Result<OptBool, E> {
                Ok(OptBool::Null)
            }
            fn visit_none<E: de::Error>(self) -> Result<OptBool, E> {
                Ok(OptBool::Null)
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<OptBool, E> {
                Ok(OptBool::Other)
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<OptBool, E> {
                Ok(OptBool::Other)
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<OptBool, E> {
                Ok(OptBool::Other)
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<OptBool, E> {
                Ok(OptBool::Other)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<OptBool, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptBool::Other)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<OptBool, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptBool::Other)
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// The app's settings file (`CmuxConfigFile.defaultURL`), under the home:
/// `.config/cmux/cmux-next.json`, in `.config/cmux-next/` on macOS
/// (`cmux_config::location`).
fn next_file(home: &Path) -> PathBuf {
    home.join(".config").join(cmux_config::NEXT_DIR).join(cmux_config::location::NEXT_FILE_NAME)
}

/// The settings file the app reads and writes: `CMUX_NEXT_CONFIG_FILE`,
/// else `<home>/.config/cmux/cmux-next.json` (`cmux-next/` on macOS). Classic
/// is imported by the app only after the person consents.
pub fn config_path() -> PathBuf {
    let env = |name: &str| std::env::var_os(name).filter(|value| !value.is_empty());
    if env(CONFIG_OVERRIDE).is_some() {
        return path_from(env);
    }
    cmux_config::location::migrate_legacy_once();
    let home = crate::platform::home_dir().unwrap_or_default();
    next_file(&home)
}

/// `CMUX_NEXT_CONFIG_FILE` (a leading `~` is the home), else the app's file
/// under `HOME`, from the environment `env`.
pub fn path_from(env: impl Fn(&str) -> Option<std::ffi::OsString>) -> PathBuf {
    if let Some(path) = env(CONFIG_OVERRIDE) {
        let path = PathBuf::from(path);
        if let Ok(rest) = path.strip_prefix("~")
            && let Some(home) = env("HOME")
        {
            return PathBuf::from(home).join(rest);
        }
        return path;
    }
    let home = env("HOME").map(PathBuf::from).unwrap_or_default();
    next_file(&home)
}

/// Settings-file `workspaces.newPlacement`: where a new workspace goes in
/// the personal sidebar order when its creator names no place. Same values
/// and default as the app's `NewWorkspacePlacement`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum NewWorkspacePlacement {
    /// First, below the home workspace's row, above every group. The default
    /// (Lawrence 2026-11-12: "by default all new workspaces should go to the
    /// top"), for every client and creator.
    #[default]
    Top,
    /// Right after the session's active workspace, in its group (`Top`
    /// when there is none, or it is the home workspace).
    AfterCurrent,
    /// After every row.
    Bottom,
}

thread_local! {
    /// A creation path that names its own place (reopen, Home): every
    /// workspace this thread creates meanwhile goes there. Unit tests set it
    /// too ([`NewWorkspacePlacement::set_for_test`]).
    static SCOPED: Cell<Option<NewWorkspacePlacement>> = const { Cell::new(None) };
}

/// The last value read, with the identity of the file it came from.
struct CachedPlacement {
    path: PathBuf,
    modified: Option<SystemTime>,
    len: u64,
    value: NewWorkspacePlacement,
}

/// So a creation only stats the file while it does not change.
static CACHE: Mutex<Option<CachedPlacement>> = Mutex::new(None);

#[derive(Default)]
struct PlacementField(NewWorkspacePlacement);

impl<'de> Deserialize<'de> for PlacementField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = PlacementField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, s: &str) -> Result<PlacementField, E> {
                Ok(PlacementField(match s {
                    "top" => NewWorkspacePlacement::Top,
                    "afterCurrent" => NewWorkspacePlacement::AfterCurrent,
                    "bottom" => NewWorkspacePlacement::Bottom,
                    _ => NewWorkspacePlacement::default(),
                }))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_unit<E: de::Error>(self) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_none<E: de::Error>(self) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<PlacementField, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(PlacementField::default())
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<PlacementField, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(PlacementField::default())
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct WorkspacesSection {
    new_placement: NewWorkspacePlacement,
}

impl<'de> Deserialize<'de> for WorkspacesSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = WorkspacesSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("workspaces object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<WorkspacesSection, A::Error> {
                let mut out = WorkspacesSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "newPlacement" {
                        out.new_placement = map.next_value::<PlacementField>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct PlacementDoc {
    placement: NewWorkspacePlacement,
}

impl<'de> Deserialize<'de> for PlacementDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = PlacementDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<PlacementDoc, A::Error> {
                let mut out = PlacementDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "workspaces" {
                        out.placement = map.next_value::<WorkspacesSection>()?.new_placement;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

impl NewWorkspacePlacement {
    /// The value in settings text `text`. A missing key, a value the app does
    /// not know and a file that does not parse give the default, as in the
    /// app (which reports the bad value as a diagnostic).
    pub fn from_config_text(text: &str) -> Self {
        let text = text.trim_start_matches('\u{feff}');
        parse_jsonc::<PlacementDoc>(text).map_or_else(|_| Self::default(), |doc| doc.placement)
    }

    /// The value a `workspace.create {placement}` names (`top`,
    /// `after_current`, `bottom`); `None` for any other text.
    pub fn from_wire(value: &str) -> Option<Self> {
        match value {
            "top" => Some(Self::Top),
            "after_current" => Some(Self::AfterCurrent),
            "bottom" => Some(Self::Bottom),
            _ => None,
        }
    }

    /// The value in the settings file at `path`; the default without one.
    /// Only a regular file is read (never a FIFO or a device).
    pub fn from_config_file(path: &Path) -> Self {
        let Ok(metadata) = std::fs::metadata(path) else { return Self::default() };
        if !metadata.is_file() {
            return Self::default();
        }
        let (modified, len) = (metadata.modified().ok(), metadata.len());
        let mut cache = CACHE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(cached) = cache.as_ref()
            && cached.path == path
            && (cached.modified, cached.len) == (modified, len)
        {
            return cached.value;
        }
        let value = std::fs::read_to_string(path)
            .map(|text| Self::from_config_text(&text))
            .unwrap_or_default();
        *cache = Some(CachedPlacement { path: path.to_path_buf(), modified, len, value });
        value
    }

    /// The value a workspace this daemon creates now uses: a scoped place
    /// ([`Self::scoped`]), else the settings file, read at each creation (a
    /// change applies to the next workspace with no reload). Unit tests
    /// never read the developer's file: they get the default.
    pub fn current() -> Self {
        if let Some(scoped) = SCOPED.with(Cell::get) {
            return scoped;
        }
        if cfg!(test) { Self::default() } else { Self::from_config_file(&config_path()) }
    }

    /// Runs `body` with every workspace this thread creates placed at
    /// `self`: a creation path that names its own place.
    pub fn scoped<T>(self, body: impl FnOnce() -> T) -> T {
        let _guard = ScopedPlacement(SCOPED.with(|cell| cell.replace(Some(self))));
        body()
    }

    /// The value [`Self::current`] gives on this thread until the guard drops.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_for_test(self) -> ScopedPlacement {
        ScopedPlacement(SCOPED.with(|cell| cell.replace(Some(self))))
    }
}

/// Restores the scoped placement that was set before.
pub struct ScopedPlacement(Option<NewWorkspacePlacement>);

impl Drop for ScopedPlacement {
    fn drop(&mut self) {
        SCOPED.with(|cell| cell.set(self.0));
    }
}

#[derive(Default)]
struct ResumeAgentsSection {
    resume_agents: OptBool,
}

impl<'de> Deserialize<'de> for ResumeAgentsSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ResumeAgentsSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("sessions object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<ResumeAgentsSection, A::Error> {
                let mut out = ResumeAgentsSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "resumeAgents" {
                        out.resume_agents = map.next_value()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct ResumeAgentsDoc {
    resume_agents: OptBool,
}

impl<'de> Deserialize<'de> for ResumeAgentsDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ResumeAgentsDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<ResumeAgentsDoc, A::Error> {
                let mut out = ResumeAgentsDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "sessions" {
                        out.resume_agents = map.next_value::<ResumeAgentsSection>()?.resume_agents;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// Settings-file `sessions.resumeAgents` ("Resume Agents After Restart"):
/// whether a terminal respawned after its host died (a crash or reboot)
/// runs its agent's resume (`claude --resume <id>`, `codex resume <id>`),
/// or the resume command a program in it reported (OSC 7577,
/// docs/program-resume.md).
/// On by default. A file that does not parse, or a value that is not a
/// boolean, gives `false`: the person's choice is unknown, so the resume is
/// only shown, never run.
pub fn resume_agents_from_config_text(text: &str) -> bool {
    if text.trim().is_empty() {
        return true;
    }
    let Ok(doc) = parse_jsonc::<ResumeAgentsDoc>(text) else { return false };
    match doc.resume_agents {
        OptBool::Missing | OptBool::Null => true,
        OptBool::Bool(on) => on,
        OptBool::Other => false,
    }
}

/// [`resume_agents_from_config_text`] of the settings file, read at each
/// respawn (a change applies with no reload); on without a file.
pub fn resume_agents() -> bool {
    session_flag(resume_agents_from_config_text)
}

#[derive(Default)]
struct SessionsAskSection {
    ask: OptBool,
    never: Option<Value>,
}

impl<'de> Deserialize<'de> for SessionsAskSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = SessionsAskSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("sessions object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<SessionsAskSection, A::Error> {
                let mut out = SessionsAskSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        "askAgentResume" => out.ask = map.next_value()?,
                        "agentResumeNeverAsk" => out.never = Some(map.next_value()?),
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct AgentResumeAskDoc {
    flat_ask: OptBool,
    nested_ask: OptBool,
    flat_never: Option<Value>,
    nested_never: Option<Value>,
}

impl<'de> Deserialize<'de> for AgentResumeAskDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = AgentResumeAskDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<AgentResumeAskDoc, A::Error> {
                let mut out = AgentResumeAskDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        AGENT_RESUME_ASK_KEY => out.flat_ask = map.next_value()?,
                        AGENT_RESUME_NEVER_KEY => out.flat_never = Some(map.next_value()?),
                        "sessions" => {
                            let sec = map.next_value::<SessionsAskSection>()?;
                            out.nested_ask = sec.ask;
                            out.nested_never = sec.never;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// Settings-file `sessions.askAgentResume` ("Offer Resume for Other Agents",
/// on by default) and `sessions.agentResumeNeverAsk` (the agents the person
/// answered "Never" for): whether the app may offer to turn on the hooks of
/// agent `agent` (a cmux-tui-hooks provider id) when its CLI starts in a
/// terminal. Each key is read nested (`{"sessions": {...}}`) or flat
/// (`"sessions.askAgentResume"`). A file that does not parse, or a value of
/// the wrong type, asks nothing: the person's choice is unknown, and an offer
/// they may have refused must not come back.
pub fn agent_resume_ask_from_config_text(text: &str, agent: &str) -> bool {
    let text = text.trim_start_matches('\u{feff}');
    if text.trim().is_empty() {
        return agent_resume_ask_applied(None, None, agent);
    }
    let Ok(doc) = parse_jsonc::<AgentResumeAskDoc>(text) else { return false };
    // A `false` in either form wins, as the Settings switch and a hand edit can
    // each write one form.
    let ask = match (doc.flat_ask, doc.nested_ask) {
        (OptBool::Other, _) | (_, OptBool::Other) => Some(Value::Bool(false)),
        (OptBool::Bool(false), _) | (_, OptBool::Bool(false)) => Some(Value::Bool(false)),
        (OptBool::Bool(true), _) | (_, OptBool::Bool(true)) => Some(Value::Bool(true)),
        _ => None,
    };
    // The never list is every agent either form names.
    let flat_never = doc.flat_never.filter(|v| !v.is_null());
    let nested_never = doc.nested_never.filter(|v| !v.is_null());
    let never = match (flat_never, nested_never) {
        (None, None) => None,
        (Some(Value::Array(mut a)), Some(Value::Array(b))) => {
            a.extend(b);
            Some(Value::Array(a))
        }
        (Some(Value::Array(a)), None) | (None, Some(Value::Array(a))) => Some(Value::Array(a)),
        _ => Some(Value::String(String::new())),
    };
    agent_resume_ask_applied(ask, never, agent)
}

/// The dotted settings keys of the resume offer (schemas/settings/source/sessions.json).
pub const AGENT_RESUME_ASK_KEY: &str = "sessions.askAgentResume";
pub const AGENT_RESUME_NEVER_KEY: &str = "sessions.agentResumeNeverAsk";

/// Whether to offer `agent`, from the file's values under what an administrator set
/// ([`cmux_config::managed::applied_to`]): asks unless `askAgentResume` is not `true` or the never
/// list names the agent. A value of the wrong type asks nothing.
fn agent_resume_ask_applied(ask: Option<Value>, never: Option<Value>, agent: &str) -> bool {
    let asks = match cmux_config::managed::applied_to(AGENT_RESUME_ASK_KEY, ask) {
        None | Some(Value::Null) => true,
        Some(Value::Bool(on)) => on,
        Some(_) => false,
    };
    asks && match cmux_config::managed::applied_to(AGENT_RESUME_NEVER_KEY, never) {
        None | Some(Value::Null) => true,
        Some(Value::Array(never)) => !never.iter().any(|id| id.as_str() == Some(agent)),
        Some(_) => false,
    }
}

/// [`agent_resume_ask_from_config_text`] of the settings file, read at each
/// agent start (a change applies with no reload); without a file, only what
/// an administrator set.
pub fn agent_resume_ask(agent: &str) -> bool {
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| agent_resume_ask_from_config_text(&text, agent))
            .unwrap_or(false),
        Ok(_) => false,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            agent_resume_ask_applied(None, None, agent)
        }
        Err(_) => false,
    }
}

fn session_flag(read: fn(&str) -> bool) -> bool {
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => {
            std::fs::read_to_string(&path).map(|text| read(&text)).unwrap_or(false)
        }
        Ok(_) => false,
        Err(error) => error.kind() == std::io::ErrorKind::NotFound,
    }
}

/// Settings' Ultra Connection Mode (`remote.ultra`) for the WireGuard
/// tunnels this Mac starts (Cloud, `wg hub`, the terminal client).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum UltraConnection {
    /// No repair data.
    Off,
    /// The default: no extra data on a clean link; repair data within
    /// about one round trip once packets are lost (cmux-wg `UltraChoice::Auto`).
    #[default]
    Auto,
    /// Repair data on every connection, about 2-3x the bytes
    /// (cmux-wg `UltraMode::SETTING`).
    Always,
}

/// Settings' Tailscale carrier policy (`transport.tailnetCarrier`). The
/// default is off. With direct-only, the tailnet address joins the race only
/// when tailscaled's LocalAPI reports a direct path, and must win it on round
/// trip; without Tailscale it adds nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TailnetCarrier {
    /// Do not add Tailscale addresses to races.
    #[default]
    Off,
    /// Add only paths tailscaled currently reports as direct.
    DirectOnly,
    /// Accepted for forward compatibility. Relayed paths remain excluded by
    /// the race helper until their cost is measured.
    On,
}

#[derive(Clone, Copy, Default)]
enum CarrierValue {
    #[default]
    Missing,
    Null,
    DirectOnly,
    On,
    Other,
}

impl<'de> Deserialize<'de> for CarrierValue {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CarrierValue;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, s: &str) -> Result<CarrierValue, E> {
                Ok(match s {
                    "direct-only" | "direct_only" => CarrierValue::DirectOnly,
                    "on" => CarrierValue::On,
                    _ => CarrierValue::Other,
                })
            }
            fn visit_unit<E: de::Error>(self) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Null)
            }
            fn visit_none<E: de::Error>(self) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Null)
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Other)
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Other)
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Other)
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Other)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<CarrierValue, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(CarrierValue::Other)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<CarrierValue, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(CarrierValue::Other)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct TransportSection {
    carrier: CarrierValue,
}

impl<'de> Deserialize<'de> for TransportSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = TransportSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("transport object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<TransportSection, A::Error> {
                let mut out = TransportSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "tailnetCarrier" {
                        out.carrier = map.next_value()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct TailnetCarrierDoc {
    nested: CarrierValue,
    flat: CarrierValue,
}

impl<'de> Deserialize<'de> for TailnetCarrierDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = TailnetCarrierDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<TailnetCarrierDoc, A::Error> {
                let mut out = TailnetCarrierDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        "transport" => out.nested = map.next_value::<TransportSection>()?.carrier,
                        "transport.tailnetCarrier" => out.flat = map.next_value()?,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// Parse `transport.tailnetCarrier`, with an environment override for tests.
pub fn tailnet_carrier_from_config_text(text: &str) -> TailnetCarrier {
    let Ok(doc) = parse_jsonc::<TailnetCarrierDoc>(text) else {
        return TailnetCarrier::default();
    };
    let chosen = match doc.nested {
        CarrierValue::Missing => doc.flat,
        other => other,
    };
    match chosen {
        CarrierValue::Missing | CarrierValue::Null | CarrierValue::Other => TailnetCarrier::Off,
        CarrierValue::DirectOnly => TailnetCarrier::DirectOnly,
        CarrierValue::On => TailnetCarrier::On,
    }
}

/// Current Tailscale carrier policy. `CMUX_TAILNET_CARRIER` wins for hermetic
/// tests and development runs.
pub fn tailnet_carrier() -> TailnetCarrier {
    if let Ok(value) = std::env::var("CMUX_TAILNET_CARRIER") {
        return match value.trim() {
            "direct-only" | "direct_only" => TailnetCarrier::DirectOnly,
            "on" => TailnetCarrier::On,
            _ => TailnetCarrier::Off,
        };
    }
    if cfg!(test) {
        return TailnetCarrier::Off;
    }
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| tailnet_carrier_from_config_text(&text))
            .unwrap_or_default(),
        _ => TailnetCarrier::default(),
    }
}

#[derive(Clone, Copy, Default)]
enum UltraField {
    #[default]
    Other,
    Off,
    Auto,
    Always,
}

impl<'de> Deserialize<'de> for UltraField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = UltraField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, s: &str) -> Result<UltraField, E> {
                Ok(match s {
                    "off" => UltraField::Off,
                    "always" => UltraField::Always,
                    "auto" => UltraField::Auto,
                    _ => UltraField::Other,
                })
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_unit<E: de::Error>(self) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_none<E: de::Error>(self) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<UltraField, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(UltraField::Other)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<UltraField, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(UltraField::Other)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct RemoteUltraSection {
    ultra: UltraField,
    ultra_mode: OptBool,
}

impl<'de> Deserialize<'de> for RemoteUltraSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = RemoteUltraSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("remote object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<RemoteUltraSection, A::Error> {
                let mut out = RemoteUltraSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        "ultra" => out.ultra = map.next_value()?,
                        "ultraMode" => out.ultra_mode = map.next_value()?,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct UltraDoc {
    remote: RemoteUltraSection,
}

impl<'de> Deserialize<'de> for UltraDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = UltraDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<UltraDoc, A::Error> {
                let mut out = UltraDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "remote" {
                        out.remote = map.next_value()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// [`UltraConnection`] of a settings file: `remote.ultra` (`"off"`,
/// `"auto"`, `"always"`); without it, the retired toggle `remote.ultraMode`
/// set to `true` is Always. Anything else, and a file that does not parse,
/// is the default, Auto.
pub fn ultra_from_config_text(text: &str) -> UltraConnection {
    let Ok(doc) = parse_jsonc::<UltraDoc>(text) else {
        return UltraConnection::default();
    };
    match doc.remote.ultra {
        UltraField::Off => UltraConnection::Off,
        UltraField::Always => UltraConnection::Always,
        UltraField::Auto => UltraConnection::Auto,
        UltraField::Other if doc.remote.ultra_mode == OptBool::Bool(true) => {
            UltraConnection::Always
        }
        UltraField::Other => UltraConnection::default(),
    }
}

/// [`ultra_from_config_text`] of the settings file, read when a tunnel
/// starts (a change applies to the next connection with no reload); Auto
/// without a file, and always Auto in unit tests.
pub fn ultra() -> UltraConnection {
    if cfg!(test) {
        return UltraConnection::default();
    }
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| ultra_from_config_text(&text))
            .unwrap_or_default(),
        _ => UltraConnection::default(),
    }
}

/// The default of `remote.agentShareIdleMinutes`: sharing an owner's agent turned on turns
/// itself off after this many minutes with no viewer.
pub const AGENT_SHARE_IDLE_MINUTES_DEFAULT: u64 = 15;
/// The schema's range of `remote.agentShareIdleMinutes` (schemas/settings/source/machines.json).
pub const AGENT_SHARE_IDLE_MINUTES_RANGE: std::ops::RangeInclusive<u64> = 1..=240;

#[derive(Default)]
struct OptU64(Option<u64>);

impl<'de> Deserialize<'de> for OptU64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptU64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_u64<E: de::Error>(self, v: u64) -> Result<OptU64, E> {
                Ok(OptU64(Some(v)))
            }
            fn visit_i64<E: de::Error>(self, v: i64) -> Result<OptU64, E> {
                Ok(OptU64(u64::try_from(v).ok()))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<OptU64, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptU64(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<OptU64, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptU64(None))
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct RemoteShareIdleSection {
    minutes: Option<u64>,
}

impl<'de> Deserialize<'de> for RemoteShareIdleSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = RemoteShareIdleSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("remote object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<RemoteShareIdleSection, A::Error> {
                let mut out = RemoteShareIdleSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "agentShareIdleMinutes" {
                        out.minutes = map.next_value::<OptU64>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct ShareIdleDoc {
    minutes: Option<u64>,
}

impl<'de> Deserialize<'de> for ShareIdleDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ShareIdleDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<ShareIdleDoc, A::Error> {
                let mut out = ShareIdleDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "remote" {
                        out.minutes = map.next_value::<RemoteShareIdleSection>()?.minutes;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// `remote.agentShareIdleMinutes` of a settings file: a whole number in the schema's range;
/// anything else, and a file that does not parse, is the default (15).
pub fn agent_share_idle_minutes_from_config_text(text: &str) -> u64 {
    parse_jsonc::<ShareIdleDoc>(text)
        .ok()
        .and_then(|doc| doc.minutes)
        .filter(|minutes| AGENT_SHARE_IDLE_MINUTES_RANGE.contains(minutes))
        .unwrap_or(AGENT_SHARE_IDLE_MINUTES_DEFAULT)
}

/// [`agent_share_idle_minutes_from_config_text`] of the settings file, read each time an agent's
/// share arms its timer; the default without a file, and always the default in unit tests.
pub fn agent_share_idle_minutes() -> u64 {
    if cfg!(test) {
        return AGENT_SHARE_IDLE_MINUTES_DEFAULT;
    }
    let path = config_path();
    match std::fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => std::fs::read_to_string(&path)
            .map(|text| agent_share_idle_minutes_from_config_text(&text))
            .unwrap_or(AGENT_SHARE_IDLE_MINUTES_DEFAULT),
        _ => AGENT_SHARE_IDLE_MINUTES_DEFAULT,
    }
}

/// The dotted settings key of AutoCloud (schemas/settings/source/machines.json, a hidden toggle,
/// default off): Auto may start a chat on a Cloud machine, and the hybrid chat start is on
/// (`cmux-tui` `feature_flags::hybrid_chat_start_flag`).
pub const AUTO_CLOUD_KEY: &str = "cloud.autoCloud";

/// Legacy Labs key retained so older settings payloads and test fixtures continue to parse.
pub const LABS_AUTO_CLOUD_KEY: &str = "labs.autoCloud";

/// Turns the `labs.autoCloud` flag on (`1`, `true`, `on`, `yes`) or off (`0`, `false`, `off`,
/// `no`) for this process whatever the settings file says: the AutoCloud integration tests and a
/// developer's own runs. Anything else, or unset, leaves it to the file.
pub const LABS_AUTO_CLOUD_ENV: &str = "CMUX_LABS_AUTOCLOUD";

/// [`LABS_AUTO_CLOUD_ENV`] of `value`: `Some` when it says on or off.
pub fn labs_auto_cloud_env_value(value: Option<&str>) -> Option<bool> {
    let v = value?.trim();
    match v.len() {
        1 => match v.as_bytes().first().copied() {
            Some(b'1') => Some(true),
            Some(b'0') => Some(false),
            _ => None,
        },
        2 => {
            if v.eq_ignore_ascii_case("on") {
                Some(true)
            } else if v.eq_ignore_ascii_case("no") {
                Some(false)
            } else {
                None
            }
        }
        3 => {
            if v.eq_ignore_ascii_case("yes") {
                Some(true)
            } else if v.eq_ignore_ascii_case("off") {
                Some(false)
            } else {
                None
            }
        }
        4 if v.eq_ignore_ascii_case("true") => Some(true),
        5 if v.eq_ignore_ascii_case("false") => Some(false),
        _ => None,
    }
}

/// [`LABS_AUTO_CLOUD_ENV`] of this process.
pub fn labs_auto_cloud_env() -> Option<bool> {
    labs_auto_cloud_env_value(std::env::var(LABS_AUTO_CLOUD_ENV).ok().as_deref())
}

/// Whether a parsed settings document turns the `labs.autoCloud` flag on: a JSON `true` at the
/// flat key (`"labs.autoCloud"`) or nested (`{"labs": {"autoCloud": …}}`), the flat key winning.
pub fn labs_auto_cloud_in(document: &Value) -> bool {
    labs_auto_cloud_value(document) == Some(true)
}

fn labs_auto_cloud_value(document: &Value) -> Option<bool> {
    document
        .get(LABS_AUTO_CLOUD_KEY)
        .or_else(|| document.get("labs").and_then(|labs| labs.get("autoCloud")))
        .and_then(Value::as_bool)
}

#[derive(Default)]
struct AutoCloudSection {
    auto_cloud: OptBool,
}

impl<'de> Deserialize<'de> for AutoCloudSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = AutoCloudSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("section object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<AutoCloudSection, A::Error> {
                let mut out = AutoCloudSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "autoCloud" {
                        out.auto_cloud = map.next_value()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct LabsAutoCloudDoc {
    flat: OptBool,
    nested: OptBool,
}

impl<'de> Deserialize<'de> for LabsAutoCloudDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = LabsAutoCloudDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<LabsAutoCloudDoc, A::Error> {
                let mut out = LabsAutoCloudDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        LABS_AUTO_CLOUD_KEY => out.flat = map.next_value()?,
                        "labs" => out.nested = map.next_value::<AutoCloudSection>()?.auto_cloud,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// [`labs_auto_cloud_in`] of a settings file's text, under what an administrator set; a file that
/// does not parse is off. [`LABS_AUTO_CLOUD_ENV`] wins when it says on or off.
pub fn labs_auto_cloud_from_config_text(text: &str) -> bool {
    if let Some(on) = labs_auto_cloud_env() {
        return on;
    }
    let text = text.trim_start_matches('\u{feff}');
    let file = parse_jsonc::<LabsAutoCloudDoc>(text).ok().and_then(|doc| {
        let chosen = match doc.flat {
            OptBool::Missing => doc.nested,
            other => other,
        };
        match chosen {
            OptBool::Bool(on) => Some(Value::Bool(on)),
            _ => None,
        }
    });
    cmux_config::managed::applied_to(LABS_AUTO_CLOUD_KEY, file).as_ref().and_then(Value::as_bool)
        == Some(true)
}

#[derive(Default)]
struct CloudAutoCloudDoc {
    flat: OptBool,
    nested: OptBool,
}

impl<'de> Deserialize<'de> for CloudAutoCloudDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CloudAutoCloudDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<CloudAutoCloudDoc, A::Error> {
                let mut out = CloudAutoCloudDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        AUTO_CLOUD_KEY => out.flat = map.next_value()?,
                        "cloud" => out.nested = map.next_value::<AutoCloudSection>()?.auto_cloud,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// `cloud.autoCloud` of a settings file, flat (`"cloud.autoCloud"`) or nested
/// (`{"cloud": {"autoCloud": …}}`), under what an administrator set
/// ([`cmux_config::managed::applied_to`]): `Some` of a boolean, a `false` in either form winning
/// over a `true` in the other; None when no form holds a boolean or the file does not parse.
pub fn auto_cloud_from_config_text(text: &str) -> Option<bool> {
    auto_cloud_applied(auto_cloud_file_value(text))
}

fn auto_cloud_file_value(text: &str) -> Option<Value> {
    let text = text.trim_start_matches('\u{feff}');
    let doc = parse_jsonc::<CloudAutoCloudDoc>(text).ok()?;
    let flat = match doc.flat {
        OptBool::Bool(b) => Some(b),
        _ => None,
    };
    let nested = match doc.nested {
        OptBool::Bool(b) => Some(b),
        _ => None,
    };
    match (flat, nested) {
        (Some(false), _) | (_, Some(false)) => Some(Value::Bool(false)),
        (flat, nested) => flat.or(nested).map(Value::Bool),
    }
}

fn auto_cloud_applied(file: Option<Value>) -> Option<bool> {
    cmux_config::managed::applied_to(AUTO_CLOUD_KEY, file).as_ref().and_then(Value::as_bool)
}

/// [`auto_cloud_from_config_text`] of the settings file at `path`; without a readable file, only
/// what an administrator set.
pub fn auto_cloud_from_config_file(path: &Path) -> Option<bool> {
    match std::fs::read_to_string(path) {
        Ok(text) => auto_cloud_from_config_text(&text),
        Err(_) => auto_cloud_applied(None),
    }
}

/// [`auto_cloud_from_config_file`] of the app's settings file ([`config_path`]), read at each call
/// so a change applies to the next chat start with no reload; always None in unit tests.
pub fn auto_cloud() -> Option<bool> {
    if cfg!(test) {
        return None;
    }
    auto_cloud_from_config_file(&config_path())
}

/// Settings-file `agents.cmuxMcp` ("Give Agents cmux’s Tools"): whether
/// agents cmux starts get its `cmux` MCP server (which carries cmux Computer
/// Use): a Claude Code or Codex typed into a cmux terminal (the `claude` and
/// `codex` shims, each launch) and the app's agent chats (acpmux, which reads
/// the same key: `acpmux::agent_tools::agents_get_cmux`). Only through the
/// launch: cmux never writes an agent's own config. On by default (cmux's
/// tools come with the app); Settings > Agents turns it off.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AgentsCmuxMcp {
    /// The default (no value, `"on"`, or anything but `"off"`): agents cmux
    /// starts get the server, and it serves them (as `"mcp": {"enabled":
    /// true}` does, unless that key says otherwise).
    #[default]
    On,
    /// The person turned it off: agents cmux starts get no `cmux` server.
    Off,
}

#[derive(Default)]
struct AgentsMcpSection {
    cmux_mcp: Option<Value>,
    claude: OptBool,
    codex: OptBool,
}

impl<'de> Deserialize<'de> for AgentsMcpSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = AgentsMcpSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("agents object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<AgentsMcpSection, A::Error> {
                let mut out = AgentsMcpSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        "cmuxMcp" => out.cmux_mcp = Some(map.next_value()?),
                        "cmuxMcpClaude" => out.claude = map.next_value()?,
                        "cmuxMcpCodex" => out.codex = map.next_value()?,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct AgentsMcpDoc {
    flat_mcp: Option<Value>,
    nested_mcp: Option<Value>,
    flat_claude: OptBool,
    nested_claude: OptBool,
    flat_codex: OptBool,
    nested_codex: OptBool,
}

impl<'de> Deserialize<'de> for AgentsMcpDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = AgentsMcpDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<AgentsMcpDoc, A::Error> {
                let mut out = AgentsMcpDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        AgentsCmuxMcp::KEY => out.flat_mcp = Some(map.next_value()?),
                        "agents.cmuxMcpClaude" => out.flat_claude = map.next_value()?,
                        "agents.cmuxMcpCodex" => out.flat_codex = map.next_value()?,
                        "agents" => {
                            let sec = map.next_value::<AgentsMcpSection>()?;
                            out.nested_mcp = sec.cmux_mcp;
                            out.nested_claude = sec.claude;
                            out.nested_codex = sec.codex;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

impl AgentsMcpDoc {
    fn mcp_file_value(self) -> Option<Value> {
        if self.flat_mcp.as_ref().and_then(Value::as_str) == Some("off") {
            return self.flat_mcp;
        }
        if self.nested_mcp.as_ref().and_then(Value::as_str) == Some("off") {
            return self.nested_mcp;
        }
        self.flat_mcp.or(self.nested_mcp)
    }
}

impl AgentsCmuxMcp {
    /// The dotted settings key.
    pub const KEY: &'static str = "agents.cmuxMcp";

    /// The value in the settings text, flat (`"agents.cmuxMcp"`) or nested
    /// (`{"agents": {"cmuxMcp": …}}`), as the app's settings owner writes
    /// either, under what an administrator set ([`cmux_config::managed::applied_to`]).
    /// Only `"off"` is `Off`, and an `"off"` in either form wins over the
    /// other; a file that does not parse is `On`.
    pub fn from_config_text(text: &str) -> Self {
        let text = text.trim_start_matches('\u{feff}');
        let file = parse_jsonc::<AgentsMcpDoc>(text).ok().and_then(AgentsMcpDoc::mcp_file_value);
        Self::applied(file)
    }

    fn applied(file: Option<Value>) -> Self {
        match cmux_config::managed::applied_to(Self::KEY, file).as_ref().and_then(Value::as_str) {
            Some("off") => Self::Off,
            _ => Self::On,
        }
    }

    /// The value in the settings file at `path`; `On` without one.
    pub fn from_config_file(path: &Path) -> Self {
        match std::fs::read_to_string(path) {
            Ok(text) => Self::from_config_text(&text),
            Err(_) => Self::applied(None),
        }
    }

    /// The value in the app's settings file ([`config_path`]), read at each
    /// call so a change applies to the next agent launch with no reload.
    pub fn current() -> Self {
        Self::from_config_file(&config_path())
    }

    /// The per-agent switch under the answer (cmux#49395): `agents.cmuxMcpClaude`
    /// for `claude`, `agents.cmuxMcpCodex` for `codex` (a `cmux setup mcp`
    /// client id); `None` for any other agent, which follows the answer alone.
    /// acpmux reads the same keys (`acpmux::agent_tools::agent_switch_key`).
    pub fn agent_key(agent: &str) -> Option<&'static str> {
        match agent {
            "claude" => Some("agents.cmuxMcpClaude"),
            "codex" => Some("agents.cmuxMcpCodex"),
            _ => None,
        }
    }

    /// The answer for one agent: `Off` when the answer is off or the person
    /// switched that agent off (`false` at [`Self::agent_key`]); no value,
    /// `true` or anything else keeps the answer.
    pub fn from_config_text_for(text: &str, agent: &str) -> Self {
        let text = text.trim_start_matches('\u{feff}');
        let Ok(doc) = parse_jsonc::<AgentsMcpDoc>(text) else {
            return Self::applied(None);
        };
        let (flat_agent, nested_agent) = match agent {
            "claude" => (doc.flat_claude, doc.nested_claude),
            "codex" => (doc.flat_codex, doc.nested_codex),
            _ => (OptBool::Missing, OptBool::Missing),
        };
        let choice = Self::applied(doc.mcp_file_value());
        if choice != Self::On {
            return choice;
        }
        let chosen = match flat_agent {
            OptBool::Missing => nested_agent,
            other => other,
        };
        if chosen == OptBool::Bool(false) { Self::Off } else { choice }
    }

    /// [`Self::from_config_text_for`] over the settings file at `path`.
    pub fn from_config_file_for(path: &Path, agent: &str) -> Self {
        std::fs::read_to_string(path)
            .map(|text| Self::from_config_text_for(&text, agent))
            .unwrap_or_default()
    }

    /// [`Self::current`] for one agent (the `claude` and `codex` shims).
    pub fn current_for(agent: &str) -> Self {
        Self::from_config_file_for(&config_path(), agent)
    }

    /// Whether the shims pass the cmux server to an agent launched in a cmux
    /// terminal: unless the person turned it off.
    pub fn injects(self) -> bool {
        self == Self::On
    }

    /// The settings value (`on`, `off`).
    pub fn as_str(self) -> &'static str {
        match self {
            Self::On => "on",
            Self::Off => "off",
        }
    }
}

/// JSONC to JSON (`cmux_json::strip_jsonc`, shared with the phone host).
pub use cmux_json::strip_jsonc;

#[cfg(test)]
#[path = "user_settings_tests.rs"]
mod tests;
