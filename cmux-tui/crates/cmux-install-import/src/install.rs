//! The cmux installs on this Mac and the state roots each one owns.
//!
//! An install is a build ([`BuildIdentity`]): found from an app bundle in
//! `/Applications` or `~/Applications`, or from the state a build left in
//! `Application Support/cmux-next/builds/<key>` after its app was deleted.
//! Every root comes from the same rules the app and the CLI use, so the
//! importer reads exactly the files that build reads:
//!
//! | what | NIGHTLY, NEXT, RC, release | DEV, tagged staging |
//! | --- | --- | --- |
//! | settings, keybindings, themes, harnesses, automations | `~/.config/cmux-next` (shared) | `cmux-next/builds/<key>/config` |
//! | acpmux home | `~/.acpmux` (NIGHTLY), `~/.acpmux/builds/<key>` | `~/.acpmux/builds/<key>` |
//! | Chief home | `~/.cmux/chief/default` (NIGHTLY), `~/.cmux/chief/<bundle id>` | `~/.cmux/chief/<key>` |
//! | browser profiles | `Application Support/<bundle id>/BrowserProfiles` | same |
//! | workspaces | the app daemon's launch snapshot | same |
//!
//! Two shipped builds share their config folder, so between them settings
//! need no import ([`crate::Action::Shared`]).

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

use cmux_agent_pane_policy::build_identity::{BuildIdentity, BuildKind, NIGHTLY_BUNDLE_ID};
use serde::Serialize;

use crate::plan::Category;

/// The person's folders the roots hang off.
#[derive(Clone, Debug)]
pub struct Env {
    pub user_home: PathBuf,
    /// Where app bundles are looked for (`/Applications`, `~/Applications`).
    pub app_folders: Vec<PathBuf>,
}

impl Env {
    pub fn new(user_home: &Path) -> Self {
        Self {
            user_home: user_home.to_path_buf(),
            app_folders: vec![PathBuf::from("/Applications"), user_home.join("Applications")],
        }
    }

    /// `~/Library/Application Support`.
    pub fn support(&self) -> PathBuf {
        self.user_home.join("Library").join("Application Support")
    }

    /// `~/Library/Application Support/cmux-next`.
    pub fn next_support(&self) -> PathBuf {
        self.support().join("cmux-next")
    }
}

/// The roots one build reads and writes.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Places {
    /// The settings file's folder (`cmux-next.json`, `keybindings.json`,
    /// `themes/`, `harnesses/`, `automations/`, ...).
    pub config_dir: PathBuf,
    /// `ACPMUX_HOME`: harness presets of a DEV build.
    pub acpmux_home: PathBuf,
    /// The Chief home (`optchat/` holds its memory and profile).
    pub chief_home: PathBuf,
    /// `Application Support/<bundle id>`: the browser profile records.
    pub bundle_support: Option<PathBuf>,
    /// The app daemon's `launch-snapshot.json`: its workspaces.
    pub launch_snapshot: Option<PathBuf>,
    /// Where this build keeps the importer's ledger and backups.
    pub import_dir: PathBuf,
}

impl Places {
    /// The roots of `build` (default Chief account, no state-root override).
    pub fn of(build: &BuildIdentity, env: &Env) -> Self {
        let home = &env.user_home;
        let next = env.next_support();
        let config_dir = if isolates_shared_state(build) {
            next.join("builds").join(build.key()).join("config")
        } else {
            home.join(".config").join(cmux_config::location::NEXT_DIR)
        };
        let chief_base = cmux_agent_pane_policy::build_identity::chief_homes_root(home);
        let chief_home = match chief_folder(build) {
            Some(folder) => chief_base.join(folder),
            None => chief_base.join("default"),
        };
        let bundle_support = build.bundle_id().map(|id| env.support().join(id));
        let launch_snapshot = build.app_session().map(|session| {
            let marker = build.legacy_session_marker(home).filter(|marker| marker.exists());
            let root = match build.daemon_state_dir(&next) {
                Some(dir) if marker.is_none() => dir,
                _ => env.support().join("cmux-tui").join("sessions"),
            };
            root.join(session_storage_component(&session)).join("launch-snapshot.json")
        });
        let import_dir = next.join(build.bundle_id().unwrap_or("unbundled")).join("install-import");
        Self {
            config_dir,
            acpmux_home: build.acpmux_home(home),
            chief_home,
            bundle_support,
            launch_snapshot,
            import_dir,
        }
    }
}

