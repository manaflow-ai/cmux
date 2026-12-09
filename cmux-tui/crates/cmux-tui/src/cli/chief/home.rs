//! The Chief's home, resolved as the cmux-next app resolves it
//! (CmuxNextHomeEngine/ChiefHome.swift), so the CLI and Home open one
//! conversation owner, one brain and one memory. The home holds the brain's
//! memory and lock (`optchat/`, `state/host.lock`), the conversation
//! owner's state (`tui/`, its own session daemon) and the acpmux daemon of
//! the Chief's turns (`acpmux/`).
//!
//! One Chief per build (2026-10-14): the CLI resolves the home of the app it
//! belongs to, by bundle id (`CMUX_BUNDLE_ID` in the app's terminals, else
//! the bundle around this executable). Every build but NIGHTLY has
//! `~/.cmux/chief/<bundle id>[.<account>]`; NIGHTLY (`com.cmuxterm.app.nightly`
//! only, and a CLI outside any app) keeps the shared home of older builds,
//! `~/.cmux/chief/<account>`. The app's terminals and its brain also get the
//! exact home as `CMUX_CHIEF_HOME`, which wins.

use std::path::{Component, Path, PathBuf};

use cmux_agent_pane_policy::build_identity::{BuildIdentity, BuildKind};

/// The one build that keeps the shared home, `~/.cmux/chief/<account>`.
const NIGHTLY_BUNDLE_ID: &str = "com.cmuxterm.app.nightly";

/// The builds with a Chief home of their own (ChiefHome.hasOwnHome): every
/// bundle but NIGHTLY's, so two identities that run at the same time
/// (NIGHTLY and cmux NEXT's `com.cmuxterm.app.nightly.cmux-next`, RC,
/// release) never share one Chief.
fn has_own_home(bundle_id: &str) -> bool {
    !bundle_id.trim().is_empty() && bundle_id != NIGHTLY_BUNDLE_ID
}

/// The home's folder for `build` (Swift `ChiefHome.folderName`): the build
/// key for a DEV build (any `com.cmuxterm.app.debug[.<tag>]` or unknown
/// bundle, a tagged staging build), which is the bundle id for a tagged DEV
/// build and the untagged one, so their homes stay; the bundle id as a path
/// component for every other.
fn folder_name(build: &BuildIdentity) -> Option<String> {
    let bundle_id = build.bundle_id()?;
    let keyed = build.kind() == BuildKind::Dev
        || (build.kind() == BuildKind::Staging
            && bundle_id.starts_with("com.cmuxterm.app.staging."));
    if keyed { Some(build.key().to_owned()) } else { component(bundle_id) }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::cli) struct ChiefHome {
    pub root: PathBuf,
    /// A test or preflight home, never the person's Chief.
    pub isolated: bool,
    /// The app's acpmux home when this Chief runs there, as the app's Home
    /// runs it (cmux-home-rules `uses_app_acpmux`, ChiefHome.usesAppAcpmux):
    /// NIGHTLY's shared home, which a CLI outside any app opens too, unless
    /// `CMUX_CHIEF_OWN_ACPMUX=1`. None: the home's own `acpmux/`.
    pub app_acpmux: Option<PathBuf>,
}

impl ChiefHome {
    /// [`Self::resolve_for`] for the app this CLI belongs to: the bundle id
    /// an app terminal names in `env` (`CMUX_BUNDLE_ID`), else the bundle
    /// around this executable (a brain's turn that has only
    /// `CMUX_SOCKET_PATH`, a shell outside the app).
    pub(super) fn resolve(
        explicit: Option<&Path>,
        env: impl Fn(&str) -> Option<String>,
        user_home: &Path,
        cwd: &Path,
    ) -> Self {
        let exe = std::env::current_exe().ok();
        // In another app's terminal, that app's Chief variables are not this
        // build's (per-build isolation S4): the own bundle's home.
        let other_app = crate::app_identity::in_other_apps_terminal(&env, exe.as_deref());
        let env = move |key: &str| {
            if other_app && crate::app_identity::OTHER_APP_STATE_KEYS.contains(&key) {
                None
            } else {
                env(key)
            }
        };
        let bundled = |identity: &crate::app_identity::AppIdentity| identity.bundle_id.is_some();
        let build = crate::app_identity::AppIdentity::detect(&env, exe.as_deref())
            .filter(bundled)
            .or_else(|| {
                crate::app_identity::AppIdentity::detect(|_| None, exe.as_deref()).filter(bundled)
            })
            .map(|identity| identity.build());
        Self::resolve_for(explicit, env, user_home, cwd, build.as_ref())
    }

