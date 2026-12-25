//! The customization tree: every file a person or an agent changes to
//! customize cmux, under one set of logical paths.
//!
//! cmux already hot reloads each of these on save (the settings owner's
//! watcher, the theme folder watcher, the customize app's local reload, the
//! automations runner), so a write to the live tree *is* the preview. This
//! module only names the files and reads and writes them; it starts no
//! watcher and no timer.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::paths::Roots;

/// A file larger than this is left out of generations and named in
/// [`Scan::skipped`]: a customization is text, not media.
pub const MAX_FILE_BYTES: u64 = 2 * 1024 * 1024;
/// More files than this in one part is a mistake (a `node_modules`), not a
/// customization; the rest are named in [`Scan::skipped`].
pub const MAX_FILES_PER_PART: usize = 2000;

/// One kind of customization. The table in [`Part::ALL`] is the whole
/// definition of what a generation holds: adding a row adds a part.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Part {
    Settings,
    Keybindings,
    Themes,
    Views,
    /// Per-surface stylesheets and the agent pane's layout file. A file the
    /// pane reads joins this part rather than making a new one: the part is
    /// written into every generation, and a cmux from before a new part
    /// could not read its history back.
    Styles,
    Automations,
}

impl Part {
    pub const ALL: &'static [Part] = &[
        Part::Settings,
        Part::Keybindings,
        Part::Themes,
        Part::Views,
        Part::Styles,
        Part::Automations,
    ];

    pub fn name(self) -> &'static str {
        match self {
            Part::Settings => "settings",
            Part::Keybindings => "keybindings",
            Part::Themes => "themes",
            Part::Views => "views",
            Part::Styles => "styles",
            Part::Automations => "automations",
        }
    }

    /// One line a person or an agent reads to know what the part is.
    pub fn about(self) -> &'static str {
        match self {
            Part::Settings => "settings (every key in `cmux settings list`)",
            Part::Keybindings => "keyboard shortcuts",
            Part::Themes => "theme files (colors, type, slots); pick one with appearance.themeFile",
            Part::Views => {
                "your own views app (sidebar sections, panes, widgets, commands): cmux-app.json + main.js"
            }
            Part::Styles => {
                "per-surface stylesheets (agent-pane/theme.css and the like) and the agent pane's layout"
            }
            Part::Automations => "automations (when X happens, do Y): one automation.json each",
        }
    }

    /// The part a logical path belongs to.
    pub fn of(path: &str) -> Part {
        match path.split('/').next().unwrap_or_default() {
            SETTINGS => Part::Settings,
            "keybindings.json" => Part::Keybindings,
            "themes" => Part::Themes,
            "customize" => Part::Views,
            "automations" => Part::Automations,
            _ => Part::Styles,
        }
    }
}

/// The settings file's logical path, whatever the file is called on disk.
pub const SETTINGS: &str = "settings.json";
/// The agent pane's layout file (`<config dir>/agent-pane/layout.json`): the
/// JSON object the pane hands its registry's `configure`, whose
/// `quickActions` set the chat header's buttons (CmuxNextAgentPane
/// `AgentPaneCustomization`, webviews `header/quickActions.ts`).
pub const AGENT_PANE_LAYOUT: &str = "agent-pane/layout.json";
/// Surfaces with a user stylesheet (`<config dir>/<surface>/theme.css`).
pub(crate) const STYLE_SURFACES: &[&str] =
    &["agent-pane", "markdown", "diff", "picker", "fileViewer"];

/// One file of a tree, by content.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub sha: String,
    pub size: u64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub exec: bool,
}

/// Logical path to content, in path order.
pub type Tree = BTreeMap<String, Entry>;

/// A file the scan left out, and why.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Skipped {
    pub path: String,
    pub reason: String,
}

/// The live tree as read.
#[derive(Debug, Default)]
pub struct Scan {
    pub tree: Tree,
    pub skipped: Vec<Skipped>,
    /// The newest modification time among the files, in milliseconds.
    pub newest_ms: u64,
    /// Modification time per path, in milliseconds.
    pub mtimes: BTreeMap<String, u64>,
}