/// `BuildStatePaths.isolatesSharedState`: a DEV build and a tagged staging
/// build keep their own settings and configuration.
pub fn isolates_shared_state(build: &BuildIdentity) -> bool {
    build.kind() == BuildKind::Dev
        || (build.kind() == BuildKind::Staging
            && build.bundle_id().is_some_and(|id| id.starts_with("com.cmuxterm.app.staging.")))
}

/// The Chief home's folder under `~/.cmux/chief` (cmux-tui `cli/chief/home.rs`
/// `folder_name`): `None` for NIGHTLY and outside any bundle (the shared
/// `<account>` home), the build key for a DEV or tagged staging build, else
/// the bundle id.
fn chief_folder(build: &BuildIdentity) -> Option<String> {
    let bundle_id = build.bundle_id()?;
    if build.keeps_shared_roots() {
        return None;
    }
    if isolates_shared_state(build) {
        Some(build.key().to_owned())
    } else {
        cmux_agent_pane_policy::build_identity::component(bundle_id)
    }
}

/// cmux-tui-core `workspace_registry::session_storage_component`: the
/// session folder's name in the daemon's state folder.
pub fn session_storage_component(session: &str) -> String {
    let mut readable = String::new();
    let mut hash = 0xcbf2_9ce4_8422_2325_u64;
    for byte in session.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        if readable.len() < 48 {
            if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_') {
                readable.push(char::from(byte));
            } else {
                readable.push('_');
            }
        }
    }
    if readable.is_empty() {
        readable.push_str("session");
    }
    format!("{readable}-{hash:016x}")
}

/// One cmux install.
#[derive(Clone, Debug, Serialize)]
pub struct Install {
    /// The build key: the id `cmux import --from` takes.
    pub key: String,
    pub bundle_id: Option<String>,
    pub tag: Option<String>,
    /// `release`, `nightly`, `rc`, `staging`, `dev`.
    pub kind: &'static str,
    /// What a person calls it: the app's name, else one made from the kind.
    pub name: String,
    /// The app bundle, when one is installed.
    pub app: Option<PathBuf>,
    pub places: Places,
    /// The categories this install has something in.
    pub has: Vec<Category>,
    /// The newest change among its roots (ms since 1970), for ordering.
    pub modified_ms: u64,
    /// The build this process belongs to.
    pub this: bool,
    #[serde(skip)]
    pub build: BuildIdentity,
}

impl Install {
    pub fn new(build: BuildIdentity, app: Option<PathBuf>, env: &Env) -> Self {
        let places = Places::of(&build, env);
        let name = app
            .as_deref()
            .and_then(|path| path.file_stem())
            .and_then(|stem| stem.to_str())
            .map(str::to_owned)
            .unwrap_or_else(|| default_name(&build));
        let has = present_categories(&places);
        let modified_ms = [
            Some(places.config_dir.join(cmux_config::location::NEXT_FILE_NAME)),
            places.launch_snapshot.clone(),
            Some(places.chief_home.join("optchat")),
            app.clone(),
        ]
        .into_iter()
        .flatten()
        .filter_map(|path| modified_ms(&path))
        .max()
        .unwrap_or(0);
        Self {
            key: build.key().to_owned(),
            bundle_id: build.bundle_id().map(str::to_owned),
            tag: build.tag().map(str::to_owned),
            kind: build.kind().name(),
            name,
            app,
            places,
            has,
            modified_ms,
            this: false,
            build,
        }
    }

