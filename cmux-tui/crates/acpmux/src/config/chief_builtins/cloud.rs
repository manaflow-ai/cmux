//! The account and build space of the app that owns a local Chief.

use cmux_build_space::BuildSpace;
use std::path::{Path, PathBuf};

pub(crate) const LAUNCHER_KEYS: &[&str] = &[
    cmux_build_space::ENV,
    cmux_build_space::MOBILE_ENV,
    "CMUX_CLOUD_V2_TEAM",
    "CMUX_CLOUD_V2_URL",
    "CMUX_CLOUD_V2_TOKEN",
    "CMUX_CLOUD_V2_TOKEN_SEED",
    "CMUX_CLOUD_V2_TOKEN_COMMAND",
    "CMUX_CLOUD_V2_CREDENTIALS_COMMAND",
];

/// A Chief app control link and the home that publishes it. The owner
/// socket can be the private link of a secondary Chief under this root.
pub struct App {
    pub control: PathBuf,
    home: PathBuf,
}

impl App {
    pub fn from_env(get: impl Fn(&str) -> Option<String>) -> Option<Self> {
        get("CMUX_CHIEF_OWNER_SOCKET").filter(|v| !v.trim().is_empty())?;
        let home = PathBuf::from(get("CMUX_CHIEF_HOME")?);
        let control = PathBuf::from(get("CMUX_SOCKET_PATH")?);
        (home.is_absolute() && control == home.join("state/app.sock"))
            .then_some(Self { home, control })
    }

    pub fn space(&self) -> Result<Option<BuildSpace>, String> {
        recorded_space(&self.home)
    }
}

/// Match the CLI's legacy Nightly account rule. Tagged builds have a
/// dotted bundle or build key, with an optional account suffix. Explicit
/// or isolated homes need an owner record, even an empty one.
fn shared_account(home: &Path, user: &Path) -> bool {
    home.parent() == Some(cmux_agent_pane_policy::build_identity::chief_homes_root(user).as_path())
        && home
            .file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|name| name != "isolated" && !name.contains('.'))
}

/// The Swift owner writes this atomically when it starts. A missing
/// record is compatible only with older untagged homes.
pub(super) fn recorded_space(home: &Path) -> Result<Option<BuildSpace>, String> {
    use std::io::{ErrorKind, Read};
    let record = home.join("tui/build-space");
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = match opts.open(&record) {
        Ok(file) => file,
        Err(e)
            if e.kind() == ErrorKind::NotFound
                && dirs::home_dir().is_some_and(|user| shared_account(home, &user)) =>
        {
            return Ok(None);
        }
        Err(e) => return Err(format!("could not read the Chief owner's build space: {e}")),
    };
    if !file.metadata().is_ok_and(|m| m.is_file() && m.len() <= 68) {
        return Err("invalid Chief build space record".into());
    }
    let mut value = String::new();
    file.take(69)
        .read_to_string(&mut value)
        .map_err(|e| format!("reading the Chief owner's build space: {e}"))?;
    if value.is_empty() {
        return Ok(None);
    }
    BuildSpace::parse(&value).map(Some).ok_or_else(|| "invalid Chief build space".into())
}

/// Only the bridge shipped beside this daemon receives an account
/// command. Reconstruct it after the app route replaces launcher env.
pub(crate) fn sign_in_bridge(
    env: &mut std::collections::BTreeMap<String, String>,
) -> Result<(), String> {
    let get = |k: &str| env.get(k).cloned();
    let app = App::from_env(get).ok_or("no app link for the Chief Cloud bridge")?;
    let cli = get("CMUX_BIN")
        .filter(|s| !s.is_empty())
        .ok_or("no bundled cmux CLI for the Chief Cloud bridge")?;
    if env.get(cmux_build_space::ENV).map(String::as_str)
        != app.space()?.as_ref().map(BuildSpace::as_str)
    {
        return Err("the Chief owner's build space changed during launch".into());
    }
    let argv = serde_json::json!([cli, "--app-socket", app.control, "--json", "auth", "token"]);
    env.insert("CMUX_CLOUD_V2_TOKEN_COMMAND".into(), argv.to_string());
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[test]
fn a_chief_route_distinguishes_legacy_accounts_from_tagged_owners() {
    let user = Path::new("/Users/april");
    let base = user.join(".cmux/chief");
    assert!(shared_account(&base.join("default"), user));
    assert!(shared_account(&base.join("other-account"), user));
    assert!(!shared_account(&base.join("com.cmuxterm.app.debug.build"), user));
    assert!(!shared_account(&base.join("com.cmuxterm.app.debug.build.person"), user));
    assert!(!shared_account(&base.join("isolated/desk"), user));
    assert!(!shared_account(Path::new("/elsewhere/default"), user));
}