#[inline]
fn hex_nibble(nibble: u8) -> u8 {
    if nibble < 10 { b'0' + nibble } else { b'a' + (nibble - 10) }
}

pub fn sha256(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for byte in digest {
        out.push(hex_nibble(byte >> 4) as char);
        out.push(hex_nibble(byte & 0x0f) as char);
    }
    out
}

/// Where a logical path is on disk; `None` for a path no part owns (a
/// manifest from a newer cmux, or a tampered one: never written).
pub fn locate(roots: &Roots, path: &str) -> Option<PathBuf> {
    if path.is_empty()
        || path.split('/').any(|piece| piece.is_empty() || piece == "." || piece == "..")
    {
        return None;
    }
    if path.contains('\\') || Path::new(path).is_absolute() {
        return None;
    }
    let (first, rest) = path.split_once('/').unwrap_or((path, ""));
    match (first, rest) {
        (SETTINGS, "") => Some(roots.settings_file.clone()),
        ("keybindings.json", "") => Some(cmux_config::keybindings_path(&roots.settings_file)),
        ("customize", rest) if !rest.is_empty() => Some(roots.customize_dir.join(rest)),
        ("themes", rest) if !rest.is_empty() => Some(roots.config_dir.join("themes").join(rest)),
        ("automations", rest)
            if rest.ends_with("/automation.json") && rest.matches('/').count() == 1 =>
        {
            Some(roots.automations_dir.join(rest))
        }
        (surface, "theme.css") if STYLE_SURFACES.contains(&surface) => {
            Some(roots.config_dir.join(surface).join("theme.css"))
        }
        ("agent-pane", "layout.json") => Some(roots.config_dir.join(AGENT_PANE_LAYOUT)),
        _ => None,
    }
}

/// Whether the scan would read `path`: a path a part owns that is no dot
/// file, editor backup or `node_modules` entry, and for a theme a `.json`.
/// Only such a path may be written by a profile, because only such a path is
/// in the generation a discard puts back.
pub fn tracked(roots: &Roots, path: &str) -> bool {
    locate(roots, path).is_some()
        && !path.split('/').any(hidden_name)
        && (!path.starts_with("themes/") || path.ends_with(".json"))
}

/// Why writing `path` could lose something for good, given the tree a scan
/// just read: `None` when the write is safe. Safe is a file the scan read
/// (a generation holds its content before the write), or a place where
/// nothing is yet and every folder on the way is a real folder. Anything
/// else is on disk without a copy: a file too large or past the count the
/// scan keeps, or a folder that is a link into somewhere the scan never
/// reads (a dotfiles repo), which a write would follow.
pub fn in_the_way(roots: &Roots, path: &str, live: &Tree) -> Option<Skipped> {
    if live.contains_key(path) {
        return None;
    }
    let skipped = |reason: &str| Some(Skipped { path: path.to_owned(), reason: reason.to_owned() });
    let Some(file) = locate(roots, path) else { return skipped("not a customization path") };
    // `customize/a/b.js`: `customize/a` must be a folder of its own. The
    // part's root may be a link; the scan reads through that one.
    let mut folder = file.parent();
    for _ in 1..path.matches('/').count() {
        let Some(dir) = folder else { break };
        match fs::symlink_metadata(dir) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return skipped("inside a linked folder, which cmux does not read");
            }
            Ok(metadata) if !metadata.is_dir() => return skipped("its folder is a file"),
            _ => {}
        }
        folder = dir.parent();
    }
    match fs::symlink_metadata(&file) {
        Err(_) => None,
        Ok(metadata) if metadata.is_file() && metadata.len() > MAX_FILE_BYTES => {
            skipped(&format!("larger than {} MiB", MAX_FILE_BYTES / 1024 / 1024))
        }
        Ok(_) => skipped("on disk, and not a file cmux keeps a copy of"),
    }
}

