//! Git in a projected folder compares a file's size and whole-second mtime only. The index came
//! from the Mac, so its inode, device, owner and ctime never match this mount's: with git's
//! default checks every `git status` would read every tracked file once, fetching all of them
//! from the Mac (cmuxterm-hq: 1.1 GB and minutes before an agent's first answer, against 3 s).
//! Only this machine's git settings change, never the folder: `~/.gitconfig` includes
//! [`MOUNTS`], which holds one `includeIf "gitdir:<mount>/"` per mount, naming [`STAT`].
use std::io::Write as _;
use std::path::Path;

pub(super) const STAT: &str = "git-stat.config";
pub(super) const MOUNTS: &str = "git-mounts.config";
const STAT_TEXT: &str = "[core]\n\tcheckStat = minimal\n\ttrustctime = false\n";

/// Makes `at` (and every repository below it) use [`STAT`]; `dir` is the projections'
/// state folder, `home` the work user's home.
///
/// `~/.gitconfig` includes [`MOUNTS`], so a torn [`MOUNTS`] (power cut mid-append) breaks
/// every git command on the machine ("bad config line"). Our two files are therefore
/// replaced whole, synced, then renamed in ([`replace`]), and [`MOUNTS`] is rebuilt from
/// its well-formed sections only ([`heal`]).
pub(super) fn keep(dir: &Path, home: &Path, at: &Path) -> std::io::Result<()> {
    let stat = dir.join(STAT);
    if std::fs::read_to_string(&stat).ok().as_deref() != Some(STAT_TEXT) {
        replace(&stat, STAT_TEXT.as_bytes())?;
    }
    let mounts = dir.join(MOUNTS);
    let known = std::fs::read(&mounts).unwrap_or_default();
    let mut sections = sections(&String::from_utf8_lossy(&known), &stat);
    let section = section(at, &stat);
    if !sections.contains(&section) {
        sections.push(section);
    }
    let text = sections.concat();
    if known != text.as_bytes() {
        replace(&mounts, text.as_bytes())?;
    }
    let global = home.join(".gitconfig");
    let include = include(&mounts);
    let text = std::fs::read_to_string(&global).unwrap_or_default();
    if !text.contains(&include) {
        // Appended, not replaced: `~/.gitconfig` is the person's (often a dotfiles link).
        let lead = if text.is_empty() || text.ends_with('\n') { "" } else { "\n" };
        let mut file = std::fs::OpenOptions::new().create(true).append(true).open(&global)?;
        file.write_all(format!("{lead}{include}").as_bytes())?;
        file.sync_all()?;
    }
    Ok(())
}

/// Rewrites `dir`'s [`MOUNTS`] without what it cannot parse (a daemon start: a machine
/// powered off mid-write gets git back before its next mount). `Ok(false)`: nothing to do.
pub(super) fn heal(dir: &Path) -> std::io::Result<bool> {
    let mounts = dir.join(MOUNTS);
    let Ok(known) = std::fs::read(&mounts) else { return Ok(false) };
    let text = sections(&String::from_utf8_lossy(&known), &dir.join(STAT)).concat();
    if known == text.as_bytes() {
        return Ok(false);
    }
    replace(&mounts, text.as_bytes())?;
    Ok(true)
}

/// The well-formed `includeIf` sections in `text`, each once, in order; a torn tail, NULs
/// or any other line is dropped.
fn sections(text: &str, stat: &Path) -> Vec<String> {
    let path = format!("\tpath = {}", stat.display());
    let lines: Vec<&str> = text.split('\n').collect();
    let mut kept: Vec<String> = Vec::new();
    for pair in lines.windows(2) {
        let [head, next] = pair else {
            continue;
        };
        let Some(at) = head
            .strip_prefix("[includeIf \"gitdir:")
            .and_then(|rest| rest.strip_suffix("/\"]"))
        else {
            continue;
        };
        if *next != path || at.is_empty() || at.contains(['"', '\\', '\0']) {
            continue;
        }
        // A whole path line whose newline never reached the disk still counts.
        let section = section(Path::new(at), stat);
        if !kept.contains(&section) {
            kept.push(section);
        }
    }
    kept
}

/// Writes `to` whole or not at all: a synced temp file renamed over it, then the folder
/// synced, so a power cut leaves the old file or the new one, never a torn one.
fn replace(to: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut name = to.file_name().unwrap_or_default().to_owned();
    name.push(format!(".{}.new", std::process::id()));
    let temp = to.with_file_name(name);
    let written = (|| {
        let mut file = std::fs::File::create(&temp)?;
        if let Ok(meta) = std::fs::metadata(to) {
            file.set_permissions(meta.permissions())?;
        }
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(&temp, to)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    written?;
    if let Some(parent) = to.parent().filter(|parent| !parent.as_os_str().is_empty()) {
        std::fs::File::open(parent)?.sync_all()?;
    }
    Ok(())
}

/// The `includeIf` for `at`: git adds `**` after a trailing `/`, so it holds below `at` too.
pub(super) fn section(at: &Path, stat: &Path) -> String {
    format!("[includeIf \"gitdir:{}/\"]\n\tpath = {}\n", at.display(), stat.display())
}

pub(super) fn include(mounts: &Path) -> String {
    format!("[include]\n\tpath = {}\n", mounts.display())
}
