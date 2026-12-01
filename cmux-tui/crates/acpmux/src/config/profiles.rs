//! Harness profile files (BRING-YOUR-OWN-HARNESS H1): one declarative TOML
//! file per harness, also accepted in cmux-next.json `agents.harnesses` and in a
//! managed (company) folder. Each file maps onto one [`HarnessProfile`]; the
//! extra display, capability, auth and sessions data goes to [`ProfileMeta`].
//!
//! Sources, the first one wins for an id:
//! 1. managed: `/Library/Application Support/cmux/harnesses/*.toml` (macOS),
//!    `/etc/cmux/harnesses/*.toml` (other unix);
//! 2. user files: `$XDG_CONFIG_HOME/cmux/harnesses/*.toml`, default
//!    `~/.config/cmux/harnesses/` (`~/.config/cmux-next/harnesses/` on macOS);
//! 3. cmux-next.json `agents.harnesses` (never classic cmux's cmux.json: the
//!    app copies its keys into cmux-next.json once the person accepts the
//!    Classic import).
//!
//! acpmux's own config.json and PATH discovery rank below all three
//! (`Config::join_profiles`). One bad file never stops the others: it gets a
//! [`Diagnostic`] and its id is left out. Diagnostics never carry env values.
//!
//! Env values may be references, resolved only when a harness starts
//! ([`resolve_env_refs`]): `{ keychain = "service[/account]" }` (TOML) or the
//! string `${keychain:service[/account]}`, and `{ env = "VAR" }` or
//! `${env:VAR}` (the login environment). A managed file may not hold a
//! literal value under a secret-looking key; a user file gets a warning.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::{DeclaredModel, HarnessKind, HarnessProfile, PermissionPolicy};

#[path = "profile_env.rs"]
mod env_refs;
#[path = "profile_sessions.rs"]
mod sessions;
use env_refs::is_reference;
pub use env_refs::{
    env_ref_names, file_secret, file_secret_unwrapped, has_env_refs, has_keychain_refs,
    keychain_lookup, parse_security_password, resolve_env_refs,
};
pub use sessions::{
    FieldSelector, SESSION_BUILTIN_ADAPTERS, SESSION_DATA_ADAPTERS, SESSION_FIELDS, SessionsResume,
    SessionsSpec, check_sessions,
};

/// Largest profile file read, in bytes.
pub const MAX_PROFILE_BYTES: u64 = 64 * 1024;
pub use super::harness_icon::MAX_ICON_BYTES;
use super::harness_icon::{IconValue, LoadedIcon};
/// Built-in icon names a profile may use instead of a file (any agent mark id
/// from design/agent-icons works too; see `harness_icon`).
pub const BUILTIN_ICONS: &[&str] =
    &["claude", "openai", "codex", "opencode", "pi", "gemini", "meta", "terminal", "generic"];
/// Effort ids a profile may declare (the catalog's protocol ids).
pub const EFFORT_IDS: &[&str] = &["none", "minimal", "low", "medium", "high", "xhigh", "max"];

/// Where profile files come from.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProfileSources {
    /// Managed (company) folders, highest precedence first.
    pub managed: Vec<PathBuf>,
    /// The user's harness folder: every write (`cmux harness add`, icons,
    /// endpoints) goes here.
    pub user_dir: Option<PathBuf>,
    /// The person's folder (`~/.config/cmux/harnesses`, `cmux-next` on macOS) when a DEV build keeps
    /// `user_dir` in its own acpmux home: read below `user_dir`, never written,
    /// so a DEV build offers the person's own harnesses (`claude-pool`) without
    /// putting its test profiles in front of shipped builds.
    pub person_dir: Option<PathBuf>,
    /// cmux-next.json (its `agents.harnesses` object).
    pub cmux_json: Option<PathBuf>,
}