/// Files about to be written (logical path to bytes) that the next scan
/// would not keep, given the tree a scan just read: one larger than
/// [`MAX_FILE_BYTES`], or new files that take a folder part (`themes`,
/// `customize`) past [`MAX_FILES_PER_PART`].
pub fn not_kept(files: &BTreeMap<String, Vec<u8>>, live: &Tree) -> Vec<Skipped> {
    let mut out = Vec::new();
    for (path, bytes) in files {
        if bytes.len() as u64 > MAX_FILE_BYTES {
            out.push(Skipped {
                path: path.clone(),
                reason: format!("larger than {} MiB", MAX_FILE_BYTES / 1024 / 1024),
            });
        }
    }
    for prefix in ["themes/", "customize/"] {
        let kept = live.keys().filter(|path| path.starts_with(prefix)).count();
        let added: Vec<&String> = files
            .keys()
            .filter(|path| path.starts_with(prefix) && !live.contains_key(*path))
            .collect();
        if kept + added.len() > MAX_FILES_PER_PART {
            let folder = prefix.trim_end_matches('/');
            out.extend(added.into_iter().map(|path| Skipped {
                path: path.clone(),
                reason: format!("more than {MAX_FILES_PER_PART} files in {folder}"),
            }));
        }
    }
    out
}

/// Every folder a part writes into (the config folder, the customize
/// folder, each part's own folder) and the folders above them, that is not
/// on disk now: what a write would make. Nearest the root last.
pub fn absent_dirs(roots: &Roots) -> Vec<PathBuf> {
    let mut leaves = vec![
        roots.config_dir.clone(),
        roots.customize_dir.clone(),
        roots.config_dir.join("themes"),
        roots.automations_dir.clone(),
    ];
    leaves.extend(STYLE_SURFACES.iter().map(|surface| roots.config_dir.join(surface)));
    let mut out: Vec<PathBuf> = Vec::new();
    for leaf in leaves {
        let mut dir = Some(leaf.as_path());
        while let Some(folder) = dir {
            if folder.as_os_str().is_empty() || fs::symlink_metadata(folder).is_ok() {
                break;
            }
            if !out.iter().any(|have| have == folder) {
                out.push(folder.to_path_buf());
            }
            dir = folder.parent();
        }
    }
    // Deepest first, so taking them away empties a parent before it is tried.
    out.sort_by_key(|dir| std::cmp::Reverse(dir.components().count()));
    out
}

/// Takes away each of `dirs` (deepest first) that is an empty real folder
/// now; returns the ones still there.
pub fn remove_empty_dirs(dirs: &[PathBuf]) -> Vec<PathBuf> {
    let mut sorted = dirs.to_vec();
    sorted.sort_by_key(|dir| std::cmp::Reverse(dir.components().count()));
    sorted.dedup();
    sorted
        .into_iter()
        .filter(|dir| {
            let real = fs::symlink_metadata(dir).is_ok_and(|metadata| metadata.is_dir());
            // `remove_dir` takes only an empty folder.
            real && fs::remove_dir(dir).is_err()
        })
        .collect()
}

/// A name the scan steps over.
fn hidden_name(name: &str) -> bool {
    name.starts_with('.') || name.ends_with('~') || name == "node_modules"
}

/// Reads the live tree. A missing file or folder is simply absent.
pub fn scan(roots: &Roots) -> io::Result<Scan> {
    let mut scan = Scan::default();
    add_file(&mut scan, SETTINGS, &roots.settings_file)?;
    add_file(&mut scan, "keybindings.json", &cmux_config::keybindings_path(&roots.settings_file))?;
    add_dir(&mut scan, "themes", &roots.config_dir.join("themes"), &|name| {
        name.ends_with(".json")
    })?;
    add_dir(&mut scan, "customize", &roots.customize_dir, &|_| true)?;
    for surface in STYLE_SURFACES {
        add_file(
            &mut scan,
            &format!("{surface}/theme.css"),
            &roots.config_dir.join(surface).join("theme.css"),
        )?;
    }
    add_file(&mut scan, AGENT_PANE_LAYOUT, &roots.config_dir.join(AGENT_PANE_LAYOUT))?;
    let automations = &roots.automations_dir;
    for (name, file_type) in sorted_dir_entries(automations, |name| !name.starts_with('.'))? {
        // A regular file directly under `automations/` cannot contain `automation.json`.
        if file_type.is_some_and(|kind| kind.is_file()) {
            continue;
        }
        add_file(
            &mut scan,
            &format!("automations/{name}/automation.json"),
            &automations.join(&name).join("automation.json"),
        )?;
    }
    Ok(scan)
}

