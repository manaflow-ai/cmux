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
                && !home.parent().is_some_and(|p| p.ends_with("isolated")) =>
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
