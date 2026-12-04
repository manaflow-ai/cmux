//! The session ledger (docs/program-resume.md): one JSON line per agent
//! session event, appended to this machine's file in a private folder. The
//! hook helper writes a session's start and end; the daemon writes how each
//! resume after a crash went (`resume`, `resume_exit`).

use std::path::PathBuf;

use serde_json::Value;

/// The ledger folder: `$CMUX_SESSIONS_DIR`, else `~/.cmux/sessions`.
pub fn dir() -> Option<PathBuf> {
    if let Some(dir) = std::env::var_os("CMUX_SESSIONS_DIR").filter(|dir| !dir.is_empty()) {
        return Some(PathBuf::from(dir));
    }
    let home = std::env::var_os("HOME").filter(|home| !home.is_empty())?;
    Some(PathBuf::from(home).join(".cmux").join("sessions"))
}

/// The name this machine's lines carry.
pub fn machine() -> String {
    crate::machine_name::machine_name()
}

/// Milliseconds since the Unix epoch.
pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or_default()
}

/// Append one line to this machine's file: the folder 0700, the file 0600,
/// the line in one append write.
pub fn append(line: &Value) -> std::io::Result<()> {
    use std::io::Write as _;
    let dir = dir().ok_or_else(|| std::io::Error::other("no home folder"))?;
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt as _;
        builder.mode(0o700);
    }
    builder.create(&dir)?;
    let name: String = machine()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || "-_.".contains(c) { c } else { '_' })
        .collect();
    let mut options = std::fs::OpenOptions::new();
    options.append(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600);
    }
    let mut file = options.open(dir.join(format!("{name}.jsonl")))?;
    let mut text = line.to_string();
    text.push('\n');
    file.write_all(text.as_bytes())
}

/// Whether process `pid` is `harness`'s CLI run without an interactive
/// session (`claude -p`, `codex exec`): its session cannot be resumed in its
/// terminal, so its hook reports nothing there (it is still in the ledger).
pub fn non_interactive_agent(harness: &str, pid: u32) -> bool {
    use crate::workspace_registry::relaunch_store::{AGENT_JOB_ENV_KEYS, job_is_non_interactive};
    crate::platform::process_launch(pid, AGENT_JOB_ENV_KEYS)
        .is_some_and(|job| job_is_non_interactive(harness, &job.argv, &job.env))
}
