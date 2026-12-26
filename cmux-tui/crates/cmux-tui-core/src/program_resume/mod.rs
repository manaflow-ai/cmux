//! The Program Resume Protocol (OSC 7577) in the daemon
//! (docs/program-resume.md): a pane's programs say how to bring them back,
//! the daemon keeps that as a durable record (`program_resume_store`) and
//! runs it in the same tab after the pane's shell is lost
//! (`mux::terminal_respawn::prefill`).

pub(crate) mod report;

use base64::Engine as _;

/// The variable a pane's first process gets its token in.
pub(crate) const TOKEN_ENV: &str = "OSC7577_TOKEN";
/// Bodies kept between two takes; more in one output chunk drop the oldest.
const MAX_PENDING: usize = 8;
/// An owner that exited this shortly before its terminal ended still counts
/// as running (logout, shutdown).
pub(crate) const EXIT_GRACE_MS: u64 = 2_000;
/// The longest parent walk from an owner up to the pane's first process.
const MAX_ANCESTRY: usize = 64;

/// OSC 7577 bodies one pane printed since the last take, whether a command
/// started (OSC 133 `C`) and whether a prompt started (OSC 133 `A`: the
/// shell has its terminal back).
#[derive(Debug, Default)]
pub(crate) struct PendingReports {
    pub(crate) bodies: std::collections::VecDeque<Vec<u8>>,
    pub(crate) command_started: bool,
    pub(crate) prompt_started: bool,
    /// A prompt started after a command started, both in this take: the
    /// command ended within it (a resume that ended at once).
    pub(crate) prompt_after_command: bool,
    /// The program word of the newest command that started in this take,
    /// read only while the daemon offers agent hooks
    /// (mux/agent_resume_offer.rs); memory only.
    pub(crate) started_program: Option<String>,
}

impl PendingReports {
    pub(crate) fn push(&mut self, body: &[u8]) {
        if self.bodies.len() == MAX_PENDING {
            self.bodies.pop_front();
        }
        self.bodies.push_back(body.to_vec());
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.bodies.is_empty()
            && !self.command_started
            && !self.prompt_started
            && self.started_program.is_none()
    }
}

/// A new random token: 24 bytes from the system's secure source as 32
/// characters of `[A-Za-z0-9_-]`. `None` when the source fails.
pub(crate) fn mint_token() -> Option<String> {
    let mut bytes = [0u8; 24];
    getrandom::fill(&mut bytes).ok()?;
    Some(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes))
}

/// The daemon runs as root: it accepts no report and resumes nothing.
pub(crate) fn elevated() -> bool {
    #[cfg(unix)]
    {
        // SAFETY: geteuid has no preconditions.
        unsafe { libc::geteuid() == 0 }
    }
    #[cfg(not(unix))]
    {
        false
    }
}

/// The daemon's own user id.
pub(crate) fn own_uid() -> Option<u32> {
    #[cfg(unix)]
    {
        // SAFETY: getuid has no preconditions.
        Some(unsafe { libc::getuid() })
    }
    #[cfg(not(unix))]
    {
        None
    }
}

/// Whether `pid` is `first` or one of its descendants.
pub(crate) fn descends_from(pid: u32, first: u32) -> bool {
    let mut current = pid;
    for _ in 0..MAX_ANCESTRY {
        if current == first {
            return true;
        }
        match crate::process_resources::parent_process(current) {
            Some(parent) if parent != current && parent > 1 => current = parent,
            _ => return false,
        }
    }
    false
}

/// The nearest ancestor of `pid` (its parent, its parent's parent, up to
/// `first`) that is one of `owners`: the record owner a nested program runs
/// under (Claude, then `zsh -c`, then `claude -p`).
pub(crate) fn nearest_ancestor_among(pid: u32, first: u32, owners: &[u32]) -> Option<u32> {
    let mut current = pid;
    for _ in 0..MAX_ANCESTRY {
        if current == first {
            return None;
        }
        match crate::process_resources::parent_process(current) {
            Some(parent) if parent != current && parent > 1 => current = parent,
            _ => return None,
        }
        if owners.contains(&current) {
            return Some(current);
        }
    }
    None
}

/// `argv` for a person to read: shell-quoted, with every control, bidi or
/// zero-width character shown as `\u{XXXX}`, so the line cannot hide or
/// reorder text.
pub(crate) fn display_command(argv: &[String]) -> String {
    let escaped: Vec<String> = argv
        .iter()
        .map(|arg| {
            arg.chars()
                .map(|c| {
                    if c.is_control() || is_invisible_format(c) {
                        format!("\\u{{{:04X}}}", u32::from(c))
                    } else {
                        c.to_string()
                    }
                })
                .collect()
        })
        .collect();
    let quote = |arg: &String| {
        let plain = !arg.is_empty()
            && arg.bytes().all(|b| b.is_ascii_alphanumeric() || b"_./=:@%+,-\\{}".contains(&b));
        if plain { arg.clone() } else { format!("'{}'", arg.replace('\'', "'\\''")) }
    };
    escaped.iter().map(quote).collect::<Vec<_>>().join(" ")
}

fn is_invisible_format(c: char) -> bool {
    matches!(
        u32::from(c),
        0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x2064 | 0x2066..=0x2069 | 0xFEFF | 0x061C
    )
}

/// Write the one-time file `__resume-exec` reads for `record`: its argv,
/// directory and whether the directory came from the report, as JSON, in a
/// private (0700) directory, the file 0600 and new. Returns its path.
pub(crate) fn write_exec_file(
    dir: &std::path::Path,
    record: &crate::workspace_registry::program_resume_store::ProgramResumeRecord,
) -> std::io::Result<std::path::PathBuf> {
    use std::io::Write as _;
    #[cfg(unix)]
    use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _, PermissionsExt as _};
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    builder.mode(0o700);
    builder.create(dir)?;
    #[cfg(unix)]
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    let mut name = [0u8; 12];
    getrandom::fill(&mut name).map_err(|_| std::io::Error::other("no random source"))?;
    let path =
        dir.join(format!("{}.json", base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(name)));
    let body = serde_json::json!({
        "argv": record.argv,
        "cwd": record.cwd,
        "cwd_from_key": record.cwd_from_key,
    });
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    options.mode(0o600);
    let mut file = options.open(&path)?;
    file.write_all(body.to_string().as_bytes())?;
    Ok(path)
}