impl ProfileSources {
    /// The folders of this user and machine. A DEV build keeps its user
    /// folder in its own acpmux home ([`build_harness_dir`]).
    pub fn current() -> Self {
        let xdg = std::env::var_os("XDG_CONFIG_HOME").filter(|v| !v.is_empty());
        let explicit_config = xdg.is_some();
        let config_base =
            xdg.map(PathBuf::from).or_else(|| dirs::home_dir().map(|h| h.join(".config")));
        // cmux NEXT's own folder (`cmux-next` on macOS) holds the harnesses.
        let config_dir = config_base.as_ref().map(|base| base.join(cmux_config::NEXT_DIR));
        let managed = if std::env::consts::OS == "macos" {
            PathBuf::from("/Library/Application Support/cmux/harnesses")
        } else {
            PathBuf::from("/etc/cmux/harnesses")
        };
        // A run that names its config root (a test, a capture script) gets it.
        let build_dir = (!explicit_config)
            .then(|| build_harness_dir(&crate::config::home(), &crate::config::default_home()))
            .flatten();
        Self::with_build_dir(managed, config_dir, build_dir)
    }

    /// The sources for the managed folder, the person's config folder
    /// (`~/.config/cmux`, `~/.config/cmux-next` on macOS), cmux-next.json
    /// and a DEV build's own harness folder, if any.
    fn with_build_dir(
        managed: PathBuf,
        config_dir: Option<PathBuf>,
        build_dir: Option<PathBuf>,
    ) -> Self {
        let person = config_dir.as_ref().map(|d| d.join("harnesses"));
        let (user_dir, person_dir) = match build_dir {
            Some(build) => (Some(build), person),
            None => (person, None),
        };
        Self {
            managed: vec![managed],
            user_dir,
            person_dir,
            cmux_json: Some(crate::user_settings::resolved_path()),
        }
    }

    /// Every folder profile files load from, in precedence order.
    pub fn folders(&self) -> impl Iterator<Item = &PathBuf> + Clone {
        self.managed.iter().chain(self.user_dir.iter()).chain(self.person_dir.iter())
    }

    /// No sources (a config built in code).
    pub fn none() -> Self {
        Self::default()
    }
}

/// The user harness folder of a DEV build: `<home>/harnesses` when the acpmux
/// home `home` is a DEV or staging build's own (`<root>/builds/<key>`, see
/// `BuildIdentity::acpmux_home`) or an old tag home (`<root>/tags/<tag>`);
/// `root` is the default acpmux home. `None` for every other home: NIGHTLY,
/// cmux NEXT, RC, release and a standalone acpmux keep the person's folder.
///
/// The user folder (`~/.config/cmux-next/harnesses`) is per person, not per
/// build, so a profile a DEV build or a dogfood script wrote there showed in
/// every shipped build's model picker (hq#2569 item 11: a fake agent "P"
/// with models m1 and m2 in cmux NEXT). A DEV build never writes it; it still
/// reads it below its own folder ([`ProfileSources::person_dir`]), or the
/// person's harnesses (issue 46025: "Claude Code (pool internal)") vanish from
/// every DEV build's picker.
pub fn build_harness_dir(home: &Path, root: &Path) -> Option<PathBuf> {
    use cmux_agent_pane_policy::build_identity::{BuildIdentity, BuildKind};
    let parent = home.parent()?;
    let key = home.file_name()?.to_str()?;
    let dev = if parent == root.join("tags") {
        true
    } else if parent == root.join("builds") {
        // A key is the bundle id, plus `--<hash>` and/or `--<tag>` (a bundle
        // that ships a tag its id does not end in, `com.cmuxterm.app.rc--lab`).
        // `component` and `tag_slug` collapse runs of `-`, so `--` is only
        // ever a separator and the part before it is the id whose kind decides.
        let bundle_id = key.split("--").next().unwrap_or(key);
        let kind = BuildIdentity::new(Some(bundle_id), None).kind();
        !matches!(kind, BuildKind::Nightly | BuildKind::Release | BuildKind::Rc)
    } else {
        false
    };
    dev.then(|| home.join("harnesses"))
}

/// Where a loaded profile came from.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum ProfileSource {
    Managed,
    #[default]
    UserFile,
    CmuxJson,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Severity {
    Error,
    Warning,
}

