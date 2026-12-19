//! Which cmux app this CLI belongs to, and where that app listens.
//!
//! The same binary ships inside each cmux app bundle as `cmux`. Inside one of
//! the app's terminals the app says who it is through `CMUX_SOCKET_PATH`,
//! `CMUX_BUNDLE_ID` and `CMUX_TAG`; elsewhere the bundle that contains the
//! executable decides. The paths mirror the app's `ControlSocketPath` and
//! `DaemonLauncher.sessionName`; the tests pin both tables.

use std::path::{Path, PathBuf};

use cmux_agent_pane_policy::build_identity::{self, BuildIdentity};

const DEBUG_BUNDLE_ID: &str = "com.cmuxterm.app.debug";
/// `action.list`'s per-action surface plan key (where the app offers the
/// action: palette, CLI, right-click, MCP). App control vocabulary for UI
/// surfaces, not a daemon resource word; `cmux mcp` reads its `mcp` entry.
pub(crate) const ACTION_SURFACE_PLAN: &str = "surfaces";
const CHANNELS: [(&str, &str); 3] = [
    ("com.cmuxterm.app.nightly", "nightly"),
    ("com.cmuxterm.app.rc", "rc"),
    ("com.cmuxterm.app.staging", "staging"),
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct AppIdentity {
    pub bundle_id: Option<String>,
    /// Sanitized tag (`[a-z0-9-]`), for tagged dev builds.
    pub tag: Option<String>,
    /// Set by the app in its terminals; wins over the derived path.
    pub socket_override: Option<PathBuf>,
    /// The tag as given (`CMUX_TAG` of an app terminal, else the bundle's
    /// `LSEnvironment` `CMUX_TAG`), unsanitized: the build identity's input.
    pub shipped_tag: Option<String>,
}

impl AppIdentity {
    /// The app this process belongs to: the environment an app terminal
    /// sets, else the app bundle around `exe`. `None` outside any cmux app.
    ///
    /// A `cmux` bundled in one app but run in another app's terminal (the
    /// environment names another bundle id or tag) acts for its own bundle
    /// and says so once on stderr (per-build isolation S4, cx-is1kf.5): the
    /// other app's socket, session and Chief are never this build's.
    pub(crate) fn detect(env: impl Fn(&str) -> Option<String>, exe: Option<&Path>) -> Option<Self> {
        let non_empty = |key: &str| env(key).filter(|value| !value.trim().is_empty());
        let socket_override = non_empty("CMUX_SOCKET_PATH").map(PathBuf::from);
        let env_bundle = non_empty("CMUX_BUNDLE_ID");
        let env_tag = non_empty("CMUX_TAG");
        if socket_override.is_none() && env_bundle.is_none() && env_tag.is_none() {
            return Self::from_bundle(exe);
        }
        let from_env = Self::new(env_bundle, env_tag.as_deref(), socket_override);
        match Self::from_bundle(exe) {
            Some(own) if own.names_other_build(&from_env) => {
                warn_other_app_once(&own, &from_env);
                Some(own)
            }
            // Only `CMUX_SOCKET_PATH` (a Chief brain's turn, a script driving the app) names no
            // build: the bundle around this `cmux` is the build, listening on that socket. Taking
            // the bare environment instead resolved NIGHTLY's shared roots from a DEV bundle, so
            // `cmux setup trust` wrote `~/.acpmux/trust.json` while the app read its own build's
            // (Cloud workspace matrix runs 43111635938, 43122276238: every start "doesn't trust").
            Some(own) if from_env.bundle_id.is_none() && from_env.tag.is_none() => {
                Some(Self { socket_override: from_env.socket_override, ..own })
            }
            _ => Some(from_env),
        }
    }

    /// Whether the app-terminal identity `env` names another build than
    /// this bundle: another build key (`BuildIdentity`). An environment with
    /// only `CMUX_SOCKET_PATH` (a Chief brain's turn) names no build; a DEV
    /// tag under another spelling of its bundle id (`debug.a-b` for
    /// reload.sh's `debug.a.b`) is the same build.
    fn names_other_build(&self, env: &Self) -> bool {
        if env.bundle_id.is_none() && env.tag.is_none() {
            return false;
        }
        if env.build().key() == self.build().key() {
            return false;
        }
        let dev = |identity: &Self| identity.bundle_id.as_deref().is_none_or(is_debug_bundle);
        !(dev(env) && dev(self) && env.tag.is_some() && env.tag == self.tag)
    }

    /// The app bundle around `exe`, if it is a cmux app.
    pub(crate) fn from_bundle(exe: Option<&Path>) -> Option<Self> {
        let bundle = exe.and_then(containing_app_bundle)?;
        let info = plist::Value::from_file(bundle.join("Contents/Info.plist")).ok()?;
        let dictionary = info.as_dictionary()?;
        let bundle_id = dictionary.get("CFBundleIdentifier")?.as_string()?.to_owned();
        if !bundle_id.starts_with("com.cmuxterm.app") {
            return None;
        }
        // The tag the bundle ships; a copy named `cmux DEV <tag>.app` that
        // lost `LSEnvironment` ships its name's tag (CmuxNext
        // `LaunchIdentity.taggedAppName`), so the CLI and the app agree.
        let bundled_tag = dictionary
            .get("LSEnvironment")
            .and_then(plist::Value::as_dictionary)
            .and_then(|environment| environment.get("CMUX_TAG"))
            .and_then(plist::Value::as_string)
            .and_then(sanitize)
            .or_else(|| {
                let name = bundle.file_stem()?.to_str()?;
                sanitize(name.strip_prefix("cmux DEV ")?)
            });
        Some(Self::new(Some(bundle_id), bundled_tag.as_deref(), None))
    }

    fn new(bundle_id: Option<String>, tag: Option<&str>, socket_override: Option<PathBuf>) -> Self {
        let shipped_tag = tag.map(str::to_owned);
        let tag = bundle_id.as_deref().and_then(bundle_tag).or_else(|| tag.and_then(sanitize));
        Self { bundle_id, tag, socket_override, shipped_tag }
    }

    /// The build whose state roots this process uses (per-build isolation,
    /// cx-is1kf): the bundle id and the tag it ships. A tag with no bundle id
    /// (an app terminal of a build that sets only `CMUX_TAG`) names the DEV
    /// build of that tag, as the control socket does, so it never resolves
    /// NIGHTLY's shared roots.
    pub(crate) fn build(&self) -> BuildIdentity {
        match (self.bundle_id.as_deref(), self.tag.as_deref()) {
            // `scripts/reload.sh` names a tagged build `com.cmuxterm.app.debug.<segment>`:
            // runs outside `[a-z0-9]` become one `.` (tag `foo-bar` is `…debug.foo.bar`).
            (None, Some(tag)) => {
                let segment: Vec<&str> = tag
                    .split(|c: char| !c.is_ascii_alphanumeric())
                    .filter(|s| !s.is_empty())
                    .collect();
                BuildIdentity::new(Some(&format!("{DEBUG_BUNDLE_ID}.{}", segment.join("."))), None)
            }
            (bundle_id, _) => BuildIdentity::new(bundle_id, self.shipped_tag.as_deref()),
        }
    }

    /// The app control socket (`ControlSocketPath.resolve` of the build:
    /// [`BuildIdentity::control_socket`], per-build isolation S3) in NEXT's
    /// own `~/.local/state/cmux-next` ([`build_identity::SOCKET_STATE_DIR`]),
    /// since a host's /tmp cleaner deleted a running app's `/tmp` socket
    /// (hq#1870), and never classic cmux's `~/.local/state/cmux`. A path too
    /// long for `sun_path` keeps its old `/tmp` name. An app from before a
    /// move listens where it did: when only its older name exists (in
    /// `~/.local/state/cmux`, else `/tmp`), that is the path. Release's
    /// `cmux.sock` never falls back to classic's folder, where classic
    /// cmux's own release socket has that name.
    ///
    /// The app terminal's `CMUX_SOCKET_PATH` wins, except one that names this
    /// build's socket at a name from before the move (`~/.local/state/cmux/…`
    /// or `/tmp/…`, same file name) that is gone while the build's own socket
    /// is there: a terminal whose daemon outlived the app's update keeps the
    /// old app's environment, and every `cmux` in it said "no cmux app is
    /// running" while NIGHTLY answered at `~/.local/state/cmux-next`
    /// (2026-11-27, NIGHTLY 1.0.0-nightly.4594117542401).
    pub(crate) fn control_socket(&self, home: &Path) -> PathBuf {
        self.control_socket_for(home, |key| std::env::var_os(key))
    }

    fn control_socket_for(
        &self,
        home: &Path,
        env: impl Fn(&str) -> Option<std::ffi::OsString>,
    ) -> PathBuf {
        let own = self.own_control_socket(home);
        let Some(path) = &self.socket_override else {
            return own;
        };
        if path.exists() {
            return path.clone();
        }
        // A Chief's link to the app (`<chief home>/state/app.sock`, ChiefAppLinks) that is gone
        // or dangles while this build's own app answers: an app instance that quit removed it
        // and the relaunched one had not opened Home yet, so every `cmux browser` of the
        // Chief's agents said "no cmux app is running" for two hours while NIGHTLY ran
        // (2026-12-03 22:25 to 00:41). The build is the app the Chief's environment names.
        if is_chief_app_link(path) && own.exists() {
            // A daemon restored from another app's terminal knows the
            // Chief home, but the executable may belong to that other
            // app. Never substitute its socket for a missing link.
            if env("CMUX_CHIEF_OWNER_SOCKET")
                .is_some_and(|v| Path::new(&v).ends_with("optchat/owner.sock"))
                && env("CMUX_CHIEF_HOME")
                    .is_some_and(|v| Path::new(&v).join("state/app.sock") == *path)
            {
                return path.clone();
            }
            return own;
        }
        let pre_move_folder = path.parent().is_some_and(|parent| {
            parent == home.join(build_identity::SOCKET_STATE_DIR_BEFORE)
                || parent == Path::new("/tmp")
        });
        if pre_move_folder && path.file_name() == own.file_name() && own != *path && own.exists() {
            return own;
        }
        path.clone()
    }

    /// [`Self::control_socket`] of the build alone, without the app terminal's override.
    fn own_control_socket(&self, home: &Path) -> PathBuf {
        let old = self
            .build()
            .control_socket(home)
            .unwrap_or_else(|| build_identity::socket_state_dir(home).join("cmux.sock"));
        let Ok(name) = old.strip_prefix("/tmp") else { return old };
        let moved = build_identity::socket_state_dir(home).join(name);
        if moved.as_os_str().len() > cmux_unix_socket::PORTABLE_MAX_PATH_BYTES {
            return old;
        }
        if moved.exists() {
            return moved;
        }
        let before = home.join(build_identity::SOCKET_STATE_DIR_BEFORE).join(name);
        if before.as_os_str().len() <= cmux_unix_socket::PORTABLE_MAX_PATH_BYTES && before.exists()
        {
            return before;
        }
        if old.exists() {
            return old;
        }
        moved
    }

    /// The app's cmux-tui session (`DaemonLauncher.sessionName` of the build,
    /// [`BuildIdentity::app_session`]): `cmux-app-<tag>` for a
    /// `scripts/reload.sh` DEV build, `cmux-app-<channel>` for an untagged
    /// nightly, rc or staging build, `cmux-app` for release, and
    /// `cmux-app--<key hash>` for every other build (the untagged DEV build
    /// among them), so each build reaches its own daemon.
    ///
    /// An untagged NIGHTLY, RC or staging app that adopted the old shared
    /// session (`DaemonLauncher.appNames`, `LegacyChannelSession`, cx-r650e)
    /// runs `cmux-app` instead: the app records that once beside its daemon
    /// state ([`BuildIdentity::legacy_session_marker`]), and this answer
    /// follows the record, so `cmux tab list`, `cmux browser open` and
    /// `cmux pane split` from that app's terminals reach its daemon.
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    pub(crate) fn daemon_session(&self) -> Option<String> {
        let home = std::env::var_os("HOME").map(PathBuf::from)?;
        self.daemon_session_in(&home)
    }

    /// [`Self::daemon_session`] for the user home `home` (tests).
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    pub(crate) fn daemon_session_in(&self, home: &Path) -> Option<String> {
        let session = self.build().app_session()?;
        if self.adopted_legacy_session(home) {
            // `LegacyChannelSession.session`: the old shared daemon session.
            return Some("cmux-app".to_owned());
        }
        Some(session)
    }

    /// Whether this untagged NIGHTLY, RC or staging app adopted the old
    /// shared `cmux-app` session, by its record beside its daemon state.
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    fn adopted_legacy_session(&self, home: &Path) -> bool {
        let build = self.build();
        // The app moves its folder out of classic's at launch (CmuxNext `StateFolderMove`); a marker not
        // moved yet (the move kept it, or this CLI runs before the app launched) still counts.
        [build.legacy_session_marker(home), build.legacy_session_marker_before_move(home)]
            .into_iter()
            .flatten()
            .any(|marker| marker.is_file())
    }

    /// The app daemon's state directory (`CMUX_TUI_STATE_DIR`, CmuxNext
    /// `DaemonLauncher.appNames`) for the user home `home`: the build's own
    /// directory under `~/Library/Application Support/cmux-next`
    /// ([`BuildIdentity::daemon_state_dir`]), or `None` (cmux-tui's default
    /// root) for release and for an app that adopted the old shared session.
    /// The app's daemon and its `cmux link` (whose state directory is
    /// `<this>/link`) run there.
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    pub(crate) fn daemon_state_dir_in(&self, home: &Path) -> Option<PathBuf> {
        if self.adopted_legacy_session(home) {
            return None;
        }
        self.build()
            .daemon_state_dir(&home.join("Library").join("Application Support").join("cmux-next"))
    }
}

/// The state directory an owner of `session` started by this bundled `cmux`
/// gets (`server ensure`, `daemon start`, `daemon restart`), when the caller
/// gives none: the app's own daemon state directory
/// ([`AppIdentity::daemon_state_dir_in`], CmuxNext `DaemonLauncher.appNames`)
/// when `session` is the daemon session of the app this `cmux` ships in, else
/// `None` (cmux-tui's default root, or `CMUX_TUI_STATE_DIR` when set). The app
/// passes `CMUX_TUI_STATE_DIR` itself; a shell does not, and on 2026-12-14 a
/// NIGHTLY's `cmux daemon restart --session cmux-app-nightly` from ssh started
/// its owner in cmux-tui's default root. The app's next ensure was then refused
/// `server.different_state` on every try, since that owner's registry was
/// intact, and the window said the background service was not connected
/// across five builds until the owner was stopped by hand.
pub(crate) fn app_owner_state_dir_with(
    env: impl Fn(&str) -> Option<String>,
    exe: Option<&Path>,
    home: &Path,
    session: &str,
) -> Option<PathBuf> {
    if env("CMUX_TUI_STATE_DIR").is_some_and(|dir| !dir.trim().is_empty()) {
        return None;
    }
    let identity = AppIdentity::detect(&env, exe)?;
    if identity.daemon_session_in(home)? != session {
        return None;
    }
    identity.daemon_state_dir_in(home)
}

/// [`app_owner_state_dir_with`] for this process (macOS); `None` elsewhere.
pub(crate) fn app_owner_state_dir(session: &str) -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let exe = std::env::current_exe().ok();
        let home = std::env::var_os("HOME").filter(|home| !home.is_empty()).map(PathBuf::from)?;
        app_owner_state_dir_with(|key| std::env::var(key).ok(), exe.as_deref(), &home, session)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = session;
        None
    }
}

