//! The tagged DEV build `cmux dev stress-mock` loads, and every path of it, derived from the tag
//! alone: never from the caller's environment (`ACPMUX_SOCKET`, `CMUX_SOCKET_PATH`, ...), which in
//! another cmux's terminal names that cmux.

use std::path::{Path, PathBuf};

use cmux_agent_pane_policy::build_identity::{BuildIdentity, BuildKind, tag_slug};

use super::plan::{LEGACY_CODEX_NAMES, PROFILE};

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
        // A tagged DEV build has its own control socket (never the untagged build's) and its own
        // acpmux home under `builds/<key>`: the resolver gives it no shared root.
        if build.keeps_shared_roots() {
            return Err(format!("{tag} keeps the shared roots; pick a DEV tag"));
        }
        let app_socket =
            build.control_socket(user_home).ok_or("the build has no control socket")?;
        let acpmux_home = build.acpmux_home(user_home);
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

    /// Where the chats' project folders are: the mock edits files only under it.
    pub fn projects(&self) -> PathBuf {
        self.acpmux_home.join("projects")
    }

    /// The project folder a chat runs in (`api-server-003`), under [`Self::projects`].
    pub fn workspace_dir(&self, name: &str) -> PathBuf {
        let slug: String = name
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '-' })
            .collect();
        let slug = slug.split('-').filter(|p| !p.is_empty()).collect::<Vec<_>>().join("-");
        self.projects().join(slug)
    }

    /// The mock's harness profile file, in the build's own harness folder
    /// (`config::profiles::build_harness_dir`).
    pub fn profile_file(&self) -> PathBuf {
        self.profile_file_for(PROFILE)
    }

    /// The profile file of the harness `id` in the build's own folder.
    pub fn profile_file_for(&self, id: &str) -> PathBuf {
        self.acpmux_home.join("harnesses").join(format!("{id}.toml"))
    }

    /// Where an older seed set a Codex profile of the build's own aside while the mock took its
    /// id (not a `.toml`, so acpmux does not load it).
    pub fn set_aside_file_for(&self, id: &str) -> PathBuf {
        self.profile_file_for(id).with_extension("toml.before-stress-mock")
    }

    /// Writes the mock's own profile ([`PROFILE`]); never a file of Codex's ids, so the build's
    /// Codex stays its own. Whether the file changed: an unchanged one needs no config reload.
    pub fn write_profile(
        &self,
        mock: &Path,
        speed: f64,
        approval_timeout: u64,
    ) -> Result<(PathBuf, bool), String> {
        let path = self.profile_file();
        let text = profile_toml(mock, speed, approval_timeout, &self.projects());
        match std::fs::read_to_string(&path) {
            Ok(old) if old == text => return Ok((path, false)),
            // A profile of that id the person wrote: never written over.
            Ok(old) if !is_ours(&old) => {
                return Err(format!(
                    "{} is a harness profile this tool did not write; move it, then seed again",
                    path.display()
                ));
            }
            _ => {}
        }
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        }
        std::fs::write(&path, text).map_err(|e| format!("{}: {e}", path.display()))?;
        Ok((path, true))
    }

    /// Whether an older seed's mock still stands in one of Codex's own ids
    /// ([`LEGACY_CODEX_NAMES`]).
    pub fn codex_taken_by_mock(&self) -> bool {
        LEGACY_CODEX_NAMES
            .iter()
            .any(|id| std::fs::read_to_string(self.profile_file_for(id)).is_ok_and(|t| is_ours(&t)))
    }

    /// Removes the mock's profile, and the ones an older seed wrote under Codex's ids, and puts
    /// back the Codex profiles that seed set aside: the build's Codex is its own again.
    pub fn restore_profile(&self) -> Result<(), String> {
        let ours = |path: &Path| std::fs::read_to_string(path).is_ok_and(|t| is_ours(&t));
        let mock = self.profile_file();
        if ours(&mock) {
            std::fs::remove_file(&mock).map_err(|e| format!("{}: {e}", mock.display()))?;
        }
        for id in LEGACY_CODEX_NAMES {
            let path = self.profile_file_for(id);
            if ours(&path) {
                std::fs::remove_file(&path).map_err(|e| format!("{}: {e}", path.display()))?;
            }
            let aside = self.set_aside_file_for(id);
            if aside.exists() && !path.exists() {
                std::fs::rename(&aside, &path).map_err(|e| format!("{}: {e}", path.display()))?;
            }
        }
        Ok(())
    }
}