    /// Whether `selector` names this install: its key, bundle id, tag, app
    /// name (any case), kind (`release`, `nightly`, `rc`), or `next` for
    /// cmux NEXT.
    pub fn matches(&self, selector: &str) -> bool {
        let wanted = selector.trim();
        let lower = wanted.to_ascii_lowercase();
        self.key == wanted
            || self.bundle_id.as_deref() == Some(wanted)
            || self.tag.as_deref() == Some(lower.as_str())
            || self.name.eq_ignore_ascii_case(wanted)
            || (lower == "next" && self.bundle_id.as_deref() == Some(NEXT_BUNDLE_ID))
            || (matches!(lower.as_str(), "release" | "stable" | "nightly" | "rc")
                && self.tag.is_none()
                && self.kind == if lower == "stable" { "release" } else { lower.as_str() }
                && self.bundle_id.as_deref() != Some(NEXT_BUNDLE_ID))
    }
}

/// cmux NEXT's own shipped bundle.
pub const NEXT_BUNDLE_ID: &str = "com.cmuxterm.app.nightly.cmux-next";

/// The release build's bundle id: NIGHTLY's without its channel, the prefix
/// every cmux bundle id starts with (`BuildIdentity`'s kinds).
pub fn release_bundle_id() -> &'static str {
    NIGHTLY_BUNDLE_ID.strip_suffix(".nightly").unwrap_or(NIGHTLY_BUNDLE_ID)
}

/// Whether `bundle_id` is a cmux build's: the release id or one below it.
pub fn is_cmux_bundle(bundle_id: &str) -> bool {
    let release = release_bundle_id();
    bundle_id == release
        || bundle_id.strip_prefix(release).is_some_and(|rest| rest.starts_with('.'))
}

fn default_name(build: &BuildIdentity) -> String {
    let tag = build.tag().map(|tag| format!(" {tag}")).unwrap_or_default();
    match build.kind() {
        BuildKind::Release => "cmux".into(),
        BuildKind::Nightly if build.bundle_id() == Some(NEXT_BUNDLE_ID) => "cmux NEXT".into(),
        BuildKind::Nightly => format!("cmux NIGHTLY{tag}"),
        BuildKind::Rc => format!("cmux RC{tag}"),
        BuildKind::Staging => format!("cmux STAGING{tag}"),
        BuildKind::Dev => format!("cmux DEV{tag}"),
        BuildKind::Unbundled => "cmux".into(),
    }
}

fn modified_ms(path: &Path) -> Option<u64> {
    let modified = std::fs::metadata(path).ok()?.modified().ok()?;
    let since = modified.duration_since(std::time::UNIX_EPOCH).ok()?;
    u64::try_from(since.as_millis()).ok()
}

fn non_empty_dir(path: &Path) -> bool {
    std::fs::read_dir(path).is_ok_and(|mut entries| {
        entries.any(|entry| {
            entry.is_ok_and(|entry| !entry.file_name().to_string_lossy().starts_with('.'))
        })
    })
}

/// Whether `a` and `b` keep `category` in the same place.
fn shares(a: &Places, b: &Places, category: Category) -> bool {
    let same = |x: &Path, y: &Path| crate::plan::same_path(x, y);
    let same_opt = |x: &Option<PathBuf>, y: &Option<PathBuf>| match (x, y) {
        (Some(x), Some(y)) => same(x, y),
        _ => false,
    };
    match category {
        Category::Settings
        | Category::Keybindings
        | Category::Themes
        | Category::Config
        | Category::Automations => same(&a.config_dir, &b.config_dir),
        Category::Harnesses => {
            same(&a.config_dir, &b.config_dir) && same(&a.acpmux_home, &b.acpmux_home)
        }
        Category::ChiefProfile | Category::ChiefMemory => same(&a.chief_home, &b.chief_home),
        Category::BrowserProfiles => same_opt(&a.bundle_support, &b.bundle_support),
        Category::Workspaces => same_opt(&a.launch_snapshot, &b.launch_snapshot),
    }
}

#[derive(Clone, Copy)]
enum EntryKind {
    File,
    Dir,
    Other,
}

fn dir_listing(dir: &Path) -> Option<HashMap<String, EntryKind>> {
    let entries = std::fs::read_dir(dir).ok()?;
    let mut map = HashMap::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let kind = match entry.file_type() {
            Ok(ft) if ft.is_file() => EntryKind::File,
            Ok(ft) if ft.is_dir() => EntryKind::Dir,
            _ => EntryKind::Other,
        };
        map.insert(name, kind);
    }
    Some(map)
}