/// Variables of an app terminal or agent that name that app's daemon, Chief
/// or acpmux, beside `CMUX_SOCKET_PATH`, `CMUX_BUNDLE_ID` and `CMUX_TAG`:
/// ignored by a `cmux` bundled in another app (per-build isolation S4).
pub(crate) const OTHER_APP_STATE_KEYS: [&str; 15] = [
    "CMUX_TUI_SOCKET",
    "CMUX_MUX_SOCKET",
    "CMUX_APP_DAEMON_SOCKET",
    "CMUX_CHIEF_OWNER_SOCKET",
    "CMUX_CHIEF_HOME",
    "CMUX_NEXT_CHIEF_HOME",
    "CMUX_NEXT_CHIEF_ROOT",
    "CMUX_NEXT_CHIEF_BUILD_ID",
    "CMUX_NEXT_CHIEF_ACCOUNT",
    "CMUX_NEXT_MUX_HOME",
    "CMUX_NEXT_ACPMUX_ROOT",
    "CMUX_NEXT_SOCKET_PATH",
    "CMUX_NEXT_CONFIG_FILE",
    "ACPMUX_HOME",
    "ACPMUX_SOCKET",
];

/// Whether this process is a `cmux` bundled in one app, run in a terminal
/// of another app (`env` names another build): then [`OTHER_APP_STATE_KEYS`]
/// are that app's and [`AppIdentity::detect`] acts for the own bundle.
pub(crate) fn in_other_apps_terminal(
    env: impl Fn(&str) -> Option<String>,
    exe: Option<&Path>,
) -> bool {
    let non_empty = |key: &str| env(key).filter(|value| !value.trim().is_empty());
    let socket_override = non_empty("CMUX_SOCKET_PATH").map(PathBuf::from);
    let env_bundle = non_empty("CMUX_BUNDLE_ID");
    let env_tag = non_empty("CMUX_TAG");
    if socket_override.is_none() && env_bundle.is_none() && env_tag.is_none() {
        return false;
    }
    let from_env = AppIdentity::new(env_bundle, env_tag.as_deref(), socket_override);
    AppIdentity::from_bundle(exe).is_some_and(|own| own.names_other_build(&from_env))
}