/// One problem in one profile source, with the fix when there is one.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Diagnostic {
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub severity: Severity,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fix: Option<String>,
}

impl Diagnostic {
    pub fn error(path: &str, id: Option<&str>, message: String, fix: Option<String>) -> Self {
        Self {
            path: path.to_owned(),
            id: id.map(str::to_owned),
            severity: Severity::Error,
            message,
            fix,
        }
    }
    pub fn warning(path: &str, id: Option<&str>, message: String, fix: Option<String>) -> Self {
        Self { severity: Severity::Warning, ..Self::error(path, id, message, fix) }
    }
}

/// What the picker may offer for a harness. The session's live ACP config
/// options still win when the harness reports them.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Capabilities {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub effort: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast: Option<bool>,
    #[serde(default, alias = "permission_modes", skip_serializing_if = "Option::is_none")]
    pub permission_modes: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume: Option<bool>,
}

/// How a user logs in to the harness. No secrets: shown in doctor and in
/// the picker's "unavailable" reason.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AuthNotes {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub login: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub docs: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub check: Vec<String>,
}

/// Catalog metadata for one declared model (M2 user layer input).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ModelDetail {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub short_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub efforts: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
}

/// What a profile file says beyond the [`HarnessProfile`] itself.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ProfileMeta {
    pub source: ProfileSource,
    /// The file (or cmux.json) the profile came from.
    pub source_path: String,
    #[serde(skip)]
    pub content_revision: Option<String>,
    #[serde(skip)]
    pub credential_instance: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cloud_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub endpoint_preset: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    /// The `icon` value: an agent mark id, a glyph, an emoji, an SF Symbol
    /// name, or an absolute path to the icon file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    /// The parsed icon and a file's bytes, for `iconSpec` (`harness_icon`).
    #[serde(skip)]
    pub loaded_icon: LoadedIcon,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<Capabilities>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth: Option<AuthNotes>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sessions: Option<SessionsSpec>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models_command: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub model_details: Vec<ModelDetail>,
    /// The agent whose cmux hooks report status for a terminal harness.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hooks: Option<String>,
    /// `no_model = true`: the harness calls no model (a bench or probe agent `acpmux cli-agent`
    /// wraps, `/bin/echo`), so its chats spend nothing. Declared, never inferred from the argv:
    /// `cli-agent` can wrap a model CLI too. Its chats' `usageStats` read zero tokens, stamped
    /// each pass (`hub/usage_view.rs`), where no transcript would leave them null (unmetered).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub no_model: bool,
}

/// Every profile from every source, and every problem found.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct LoadedProfiles {
    pub profiles: BTreeMap<String, (HarnessProfile, ProfileMeta)>,
    pub diagnostics: Vec<Diagnostic>,
}

// ------------------------------------------------------------- file shape

