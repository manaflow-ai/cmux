//! The tagged DEV build `cmux dev stress-mock` loads, and every path of it, derived from the tag
//! alone: never from the caller's environment (`ACPMUX_SOCKET`, `CMUX_SOCKET_PATH`, ...), which in
//! another cmux's terminal names that cmux.

use std::path::{Path, PathBuf};

use cmux_agent_pane_policy::build_identity::{BuildIdentity, BuildKind, tag_slug};

use super::plan::PROFILE;

/// The shared debug socket of an untagged DEV app; never a target.
const SHARED_DEBUG_SOCKET: &str = "/tmp/cmux-debug.sock";
/// acpmux's limit for a socket path under its home (`acpmux::config::socket_path`).
const SOCKET_PATH_MAX: usize = 96;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Target {
    pub tag: String,
    pub bundle_id: String,
    pub acpmux_home: PathBuf,
    pub acpmux_socket: PathBuf,
    pub app_socket: PathBuf,
    /// The app daemon's session (`cmux-app-<tag>`).
    pub app_session: String,
}

impl Target {
    /// The DEV build `scripts/reload.sh --tag TAG` makes (`com.cmuxterm.app.debug.<tag with dots>`).
    pub fn of_tag(tag: &str, user_home: &Path) -> Result<Target, String> {
        let slug = tag_slug(tag).ok_or_else(|| format!("{tag:?} is not a tag"))?;
        if slug != tag {
            return Err(format!(
                "{tag:?} is not a tag as cmux writes them; did you mean {slug:?}?"
            ));
        }
        let bundle_id = format!("com.cmuxterm.app.debug.{}", slug.replace('-', "."));
        let build = BuildIdentity::new(Some(&bundle_id), None);
        if build.kind() != BuildKind::Dev || build.tag() != Some(slug.as_str()) {
            return Err(format!(
                "{tag} is not a tagged DEV build ({bundle_id}); only DEV builds are loaded"
            ));
        }
        if ["nightly", "rc", "staging", "cmux-next", "release", "stable"].contains(&slug.as_str()) {
            return Err(format!("{tag} names a shipped build's channel; pick a DEV tag"));
        }
        let app_socket =
            build.control_socket(user_home).ok_or("the build has no control socket")?;
        if app_socket == Path::new(SHARED_DEBUG_SOCKET) {
            return Err(format!("refusing {SHARED_DEBUG_SOCKET}: it is the shared debug socket"));
        }
        let acpmux_home = build.acpmux_home(user_home);
        if acpmux_home == user_home.join(".acpmux") {
            return Err("refusing the shared acpmux home (~/.acpmux)".into());
        }
        let acpmux_socket = acpmux_home.join("acpmux.sock");
        if acpmux_socket.as_os_str().len() >= SOCKET_PATH_MAX {
            return Err(format!(
                "{} is too long for a socket; acpmux uses a hashed path then, which this tool does not derive",
                acpmux_socket.display()
            ));
        }
        let app_session = build.app_session().ok_or("the build has no app session")?;
        Ok(Target { tag: slug, bundle_id, acpmux_home, acpmux_socket, app_socket, app_session })
    }

    /// Everything this tool writes, under the build's own acpmux home.
    pub fn root(&self) -> PathBuf {
        self.acpmux_home.join("stress-mock")
    }

    pub fn state_file(&self) -> PathBuf {
        self.root().join("state.json")
    }

    /// The folder a mock chat runs in: empty, the tool's own.
    pub fn workspace_dir(&self, index: usize) -> PathBuf {
        self.root().join("workspaces").join(format!("ws-{index:04}"))
    }

    /// The harness profile file: the build's own harness folder (`config::profiles::build_harness_dir`).
    pub fn profile_file(&self) -> PathBuf {
        self.acpmux_home.join("harnesses").join(format!("{PROFILE}.toml"))
    }

    /// Writes the `codex-mock` profile; its path.
    pub fn write_profile(
        &self,
        mock: &Path,
        speed: f64,
        approval_timeout: u64,
    ) -> Result<PathBuf, String> {
        let path = self.profile_file();
        let text = profile_toml(mock, speed, approval_timeout, &self.root().join("scratch"));
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        }
        std::fs::write(&path, text).map_err(|e| format!("{}: {e}", path.display()))?;
        Ok(path)
    }
}

fn quoted(text: &str) -> String {
    let mut out = String::from("\"");
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if c.is_control() => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// The profile: the mock as a Codex app-server, with its knobs.
pub(super) fn profile_toml(
    mock: &Path,
    speed: f64,
    approval_timeout: u64,
    scratch: &Path,
) -> String {
    format!(
        "# Written by `cmux dev stress-mock seed`: a mock Codex (no model, no network, no account).\n\
         id = \"{PROFILE}\"\n\
         name = \"Codex (mock)\"\n\
         icon = \"codex\"\n\
         family = \"codex\"\n\
         description = \"Made-up Codex turns for stress tests; spends no usage\"\n\
         command = {}\n\
         args = [\"app-server\"]\n\
         \n\
         [env]\n\
         CMUX_MOCK_CODEX_SPEED = \"{speed}\"\n\
         CMUX_MOCK_CODEX_APPROVAL_TIMEOUT_S = \"{approval_timeout}\"\n\
         CMUX_MOCK_CODEX_SCRATCH = {}\n",
        quoted(&mock.to_string_lossy()),
        quoted(&scratch.to_string_lossy()),
    )
}

/// The mock binary: `given`, else `cmux-mock-codex` beside this program, else on PATH. Its name
/// must end in `-codex` (acpmux runs only such a program through its Codex bridge).
pub(super) fn mock_binary(given: Option<&Path>) -> Result<PathBuf, String> {
    let beside = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|d| d.join("cmux-mock-codex")));
    let on_path = || {
        std::env::var_os("PATH")
            .into_iter()
            .flat_map(|p| std::env::split_paths(&p).collect::<Vec<_>>())
            .map(|d| d.join("cmux-mock-codex"))
            .find(|p| p.is_file())
    };
    let path = match given {
        Some(p) => p.to_path_buf(),
        None => beside.filter(|p| p.is_file()).or_else(on_path).ok_or(
            "no cmux-mock-codex beside cmux or on PATH; build it (`cargo build -p cmux-mock-codex`) and pass --mock PATH",
        )?,
    };
    let path = std::fs::canonicalize(&path).map_err(|e| format!("{}: {e}", path.display()))?;
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or_default();
    if !stem.ends_with("-codex") {
        return Err(format!("{}: the mock's file name must end in -codex", path.display()));
    }
    Ok(path)
}