/// [`in_other_apps_terminal`] of this process (its environment and executable).
pub(crate) fn this_process_in_other_apps_terminal() -> bool {
    let exe = std::env::current_exe().ok();
    in_other_apps_terminal(|key| std::env::var(key).ok(), exe.as_deref())
}

/// One stderr line per process: this `cmux` belongs to `own` but runs in a
/// terminal of `other`, and acts for its own app.
fn warn_other_app_once(own: &AppIdentity, other: &AppIdentity) {
    static WARNED: std::sync::Once = std::sync::Once::new();
    let name = |identity: &AppIdentity| {
        let bundle = identity.bundle_id.as_deref().unwrap_or("an unknown bundle");
        match identity.tag.as_deref() {
            Some(tag) => format!("{bundle} (tag {tag})"),
            None => bundle.to_owned(),
        }
    };
    WARNED.call_once(|| {
        eprintln!(
            "cmux: warning: this cmux belongs to {}, but this terminal is of {}; it acts for its own app. \
             To act for {}, run that app's own cmux; to use this one without the warning, unset \
             CMUX_BUNDLE_ID CMUX_TAG CMUX_SOCKET_PATH CMUX_TUI_SOCKET CMUX_CHIEF_HOME.",
            name(own),
            name(other),
            name(other)
        );
    });
}