fn listing_has_file(dir: &Path, listing: Option<&HashMap<String, EntryKind>>, name: &str) -> bool {
    let Some(map) = listing else { return false };
    match map.get(name) {
        Some(EntryKind::File) => true,
        Some(EntryKind::Dir) | None => false,
        Some(EntryKind::Other) => dir.join(name).is_file(),
    }
}

fn listing_has_dir(dir: &Path, listing: Option<&HashMap<String, EntryKind>>, name: &str) -> bool {
    let Some(map) = listing else { return false };
    match map.get(name) {
        Some(EntryKind::Dir) => non_empty_dir(&dir.join(name)),
        Some(EntryKind::File) | None => false,
        Some(EntryKind::Other) => non_empty_dir(&dir.join(name)),
    }
}

fn present_categories(places: &Places) -> Vec<Category> {
    let config = &places.config_dir;
    let config_entries = dir_listing(config);
    let optchat = places.chief_home.join("optchat");
    let optchat_entries = dir_listing(&optchat);
    Category::ALL
        .into_iter()
        .filter(|category| match category {
            Category::Settings => listing_has_file(
                config,
                config_entries.as_ref(),
                cmux_config::location::NEXT_FILE_NAME,
            ),
            Category::Keybindings => {
                listing_has_file(config, config_entries.as_ref(), "keybindings.json")
            }
            Category::Themes => listing_has_dir(config, config_entries.as_ref(), "themes"),
            Category::Config => config_entries.as_ref().is_some_and(|map| {
                crate::files::CONFIG_ITEMS.iter().any(|name| match map.get(*name) {
                    Some(EntryKind::File | EntryKind::Dir) => true,
                    Some(EntryKind::Other) => config.join(name).exists(),
                    None => false,
                })
            }),
            Category::Harnesses => {
                listing_has_dir(config, config_entries.as_ref(), "harnesses")
                    || non_empty_dir(&places.acpmux_home.join("harnesses"))
                    || non_empty_dir(&places.acpmux_home.join("presets"))
            }
            Category::BrowserProfiles => places
                .bundle_support
                .as_ref()
                .is_some_and(|dir| dir.join("BrowserProfiles").join("profiles.json").is_file()),
            Category::Workspaces => {
                places.launch_snapshot.as_ref().is_some_and(|file| file.is_file())
            }
            Category::ChiefProfile => crate::files::CHIEF_PROFILE_FILES
                .iter()
                .any(|name| listing_has_file(&optchat, optchat_entries.as_ref(), name)),
            Category::ChiefMemory => {
                listing_has_file(&optchat, optchat_entries.as_ref(), "memory.sqlite3")
            }
            Category::Automations => {
                listing_has_dir(config, config_entries.as_ref(), "automations")
            }
        })
        .collect()
}

fn contains_bytes(haystack: &[u8], needle: &[u8]) -> bool {
    let Some((&first, rest)) = needle.split_first() else { return true };
    let mut offset = 0usize;
    while let Some(slice) = haystack.get(offset..) {
        let Some(pos) = slice.iter().position(|&b| b == first) else { return false };
        let start = offset + pos + 1;
        if haystack.get(start..start + rest.len()) == Some(rest) {
            return true;
        }
        offset = start;
    }
    false
}

/// The bundle id and shipped tag (`LSEnvironment` `CMUX_TAG`) of a cmux app
/// bundle; `None` for any other app.
pub fn read_bundle(app: &Path) -> Option<(String, Option<String>)> {
    let bytes = std::fs::read(app.join("Contents").join("Info.plist")).ok()?;
    let release_prefix = release_bundle_id().as_bytes();
    // Skip full XML/binary plist DOM parsing for the ~99% of non-cmux apps whose Info.plist
    // bytes cannot carry our ASCII bundle id prefix (fall through on XML character refs or UTF-16).
    if !contains_bytes(&bytes, release_prefix)
        && !contains_bytes(&bytes, b"&#")
        && !contains_bytes(&bytes, b"\0c\0o\0m")
    {
        return None;
    }
    let info = plist::Value::from_reader(std::io::Cursor::new(&bytes)).ok()?;
    let dictionary = info.as_dictionary()?;
    let bundle_id = dictionary.get("CFBundleIdentifier")?.as_string()?.to_owned();
    if !is_cmux_bundle(&bundle_id) {
        return None;
    }
    let tag = dictionary
        .get("LSEnvironment")
        .and_then(plist::Value::as_dictionary)
        .and_then(|environment| environment.get("CMUX_TAG"))
        .and_then(plist::Value::as_string)
        .map(str::to_owned);
    Some((bundle_id, tag))
}