/// The bytes of one live file; `None` when it is not there.
pub fn read(roots: &Roots, path: &str) -> io::Result<Option<Vec<u8>>> {
    let Some(file) = locate(roots, path) else { return Ok(None) };
    match fs::read(file) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// Writes one live file atomically, through a symlink when the file is one
/// (a dotfiles repo keeps its link).
pub fn write(roots: &Roots, path: &str, bytes: &[u8], exec: bool) -> io::Result<()> {
    let file = locate(roots, path).ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidInput, format!("{path}: not a customization path"))
    })?;
    let target = cmux_config::fsio::resolve_symlinks(&file);
    cmux_config::fsio::write_atomic(&target, bytes)?;
    set_exec(&target, exec)
}

/// Removes one live file, then its folder when that left it empty (never
/// the part's own root).
pub fn remove(roots: &Roots, path: &str) -> io::Result<()> {
    let Some(file) = locate(roots, path) else { return Ok(()) };
    match fs::remove_file(&file) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    // `customize/a/b.js` may leave `customize/a` empty; `customize` stays.
    let depth = path.matches('/').count();
    let mut dir = file.parent();
    for _ in 1..depth {
        let Some(folder) = dir else { break };
        if fs::remove_dir(folder).is_err() {
            break;
        }
        dir = folder.parent();
    }
    Ok(())
}

#[cfg(unix)]
fn set_exec(path: &Path, exec: bool) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let mut permissions = fs::metadata(path)?.permissions();
    let mode = permissions.mode();
    let wanted = if exec { mode | 0o100 } else { mode & !0o111 };
    if wanted != mode {
        permissions.set_mode(wanted);
        fs::set_permissions(path, permissions)?;
    }
    Ok(())
}

#[cfg(not(unix))]
fn set_exec(_path: &Path, _exec: bool) -> io::Result<()> {
    Ok(())
}

#[cfg(unix)]
fn is_exec(metadata: &fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    metadata.permissions().mode() & 0o100 != 0
}

#[cfg(not(unix))]
fn is_exec(_metadata: &fs::Metadata) -> bool {
    false
}

fn sorted_dir_entries(
    dir: &Path,
    include: impl Fn(&str) -> bool,
) -> io::Result<Vec<(String, Option<fs::FileType>)>> {
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error)
            if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) =>
        {
            return Ok(Vec::new());
        }
        Err(error) => return Err(error),
    };
    let mut out = Vec::new();
    for entry in entries {
        let entry = entry?;
        let file_name = entry.file_name();
        let Some(name) = file_name.to_str() else { continue };
        if !include(name) {
            continue;
        }
        out.push((name.to_owned(), entry.file_type().ok()));
    }
    out.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(out)
}

fn record_file(scan: &mut Scan, logical: &str, metadata: &fs::Metadata, bytes: &[u8]) {
    let modified = metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |since| since.as_millis() as u64);
    scan.newest_ms = scan.newest_ms.max(modified);
    scan.mtimes.insert(logical.to_owned(), modified);
    scan.tree.insert(
        logical.to_owned(),
        Entry { sha: sha256(bytes), size: bytes.len() as u64, exec: is_exec(metadata) },
    );
}

fn read_open_file(
    scan: &mut Scan,
    logical: &str,
    mut handle: File,
    metadata: &fs::Metadata,
) -> io::Result<()> {
    if !metadata.is_file() {
        return Ok(());
    }
    if metadata.len() > MAX_FILE_BYTES {
        scan.skipped.push(Skipped {
            path: logical.to_owned(),
            reason: format!("larger than {} MiB", MAX_FILE_BYTES / 1024 / 1024),
        });
        return Ok(());
    }
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    handle.read_to_end(&mut bytes)?;
    record_file(scan, logical, metadata, &bytes);
    Ok(())
}