    /// First match wins: `explicit` (`--chief-home`), `CMUX_CHIEF_HOME`,
    /// `CMUX_NEXT_CHIEF_HOME` (or `CMUX_NEXT_MUX_HOME`); then under
    /// `CMUX_NEXT_CHIEF_ROOT` (isolation markers ignored) or `~/.cmux/chief`:
    /// an isolated launch (`CMUX_NEXT_CHIEF_ISOLATED=1` and the app's other
    /// isolation markers) at `isolated/<CMUX_TAG or untagged>`, else the
    /// build's home: `<name>[.<account>]` for every build but NIGHTLY (the
    /// build key for a DEV build, so two copies of one bundle id with their
    /// own tags never share a Chief; else the bundle id), `<account>` for
    /// NIGHTLY and outside any app. A DEV bundle may name another build in
    /// `CMUX_NEXT_CHIEF_BUILD_ID` (tests only).
    pub(super) fn resolve_for(
        explicit: Option<&Path>,
        env: impl Fn(&str) -> Option<String>,
        user_home: &Path,
        cwd: &Path,
        app: Option<&BuildIdentity>,
    ) -> Self {
        let value = |key: &str| env(key).filter(|v| !v.is_empty());
        let given = explicit.map(Path::to_path_buf).or_else(|| {
            ["CMUX_CHIEF_HOME", "CMUX_NEXT_CHIEF_HOME", "CMUX_NEXT_MUX_HOME"]
                .iter()
                .find_map(|key| value(key))
                .map(PathBuf::from)
        });
        let own_acpmux = value("CMUX_CHIEF_OWN_ACPMUX").as_deref() == Some("1");
        let account = value("CMUX_NEXT_CHIEF_ACCOUNT")
            .and_then(|a| component(&a))
            .unwrap_or("default".into());
        // NIGHTLY's shared home, `~/.cmux/chief/<account>`, runs its Chief on
        // the app's acpmux (`~/.acpmux`; Leo #22900, a18aa77e04f8) unless
        // `CMUX_CHIEF_OWN_ACPMUX=1`, however the home is named: a Chief's turns
        // and the app's terminals name it in `CMUX_CHIEF_HOME` (a1390). A
        // `cmux chief` that started the brain on the home's own `acpmux/`
        // split one Chief over two daemons, and each host called the other
        // daemon's live subagents gone (2026-12-01).
        let chief_base = user_home.join(".cmux/chief");
        // NIGHTLY's account homes are `~/.cmux/chief/<account>`; every other
        // build's home there is named by its bundle id or build key, which
        // has dots, and `isolated/` holds test homes.
        let nightly_account = |root: &Path| {
            root.parent() == Some(chief_base.as_path())
                && root
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n != "isolated" && !n.contains('.'))
        };
        let app_acpmux_of = |root: &Path| {
            (!own_acpmux && nightly_account(root))
                .then(|| BuildIdentity::new(Some(NIGHTLY_BUNDLE_ID), None).acpmux_home(user_home))
        };
        if let Some(path) = given {
            let absolute = if path.is_absolute() { path } else { cwd.join(path) };
            let root = standardized(&absolute);
            // An explicit home is the caller's; the default Chief is never it.
            let app_acpmux = app_acpmux_of(&root);
            return Self { root, isolated: true, app_acpmux };
        }
        let root_override = value("CMUX_NEXT_CHIEF_ROOT").map(|p| standardized(&cwd.join(p)));
        let base = root_override.clone().unwrap_or_else(|| chief_base.clone());
        let isolated = root_override.is_none()
            && (value("CMUX_NEXT_CHIEF_ISOLATED").as_deref() == Some("1")
                || value("CMUX_NEXT_NO_ACTIVATE").as_deref() == Some("1")
                || value("CMUX_NEXT_SHOWCASE").as_deref() == Some("1")
                || value("CMUX_NEXT_TEST_WINDOW_FRAME").is_some()
                || value("CMUX_NEXT_TEST_WINDOW_SCREEN").is_some());
        if isolated {
            let tag = value("CMUX_TAG").and_then(|t| component(&t)).unwrap_or("untagged".into());
            return Self {
                root: standardized(&base.join("isolated").join(tag)),
                isolated: true,
                app_acpmux: None,
            };
        }
        let named = app
            .and_then(BuildIdentity::bundle_id)
            .filter(|id| crate::app_identity::is_debug_bundle(id))
            .and_then(|_| value("CMUX_NEXT_CHIEF_BUILD_ID"))
            .map(|id| BuildIdentity::new(Some(&id), None));
        let build = named.as_ref().or(app);
        let name =
            match build.filter(|b| b.bundle_id().is_some_and(has_own_home)).and_then(folder_name) {
                None => account,
                Some(id) if account == "default" => id,
                Some(id) => format!("{id}.{account}"),
            };
        let root = standardized(&base.join(name));
        let app_acpmux = app_acpmux_of(&root);
        Self { root, isolated: false, app_acpmux }
    }

    /// `cmux-chief-<FNV-1a 32 of the root path>`, the app's session name.
    pub(super) fn session(&self) -> String {
        let mut hash: u32 = 0x811c_9dc5;
        for byte in self.root.to_string_lossy().as_bytes() {
            hash ^= u32::from(*byte);
            hash = hash.wrapping_mul(0x0100_0193);
        }
        format!("cmux-chief-{hash:08x}")
    }

    /// The owner's socket: under the per-user Darwin temp directory on
    /// macOS (where the app starts it), else the default runtime directory.
    pub(super) fn socket(&self) -> anyhow::Result<PathBuf> {
        #[cfg(target_os = "macos")]
        {
            let base = crate::app_identity::darwin_user_temp_dir()
                .unwrap_or_else(|| PathBuf::from("/tmp"));
            let scope = crate::app_identity::app_runtime_scope();
            cmux_tui_core::server::try_default_socket_path_in_base_scoped(
                &self.session(),
                &base,
                scope.as_deref(),
            )
        }
        #[cfg(not(target_os = "macos"))]
        {
            cmux_tui_core::server::try_default_socket_path(&self.session())
        }
    }

    pub(super) fn state_dir(&self) -> PathBuf {
        self.root.join("tui")
    }

    pub(super) fn host_lock(&self) -> PathBuf {
        self.root.join("state/host.lock")
    }

    /// Written by `cmux chief shutdown`: while it is there the app
    /// (ChiefBrainWatch) starts no brain on its own; the next `cmux chief`
    /// or Home ask takes it away.
    pub(super) fn shutdown_marker(&self) -> PathBuf {
        self.root.join("state/shutdown")
    }

    pub(super) fn token_file(&self) -> PathBuf {
        self.root.join("agent-token")
    }

    pub(super) fn host_log(&self) -> PathBuf {
        self.root.join("host.log")
    }

    /// The acpmux home the Chief's sessions run in: the app's
    /// ([`Self::app_acpmux`]) or the home's own `acpmux/`.
    pub(super) fn acpmux_home(&self) -> PathBuf {
        self.app_acpmux.clone().unwrap_or_else(|| self.root.join("acpmux"))
    }

    /// acpmux's own socket rule for this home (cmux-agent-pane-policy
    /// `environment::default_socket_path`).
    pub(super) fn acpmux_socket(&self, uid: u32) -> PathBuf {
        cmux_agent_pane_policy::environment::default_socket_path(&self.acpmux_home(), uid).into()
    }

    /// `state/host.acpmux`: the brain's pid and the app's acpmux home it was
    /// started on (cmux-home-rules `chief_home::acpmux::mark_file`), so the
    /// app's next Home start keeps that brain instead of restarting it.
    pub(super) fn acpmux_mark(&self) -> PathBuf {
        self.root.join("state/host.acpmux")
    }
}

/// Foundation's `standardizedFileURL.path`: `.` and `..` removed lexically,
/// no trailing slash, links left as they are.
fn standardized(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// A path component: runs of anything outside `[A-Za-z0-9._]` become one
/// `-`, trimmed of `-` and `.`; None when nothing is left.
fn component(raw: &str) -> Option<String> {
    let mut out = String::new();
    for c in raw.chars() {
        if c.is_ascii_alphanumeric() || c == '.' || c == '_' {
            out.push(c);
        } else if !out.ends_with('-') {
            out.push('-');
        }
    }
    let trimmed = out.trim_matches(|c| c == '-' || c == '.');
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}