#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
enum Protocol {
    #[default]
    Acp,
    Terminal,
    ClaudeStdio,
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum EnvValue {
    Plain(String),
    Keychain { keychain: String },
    Env { env: String },
}

#[derive(Debug, Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct FileDefaults {
    model: Option<String>,
    effort: Option<String>,
    policy: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum FileModel {
    Id(String),
    Full(FileModelFull),
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct FileModelFull {
    id: String,
    name: Option<String>,
    #[serde(alias = "shortName")]
    short_name: Option<String>,
    family: Option<String>,
    #[serde(default)]
    efforts: Vec<String>,
    #[serde(alias = "defaultEffort")]
    default_effort: Option<String>,
    fast: Option<bool>,
    #[serde(alias = "contextWindow")]
    context_window: Option<u64>,
}

#[derive(Debug, Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct FileModels {
    #[serde(default)]
    list: Vec<FileModel>,
    #[serde(default)]
    command: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct ProfileFile {
    schema: Option<u32>,
    cloud_enabled: Option<bool>,
    endpoint_preset: Option<String>,
    /// Required in a file; in cmux.json the object key is the id.
    id: Option<String>,
    name: Option<String>,
    icon: Option<String>,
    family: Option<String>,
    description: Option<String>,
    #[serde(default)]
    protocol: Protocol,
    command: String,
    #[serde(default)]
    args: Vec<String>,
    fallback: Option<String>,
    #[serde(default)]
    env: BTreeMap<String, EnvValue>,
    defaults: Option<FileDefaults>,
    capabilities: Option<Capabilities>,
    models: Option<FileModels>,
    auth: Option<AuthNotes>,
    sessions: Option<SessionsSpec>,
    hooks: Option<String>,
    #[serde(default, alias = "noModel")]
    no_model: bool,
}

// ---------------------------------------------------------------- loading

/// Load every profile from `sources`, first source wins for an id.
pub fn load(sources: &ProfileSources) -> LoadedProfiles {
    let mut out = LoadedProfiles::default();
    for dir in &sources.managed {
        load_dir(dir, ProfileSource::Managed, &mut out);
    }
    if let Some(dir) = &sources.user_dir {
        load_dir(dir, ProfileSource::UserFile, &mut out);
    }
    if let Some(dir) = &sources.person_dir {
        load_person_dir(dir, &mut out);
    }
    if let Some(path) = &sources.cmux_json {
        load_cmux_json(path, &mut out);
    }
    check_fallbacks(&mut out);
    out
}

/// The person's folder under a DEV build's own: an id the build already has
/// (a copy made into its folder) quietly keeps the build's, with no
/// "defines it too" warning; the file's other problems still show.
fn load_person_dir(dir: &Path, out: &mut LoadedProfiles) {
    let mut person = LoadedProfiles::default();
    load_dir(dir, ProfileSource::UserFile, &mut person);
    let taken = |id: &Option<String>| id.as_ref().is_some_and(|id| out.profiles.contains_key(id));
    person.diagnostics.retain(|d| !taken(&d.id));
    out.diagnostics.append(&mut person.diagnostics);
    for (id, entry) in person.profiles {
        out.profiles.entry(id).or_insert(entry);
    }
}

fn load_dir(dir: &Path, source: ProfileSource, out: &mut LoadedProfiles) {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
        Err(e) => {
            out.diagnostics.push(Diagnostic::error(
                &dir.to_string_lossy(),
                None,
                format!("cannot read the folder: {e}"),
                None,
            ));
            return;
        }
    };
    let mut files: Vec<PathBuf> = entries
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "toml"))
        .collect();
    files.sort();
    for path in files {
        let text = match read_profile_file(&path, source) {
            Ok(text) => text,
            Err(d) => {
                out.diagnostics.push(d);
                continue;
            }
        };
        let stem = path.file_stem().map(|s| s.to_string_lossy().into_owned());
        let parsed = parse_profile_toml(&text, &path, stem.as_deref(), source);
        let parsed = parsed.map(|(id, profile, mut meta, warnings)| {
            if source == ProfileSource::UserFile
                && crate::byo_endpoint::Kind::of_env(&profile.env).is_some()
            {
                meta.content_revision = Some(content_revision(&text));
            }
            (id, profile, meta, warnings)
        });
        insert(out, parsed);
    }
}

pub(crate) fn content_revision(text: &str) -> String {
    use sha2::{Digest, Sha256};
    format!("{:x}", Sha256::digest(text.as_bytes()))
}