/// `.app` bundles in `folder` and up to two folder levels below it.
fn app_bundles(folder: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(folder) else { return };
    for entry in entries.flatten() {
        let Ok(kind) = entry.file_type() else { continue };
        if !kind.is_dir() {
            continue;
        }
        let path = entry.path();
        if path.extension().is_some_and(|ext| ext == "app") {
            out.push(path);
        } else if depth > 0 {
            app_bundles(&path, depth - 1, out);
        }
    }
}

/// Every cmux install on this Mac with something to import, this build's
/// own marked [`Install::this`] (listed even when empty), shipped builds
/// first, then the rest newest first.
pub fn detect(env: &Env, this: Option<&BuildIdentity>) -> Vec<Install> {
    let mut found: BTreeMap<String, Install> = BTreeMap::new();
    let mut apps = Vec::new();
    for folder in &env.app_folders {
        app_bundles(folder, 2, &mut apps);
    }
    apps.sort();
    for app in apps {
        let Some((bundle_id, tag)) = read_bundle(&app) else { continue };
        let build = BuildIdentity::new(Some(&bundle_id), tag.as_deref());
        found.entry(build.key().to_owned()).or_insert_with(|| Install::new(build, Some(app), env));
    }
    // Builds whose app is gone but whose own config is still there.
    if let Ok(entries) = std::fs::read_dir(env.next_support().join("builds")) {
        for entry in entries.flatten() {
            let key = entry.file_name().to_string_lossy().into_owned();
            if key.contains("--") || !is_cmux_bundle(&key) || found.contains_key(&key) {
                continue;
            }
            if !entry.path().join("config").is_dir() {
                continue;
            }
            let build = BuildIdentity::new(Some(&key), None);
            if build.key() == key {
                found.insert(key, Install::new(build, None, env));
            }
        }
    }
    // The shipped channels that keep shared roots, even without an app.
    for bundle_id in [
        release_bundle_id().to_owned(),
        NIGHTLY_BUNDLE_ID.into(),
        NEXT_BUNDLE_ID.into(),
        format!("{}.rc", release_bundle_id()),
    ] {
        let build = BuildIdentity::new(Some(&bundle_id), None);
        if !found.contains_key(build.key()) {
            let install = Install::new(build, None, env);
            if install.has.iter().any(|category| category.is_per_build()) {
                found.insert(install.key.clone(), install);
            }
        }
    }
    if let Some(this) = this {
        found.entry(this.key().to_owned()).or_insert_with(|| Install::new(this.clone(), None, env));
    }
    let here = this.map(|this| Places::of(this, env));
    let mut list: Vec<Install> = found
        .into_values()
        .map(|mut install| {
            install.this = this.is_some_and(|this| this.key() == install.key);
            // What this build already reads from the same place is not another source
            // (NIGHTLY and release share `~/.config/cmux-next`).
            if let Some(here) = here.as_ref().filter(|_| !install.this) {
                install.has.retain(|category| !shares(here, &install.places, *category));
            }
            install
        })
        .filter(|install| install.this || !install.has.is_empty())
        .collect();
    list.sort_by(|a, b| {
        let shipped =
            |install: &Install| u8::from(install.kind == "dev" || install.kind == "staging");
        shipped(a).cmp(&shipped(b)).then(b.modified_ms.cmp(&a.modified_ms)).then(a.key.cmp(&b.key))
    });
    list
}

#[cfg(test)]
#[path = "install_tests.rs"]
mod tests;