/// The mock's file name, the only program the seed puts in place of Codex.
const MOCK_FILE: &str = "cmux-mock-codex";

/// The first line of the mock's profile: how `clear` knows the file is its own. The only marker,
/// below every UI: nothing a client is sent says the harness is a mock.
const MARKER: &str = "# Written by `cmux dev stress-mock seed`";

fn is_ours(text: &str) -> bool {
    text.starts_with(MARKER)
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

/// The mock's profile: `cmux-mock-codex` under its own id ([`PROFILE`]), run as acpmux runs
/// Codex (`app-server`, the Codex family), with its knobs in its environment.
///
/// `CODEX_PATH` names the mock too. acpmux picks the Codex it runs for a chat's own work (its
/// title, the prompt coach and other `codex exec` completions, the live model list, login and
/// usage reads) from the chat's harness profile: `CODEX_PATH`, else a program named exactly
/// `codex`, else the `codex` on PATH. Without it a title for every seeded chat ran the person's
/// real Codex (incident 2026-12-04 02:11Z). `no_model`: its chats call no model, so acpmux meters
/// them as zero tokens and reads no Codex transcript for their usage.
pub(super) fn profile_toml(
    mock: &Path,
    speed: f64,
    approval_timeout: u64,
    scratch: &Path,
) -> String {
    format!(
        "{MARKER}: cmux-mock-codex beside Codex (no model, no network, no account); \
         `cmux dev stress-mock clear` removes it.\n\
         id = {}\n\
         name = \"Codex stress mock\"\n\
         family = \"codex\"\n\
         description = \"cmux-mock-codex for cmux dev stress-mock: no model, no network, no account\"\n\
         no_model = true\n\
         command = {}\n\
         args = [\"app-server\"]\n\
         \n\
         [env]\n\
         CODEX_PATH = {}\n\
         CMUX_MOCK_CODEX_SPEED = \"{speed}\"\n\
         CMUX_MOCK_CODEX_APPROVAL_TIMEOUT_S = \"{approval_timeout}\"\n\
         CMUX_MOCK_CODEX_SCRATCH = {}\n",
        quoted(PROFILE),
        quoted(&mock.to_string_lossy()),
        quoted(&mock.to_string_lossy()),
        quoted(&scratch.to_string_lossy()),
    )
}

/// What an older seed wrote under Codex's id `id`: the mock in Codex's place. Only tests write
/// it, to check that `clear` and the next seed take it back off.
#[cfg(test)]
pub(super) fn legacy_profile_toml(id: &str, mock: &Path) -> String {
    format!(
        "{MARKER}: cmux-mock-codex in place of Codex\nid = {}\ncommand = {}\nargs = [\"app-server\"]\n",
        quoted(id),
        quoted(&mock.to_string_lossy())
    )
}

/// The mock binary: `given`, else `cmux-mock-codex` beside this program, else on PATH. Its file
/// (symlinks followed) must be named `cmux-mock-codex`: acpmux runs any `*-codex` through its
/// Codex bridge, and a renamed real Codex (`cmux-codex`) would call a model.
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
    if path.file_name().and_then(|s| s.to_str()) != Some(MOCK_FILE) {
        return Err(format!("{}: the mock's file must be named {MOCK_FILE}", path.display()));
    }
    Ok(path)
}