/// The file's text after the size, type and owner checks: a profile runs a
/// program with the user's rights, so nobody else may be able to change it.
#[cfg(unix)]
fn read_profile_file(path: &Path, source: ProfileSource) -> Result<String, Diagnostic> {
    use std::os::unix::fs::MetadataExt;
    let shown = path.to_string_lossy().into_owned();
    let meta = std::fs::metadata(path)
        .map_err(|e| Diagnostic::error(&shown, None, format!("cannot read the file: {e}"), None))?;
    if !meta.is_file() {
        return Err(Diagnostic::error(&shown, None, "not a regular file".into(), None));
    }
    if meta.len() > MAX_PROFILE_BYTES {
        return Err(Diagnostic::error(
            &shown,
            None,
            format!("the file is larger than {MAX_PROFILE_BYTES} bytes"),
            None,
        ));
    }
    let uid = unsafe { libc::getuid() };
    let owner_ok = meta.uid() == uid || (source == ProfileSource::Managed && meta.uid() == 0);
    if !owner_ok || meta.mode() & 0o022 != 0 {
        return Err(Diagnostic::error(
            &shown,
            None,
            "another user can change this file, and a profile runs a program with your rights"
                .into(),
            Some(format!("chmod go-w {shown}")),
        ));
    }
    std::fs::read_to_string(path)
        .map_err(|e| Diagnostic::error(&shown, None, format!("cannot read the file: {e}"), None))
}
/// Windows: the owner and access list say whether another user can change
/// the file (`owner_only.rs`; SYSTEM and Administrators count as root does).
#[cfg(windows)]
fn read_profile_file(path: &Path, _source: ProfileSource) -> Result<String, Diagnostic> {
    let shown = path.to_string_lossy().into_owned();
    let meta = std::fs::metadata(path)
        .map_err(|e| Diagnostic::error(&shown, None, format!("cannot read the file: {e}"), None))?;
    if !meta.is_file() {
        return Err(Diagnostic::error(&shown, None, "not a regular file".into(), None));
    }
    if meta.len() > MAX_PROFILE_BYTES {
        return Err(Diagnostic::error(
            &shown,
            None,
            format!("the file is larger than {MAX_PROFILE_BYTES} bytes"),
            None,
        ));
    }
    match crate::owner_only::changer_other_than_us(path) {
        Ok(None) => {}
        Ok(Some(sid)) => {
            return Err(Diagnostic::error(
                &shown,
                None,
                format!(
                    "another user ({sid}) can change this file, and a profile runs a program with your rights"
                ),
                Some(format!("icacls \"{shown}\" /inheritance:r /grant:r \"%USERNAME%:F\"")),
            ));
        }
        Err(e) => {
            return Err(Diagnostic::error(
                &shown,
                None,
                format!("cannot read the file's access list: {e}"),
                None,
            ));
        }
    }
    std::fs::read_to_string(path)
        .map_err(|e| Diagnostic::error(&shown, None, format!("cannot read the file: {e}"), None))
}

fn load_cmux_json(path: &Path, out: &mut LoadedProfiles) {
    let shown = path.to_string_lossy().into_owned();
    let text = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
        Err(e) => {
            out.diagnostics.push(Diagnostic::error(
                &shown,
                None,
                format!("cannot read: {e}"),
                None,
            ));
            return;
        }
    };
    // cmux.json is JSON with comments; its own reader reports syntax errors,
    // so a file that does not parse is left to it.
    let Some(value) = crate::user_settings::document(&text) else {
        return;
    };
    let Some(map) = value.pointer("/agents/harnesses") else { return };
    let Some(map) = map.as_object() else {
        out.diagnostics.push(Diagnostic::error(
            &shown,
            None,
            "agents.harnesses must be an object of id -> profile".into(),
            None,
        ));
        return;
    };
    for (id, profile) in map {
        let parsed = match serde_json::from_value::<ProfileFile>(profile.clone()) {
            Ok(file) => build(file, path, Some(id), ProfileSource::CmuxJson, Some(id), false),
            Err(e) => Err(vec![Diagnostic::error(
                &shown,
                Some(id),
                format!("agents.harnesses.{id}: {e}"),
                None,
            )]),
        };
        insert(out, parsed);
    }
}

pub type Parsed = Result<(String, HarnessProfile, ProfileMeta, Vec<Diagnostic>), Vec<Diagnostic>>;

fn insert(out: &mut LoadedProfiles, parsed: Parsed) {
    match parsed {
        Ok((id, profile, meta, warnings)) => {
            out.diagnostics.extend(warnings);
            if let Some((_, winner)) = out.profiles.get(&id) {
                out.diagnostics.push(Diagnostic::warning(
                    &meta.source_path,
                    Some(&id),
                    format!("ignored: {} defines {id:?} too and wins", winner.source_path),
                    (winner.source == ProfileSource::Managed).then(|| {
                        "a managed profile cannot be replaced; pick another id".to_owned()
                    }),
                ));
            } else {
                out.profiles.insert(id, (profile, meta));
            }
        }
        Err(errors) => out.diagnostics.extend(errors),
    }
}