/// The app's session socket: `DaemonLauncher` starts the owner with
/// `TMPDIR` set to the per-user Darwin temp directory, whatever this
/// process's `TMPDIR` is, and in the runtime directory of its HOME's scope
/// (`cmux_daemon_launch_core::runtime_scope`; none on the account's own HOME).
#[cfg(target_os = "macos")]
pub(crate) fn app_daemon_socket(identity: &AppIdentity) -> Option<PathBuf> {
    let session = identity.daemon_session()?;
    let base = darwin_user_temp_dir().unwrap_or_else(|| PathBuf::from("/tmp"));
    let scope = app_runtime_scope();
    cmux_tui_core::server::try_default_socket_path_in_base_scoped(&session, &base, scope.as_deref())
        .ok()
}

/// The runtime scope of the app this process belongs to: the app's terminals
/// carry the app's HOME, so the HOME rule gives the scope its launcher chose.
#[cfg(target_os = "macos")]
pub(crate) fn app_runtime_scope() -> Option<String> {
    let home = std::env::var("HOME").ok();
    cmux_daemon_launch_core::runtime_scope::scope(
        home.as_deref(),
        cmux_daemon_launch_core::runtime_scope::account_home().as_deref(),
    )
}

/// `confstr(_CS_DARWIN_USER_TEMP_DIR)`, as the app's `userTemporaryDirectory`.
#[cfg(target_os = "macos")]
pub(crate) fn darwin_user_temp_dir() -> Option<PathBuf> {
    use std::os::unix::ffi::OsStringExt;
    // SAFETY: a null buffer of length 0 asks for the required length.
    let length = unsafe { libc::confstr(libc::_CS_DARWIN_USER_TEMP_DIR, std::ptr::null_mut(), 0) };
    if length == 0 {
        return None;
    }
    let mut buffer = vec![0u8; length];
    // SAFETY: buffer holds `length` bytes, the size confstr reported.
    let written = unsafe {
        libc::confstr(libc::_CS_DARWIN_USER_TEMP_DIR, buffer.as_mut_ptr().cast(), length)
    };
    if written == 0 {
        return None;
    }
    let end = buffer.iter().position(|byte| *byte == 0).unwrap_or(buffer.len());
    buffer.truncate(end);
    (!buffer.is_empty()).then(|| PathBuf::from(std::ffi::OsString::from_vec(buffer)))
}