/// Opens `file` once and inspects `fstat` metadata on the open handle, avoiding
/// separate path `stat`/`lstat` syscalls before reading.
fn add_opened_file(scan: &mut Scan, logical: &str, file: &Path) -> io::Result<()> {
    let handle = match File::open(file) {
        Ok(handle) => handle,
        Err(error)
            if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) =>
        {
            return Ok(());
        }
        Err(error) => return Err(error),
    };
    let metadata = handle.metadata()?;
    read_open_file(scan, logical, handle, &metadata)
}

fn add_file_with_metadata(
    scan: &mut Scan,
    logical: &str,
    file: &Path,
    metadata: &fs::Metadata,
) -> io::Result<()> {
    if !metadata.is_file() {
        return Ok(());
    }
    if metadata.len() > MAX_FILE_BYTES {
        scan.skipped.push(Skipped {
            path: logical.to_owned(),
            reason: format!("larger than {} MiB", MAX_FILE_BYTES / 1024 / 1024),
        });
        return Ok(());
    }
    let mut handle = match File::open(file) {
        Ok(handle) => handle,
        Err(error)
            if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) =>
        {
            return Ok(());
        }
        Err(error) => return Err(error),
    };
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    handle.read_to_end(&mut bytes)?;
    record_file(scan, logical, metadata, &bytes);
    Ok(())
}

fn add_file(scan: &mut Scan, logical: &str, file: &Path) -> io::Result<()> {
    // On Unix, `File::open` on a directory succeeds and `fstat` reports
    // `!is_file()`, so a single open + fstat replaces `stat` + `open` + `fstat`.
    #[cfg(unix)]
    {
        add_opened_file(scan, logical, file)
    }
    #[cfg(not(unix))]
    {
        // `metadata` follows a link: a linked settings file is its target's text.
        let metadata = match fs::metadata(file) {
            Ok(metadata) => metadata,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
                ) =>
            {
                return Ok(());
            }
            Err(error) => return Err(error),
        };
        add_file_with_metadata(scan, logical, file, &metadata)
    }
}

/// Every file under `dir` that `keep` takes, as `<prefix>/<relative path>`.
/// Dot files, editor backups, `node_modules` and linked folders are left out,
/// the way `cmux ext dev` leaves them out.
fn add_dir(
    scan: &mut Scan,
    prefix: &str,
    dir: &Path,
    keep: &dyn Fn(&str) -> bool,
) -> io::Result<()> {
    let mut pending = vec![(prefix.to_owned(), dir.to_path_buf())];
    let mut count = 0usize;
    while let Some((logical_dir, folder)) = pending.pop() {
        for (name, file_type) in sorted_dir_entries(&folder, |name| !hidden_name(name))? {
            let kind = match file_type {
                Some(kind) => kind,
                None => {
                    let Ok(link) = fs::symlink_metadata(folder.join(&name)) else { continue };
                    link.file_type()
                }
            };
            if kind.is_dir() {
                pending.push((format!("{logical_dir}/{name}"), folder.join(&name)));
            } else if kind.is_file() {
                if !keep(&name) {
                    continue;
                }
                let logical = format!("{logical_dir}/{name}");
                count += 1;
                if count > MAX_FILES_PER_PART {
                    scan.skipped.push(Skipped {
                        path: logical,
                        reason: format!("more than {MAX_FILES_PER_PART} files in {prefix}"),
                    });
                    continue;
                }
                add_opened_file(scan, &logical, &folder.join(&name))?;
            } else if kind.is_symlink() {
                // Linked folders are left out; linked files are read only when `keep` accepts them.
                if !keep(&name) {
                    continue;
                }
                let path = folder.join(&name);
                let Ok(target) = fs::metadata(&path) else { continue };
                if !target.is_file() {
                    continue;
                }
                let logical = format!("{logical_dir}/{name}");
                count += 1;
                if count > MAX_FILES_PER_PART {
                    scan.skipped.push(Skipped {
                        path: logical,
                        reason: format!("more than {MAX_FILES_PER_PART} files in {prefix}"),
                    });
                    continue;
                }
                add_file_with_metadata(scan, &logical, &path, &target)?;
            }
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "tree_tests.rs"]
mod tests;