fn check_fallbacks(out: &mut LoadedProfiles) {
    let ids: Vec<String> = out.profiles.keys().cloned().collect();
    let mut warnings = Vec::new();
    for (id, (profile, meta)) in &out.profiles {
        if let Some(f) = &profile.fallback
            && !ids.contains(f)
        {
            warnings.push(Diagnostic::warning(
                &meta.source_path,
                Some(id),
                format!("fallback {f:?} is not a profile file; it must be configured elsewhere"),
                None,
            ));
        }
    }
    out.diagnostics.extend(warnings);
}

/// Parse one TOML profile. `stem` is the file name without `.toml`, which
/// must equal the id.
pub fn parse_profile_toml(
    text: &str,
    path: &Path,
    stem: Option<&str>,
    source: ProfileSource,
) -> Parsed {
    let shown = path.to_string_lossy().into_owned();
    let file: ProfileFile = toml::from_str(text).map_err(|e| {
        vec![Diagnostic::error(&shown, stem, e.message().to_string(), toml_fix(&e, text))]
    })?;
    build(file, path, stem, source, None, source == ProfileSource::Managed).map(
        |(id, profile, mut meta, warnings)| {
            meta.credential_instance = crate::agent_credentials::stored_instance(text);
            (id, profile, meta, warnings)
        },
    )
}

/// Parse a folder profile (`<folder>/.cmux/harnesses/<id>.toml`, H4) with the
/// managed rules: a literal value under a secret-looking env key is an error.
/// The returned meta says `user-file`; folder profiles never join the catalog.
pub fn parse_folder_profile_toml(text: &str, path: &Path, stem: Option<&str>) -> Parsed {
    let shown = path.to_string_lossy().into_owned();
    let file: ProfileFile = toml::from_str(text).map_err(|e| {
        vec![Diagnostic::error(&shown, stem, e.message().to_string(), toml_fix(&e, text))]
    })?;
    build(file, path, stem, ProfileSource::UserFile, None, true)
}

/// The line of a TOML error, as a fix hint.
fn toml_fix(e: &toml::de::Error, text: &str) -> Option<String> {
    let span = e.span()?;
    let line = text[..span.start.min(text.len())].matches('\n').count() + 1;
    Some(format!("see line {line}"))
}