/// `…/Foo.app` for an executable at `…/Foo.app/Contents/Resources/bin/cmux`
/// or `…/Foo.app/Contents/MacOS/cmux`, or a link to one from outside the
/// bundle (Homebrew's `/opt/homebrew/bin/cmux`, a PATH shim): macOS's
/// `current_exe` is the path the process was started by, not the link's
/// target, so a linked `cmux` lost its app and reached `main.sock`, a session
/// nothing starts, while the app's daemon ran (cmux#53045).
pub(crate) fn containing_app_bundle(exe: &Path) -> Option<PathBuf> {
    lexical_app_bundle(exe).or_else(|| lexical_app_bundle(&std::fs::canonicalize(exe).ok()?))
}

fn lexical_app_bundle(exe: &Path) -> Option<PathBuf> {
    exe.ancestors()
        .find(|path| path.extension().is_some_and(|extension| extension == "app"))
        .filter(|bundle| exe.starts_with(bundle.join("Contents")))
        .map(Path::to_path_buf)
}

/// The tag a tagged bundle id carries (`com.cmuxterm.app.debug.<tag>` or
/// `com.cmuxterm.app.<channel>.<tag>`), sanitized.
/// A DEV or tagged debug build (`com.cmuxterm.app.debug[.<tag>]`), the only
/// app whose control socket `cmux app call` may use.
pub(crate) fn is_debug_bundle(bundle_id: &str) -> bool {
    bundle_id
        .strip_prefix(DEBUG_BUNDLE_ID)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with('.'))
}