fn build(
    file: ProfileFile,
    path: &Path,
    stem: Option<&str>,
    source: ProfileSource,
    json_key: Option<&str>,
    strict: bool,
) -> Parsed {
    let shown = path.to_string_lossy().into_owned();
    let mut errors = Vec::new();
    let mut warnings = Vec::new();
    let id = match (json_key, &file.id) {
        (Some(key), Some(id)) if id != key => {
            errors.push(Diagnostic::error(
                &shown,
                Some(key),
                format!("id {id:?} differs from its key {key:?}"),
                Some(format!("remove id or set it to {key:?}")),
            ));
            key.to_owned()
        }
        (Some(key), _) => key.to_owned(),
        (None, Some(id)) => id.clone(),
        (None, None) => {
            errors.push(Diagnostic::error(
                &shown,
                stem,
                "missing id".into(),
                stem.map(|s| format!("add `id = \"{s}\"`")),
            ));
            stem.unwrap_or_default().to_owned()
        }
    };
    let idr = Some(id.as_str());
    if !valid_id(&id) {
        errors.push(Diagnostic::error(
            &shown,
            idr,
            format!("id {id:?} must be 1-40 lowercase letters, digits or '-', starting with a letter or digit"),
            None,
        ));
    }
    if json_key.is_none()
        && let Some(stem) = stem
        && stem != id
    {
        errors.push(Diagnostic::error(
            &shown,
            idr,
            format!("the file name must be the id: {id}.toml"),
            Some(format!("rename the file to {id}.toml")),
        ));
    }
    if let Some(v) = file.schema
        && v != 1
    {
        errors.push(Diagnostic::error(
            &shown,
            idr,
            format!("schema {v} is not supported (this build reads schema 1)"),
            None,
        ));
    }
    let command = file.command.trim().to_owned();
    if command.is_empty() {
        errors.push(Diagnostic::error(&shown, idr, "command is empty".into(), None));
    } else if command.chars().any(char::is_whitespace) && !Path::new(&command).is_absolute() {
        errors.push(Diagnostic::error(
            &shown,
            idr,
            format!("command {command:?} has spaces"),
            Some("put the program in command and each argument in args".into()),
        ));
    }
    if command.contains("${") {
        errors.push(Diagnostic::error(
            &shown,
            idr,
            "command may not contain ${…}; use args".into(),
            None,
        ));
    }
    let mut env = BTreeMap::new();
    for (key, value) in file.env {
        if !valid_env_key(&key) {
            errors.push(Diagnostic::error(
                &shown,
                idr,
                format!("env key {key:?} is not a valid variable name"),
                None,
            ));
            continue;
        }
        let text = match value {
            EnvValue::Plain(v) => {
                if secret_looking(&key) && !is_reference(&v) && !v.is_empty() {
                    let message = format!("env {key} holds a literal value under a secret name");
                    let fix = Some(format!(
                        "store it in the Keychain and write {key} = {{ keychain = \"cmux-harness/{id}/{key}\" }}"
                    ));
                    if strict {
                        errors.push(Diagnostic::error(&shown, idr, message, fix));
                    } else {
                        warnings.push(Diagnostic::warning(&shown, idr, message, fix));
                    }
                }
                v
            }
            EnvValue::Keychain { keychain } => {
                if keychain.trim().is_empty() || keychain.contains('}') {
                    errors.push(Diagnostic::error(
                        &shown,
                        idr,
                        format!("env {key}: keychain must be \"service\" or \"service/account\""),
                        None,
                    ));
                }
                format!("${{keychain:{keychain}}}")
            }
            EnvValue::Env { env: var } => {
                if !valid_env_key(&var) {
                    errors.push(Diagnostic::error(
                        &shown,
                        idr,
                        format!("env {key}: {var:?} is not a valid variable name"),
                        None,
                    ));
                }
                format!("${{env:{var}}}")
            }
        };
        env.insert(key, text);
    }
    let defaults = file.defaults.unwrap_or_default();
    let policy = match defaults.policy.as_deref().map(str::parse::<PermissionPolicy>) {
        None => None,
        Some(Ok(p)) => Some(p),
        Some(Err(e)) => {
            errors.push(Diagnostic::error(
                &shown,
                idr,
                format!("defaults.policy: {e}"),
                Some(
                    "use ask, approve-reads, approve-edits, approve-all, deny-all or review".into(),
                ),
            ));
            None
        }
    };
    let mut check_efforts = |what: &str, efforts: &[String]| {
        for e in efforts {
            if !EFFORT_IDS.contains(&e.as_str()) {
                errors.push(Diagnostic::error(
                    &shown,
                    idr,
                    format!("{what}: unknown effort {e:?}"),
                    Some(format!("use one of {}", EFFORT_IDS.join(", "))),
                ));
            }
        }
    };
    if let Some(c) = &file.capabilities {
        check_efforts("capabilities.effort", &c.effort);
    }
    let models_file = file.models.unwrap_or_default();
    let mut models = Vec::new();
    let mut details = Vec::new();
    for m in models_file.list {
        match m {
            FileModel::Id(id) => models.push(DeclaredModel::Id(id)),
            FileModel::Full(m) => {
                check_efforts(&format!("models {:?}", m.id), &m.efforts);
                if let Some(d) = &m.default_effort {
                    check_efforts(
                        &format!("models {:?} default_effort", m.id),
                        std::slice::from_ref(d),
                    );
                }
                models.push(DeclaredModel::Full { id: m.id.clone(), name: m.name.clone() });
                details.push(ModelDetail {
                    id: m.id,
                    name: m.name,
                    short_name: m.short_name,
                    family: m.family,
                    efforts: m.efforts,
                    default_effort: m.default_effort,
                    fast: m.fast,
                    context_window: m.context_window,
                });
            }
        }
    }
    if models.iter().any(|m| m.id().trim().is_empty()) {
        errors.push(Diagnostic::error(&shown, idr, "a model has an empty id".into(), None));
    }
    let mut loaded_icon = LoadedIcon::default();
    let icon = match file.icon.as_deref().map(IconValue::parse) {
        None => None,
        Some(Ok(IconValue::File(name))) => match super::harness_icon::read_icon_file(path, &name) {
            Ok((abs, mime, data)) => {
                loaded_icon = LoadedIcon {
                    value: Some(IconValue::File(abs.clone())),
                    image: Some((mime, data)),
                };
                Some(abs)
            }
            Err(message) => {
                errors.push(Diagnostic::error(&shown, idr, message, None));
                None
            }
        },
        Some(Ok(value)) => {
            let wire = value.wire();
            loaded_icon = LoadedIcon { value: Some(value), image: None };
            Some(wire)
        }
        Some(Err(message)) => {
            warnings.push(Diagnostic::warning(
                &shown,
                idr,
                format!("{message}; cmux picks the icon"),
                Some(format!(
                    "set it with `cmux harness icon {id} VALUE` (an emoji, an SF Symbol, an agent \
                     mark or an .svg/.png file), or remove the icon line"
                )),
            ));
            None
        }
    };
    if let Some(sessions) = &file.sessions {
        for message in check_sessions(sessions) {
            errors.push(Diagnostic::error(&shown, idr, message, None));
        }
    }
    if file.protocol == Protocol::Terminal && !models.is_empty() {
        warnings.push(Diagnostic::warning(
            &shown,
            idr,
            "a terminal harness has no model picker; models are ignored".into(),
            None,
        ));
    }
    if !errors.is_empty() {
        return Err(errors);
    }
    let kind = match file.protocol {
        Protocol::Acp => HarnessKind::Acp,
        Protocol::Terminal => HarnessKind::Terminal,
        Protocol::ClaudeStdio => HarnessKind::ClaudeStdio,
    };
    let mut argv = vec![command];
    argv.extend(file.args);
    let profile = HarnessProfile {
        kind,
        argv,
        env,
        description: file.description,
        fallback: file.fallback,
        family: file.family,
        models,
        model: defaults.model,
        effort: defaults.effort,
        policy,
    };
    let meta = ProfileMeta {
        source,
        source_path: shown,
        content_revision: None,
        credential_instance: None,
        cloud_enabled: file.cloud_enabled,
        endpoint_preset: file.endpoint_preset,
        display_name: file.name,
        icon,
        loaded_icon,
        capabilities: file.capabilities,
        auth: file.auth,
        sessions: file.sessions,
        models_command: models_file.command,
        model_details: details,
        hooks: file.hooks,
        no_model: file.no_model,
    };
    Ok((id, profile, meta, warnings))
}

pub fn valid_id(id: &str) -> bool {
    let b = id.as_bytes();
    !b.is_empty()
        && b.len() <= 40
        && (b[0].is_ascii_lowercase() || b[0].is_ascii_digit())
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
}

pub fn valid_env_key(key: &str) -> bool {
    let b = key.as_bytes();
    !b.is_empty()
        && (b[0].is_ascii_alphabetic() || b[0] == b'_')
        && b.iter().all(|c| c.is_ascii_alphanumeric() || *c == b'_')
}

/// A key whose value is probably a credential.
pub fn secret_looking(key: &str) -> bool {
    let k = key.to_ascii_uppercase();
    // Named like a secret, holds none: Claude Code's `apiKeyHelper` refresh interval (ms).
    if k == "CLAUDE_CODE_API_KEY_HELPER_TTL_MS" {
        return false;
    }
    ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH", "COOKIE"]
        .iter()
        .any(|w| k.contains(w))
}