fn bundle_tag(bundle_id: &str) -> Option<String> {
    let bundle_id = bundle_id.trim();
    std::iter::once(DEBUG_BUNDLE_ID)
        .chain(CHANNELS.iter().map(|(id, _)| *id))
        .find_map(|prefix| bundle_id.strip_prefix(prefix)?.strip_prefix('.'))
        .and_then(sanitize)
}

/// `ControlSocketPath.sanitize`: lowercase, runs outside `[a-z0-9]` become
/// one `-`, no leading or trailing `-`.
pub(crate) fn sanitize(raw: &str) -> Option<String> {
    let mut slug = String::with_capacity(raw.len());
    for character in raw.chars().flat_map(char::to_lowercase) {
        if character.is_ascii_lowercase() || character.is_ascii_digit() {
            slug.push(character);
        } else if !slug.ends_with('-') {
            slug.push('-');
        }
    }
    let slug = slug.trim_matches('-');
    (!slug.is_empty()).then(|| slug.to_owned())
}

/// The build the app bundle around `exe` holds on disk (`CFBundleVersion`, and
/// `CFBundleShortVersionString` for display): the installed build. `None` outside a cmux app.
#[cfg(unix)]
pub(crate) fn bundle_build(exe: &Path) -> Option<crate::cli::InstalledApp> {
    let bundle = containing_app_bundle(exe)?;
    let info = plist::Value::from_file(bundle.join("Contents/Info.plist")).ok()?;
    let dictionary = info.as_dictionary()?;
    if !dictionary.get("CFBundleIdentifier")?.as_string()?.starts_with("com.cmuxterm.app") {
        return None;
    }
    let text = |key: &str| {
        dictionary
            .get(key)
            .and_then(plist::Value::as_string)
            .map(str::trim)
            .filter(|v| !v.is_empty())
    };
    Some(crate::cli::InstalledApp {
        build: text("CFBundleVersion")?.to_owned(),
        version: text("CFBundleShortVersionString").map(str::to_owned),
    })
}

/// The Chief home's constant link to the app's control socket
/// (`<chief home>/state/app.sock`, cmux-home-rules `chief_home::links`).
fn is_chief_app_link(path: &Path) -> bool {
    path.file_name().is_some_and(|name| name == "app.sock")
        && path.parent().and_then(Path::file_name).is_some_and(|name| name == "state")
}

#[cfg(test)]
#[path = "app_identity_tests.rs"]
mod tests;
