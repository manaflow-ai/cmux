//! `git.files.search`: the files under a folder of a repository whose path
//! matches a query, best first, for @ mentions and the files palette.
//!
//! Candidates are the files git knows in the folder: tracked files that are
//! still in the working tree, and untracked files that no ignore rule hides.
//! git gives the names. The daemon itself looks if a name is there, through
//! real folders of the work tree only: a path that it cannot reach so is no
//! candidate (a path below a link, below a folder that cannot be opened, or
//! with too many folders above it).
//! The query matches as a case-insensitive subsequence of the path; the score
//! prefers matches in the file name, at word starts and in runs, and shorter
//! paths. `root` is the repository's top level, as in every git op; result
//! paths are relative to `search_root`, the folder searched, so an agent
//! working in that folder can use them as they are.

use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use super::run::run_git;
use super::work_tree_entry::{Kind, Tree};
use super::{MAX_SMALL_OUTPUT_BYTES, Repository, git_failed, parse};
use crate::git_ops::GitOpError;
use cmux_json::JsonSet as _;

const OPERATION: &str = "git.files.search";
/// The candidate listing stops here; a cut listing marks the reply truncated.
const MAX_LISTING_BYTES: usize = 32 * 1024 * 1024;
/// Longer paths are listed but never ranked: a quick-open never needs them,
/// and the scorer's table grows with the path.
const MAX_RANKED_PATH_CHARS: usize = 1024;
/// Score-table cells one search may fill: about a second of work. Past it
/// the remaining candidates go unranked and the reply is marked truncated.
const MAX_SCORED_CELLS: usize = 64 * 1024 * 1024;
pub const DEFAULT_LIMIT: usize = 50;
pub const MAX_LIMIT: usize = 200;

pub fn search(
    repository: &Repository,
    directory: &Path,
    fields: &serde_json::Map<String, Value>,
) -> Result<Value, GitOpError> {
    let query: Vec<char> = fields
        .get("query")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .chars()
        .filter(|character| !character.is_whitespace())
        .collect();
    let limit = fields
        .get("limit")
        .and_then(Value::as_u64)
        .map_or(DEFAULT_LIMIT, |limit| usize::try_from(limit).unwrap_or(MAX_LIMIT))
        .clamp(1, MAX_LIMIT);
    let below = folder(repository, directory, OPERATION)?;
    let mut reply = json!({
        "root": repository.root.to_string_lossy(),
        "search_root": spelled(repository, &below),
        "results": [],
        "truncated": false,
        "total_matches": 0,
    });
    if query.is_empty() {
        return Ok(reply);
    }
    // The repository's cached listing: one `ls-files` answers every query.
    let listed = super::read_cache::listed(repository, directory, &below, OPERATION)?;
    let mut cut = listed.truncated();
    let mut scorer = Scorer::new(&query, MAX_SCORED_CELLS);
    let mut ranked = Vec::new();
    // Only a match is looked at: a keystroke's looks grow with its matches,
    // not with every path in the folder (`files_stress_tests`).
    let mut reached = Folders::of(repository, &below);
    for path in listed.iter() {
        match scorer.score(path) {
            Scored::Match(score, matches) => {
                if reached.kind(path).is_some() {
                    ranked.push(Ranked { path, score, matches });
                }
            }
            Scored::NoMatch => {}
            Scored::OutOfBudget => {
                // The rest are unranked; say the results are partial.
                cut = true;
                break;
            }
        }
    }
    let total = ranked.len();
    ranked.sort_by(|left, right| {
        right
            .score
            .cmp(&left.score)
            .then_with(|| left.path.len().cmp(&right.path.len()))
            .then_with(|| left.path.cmp(right.path))
    });
    // A submodule is listed as one path, but it is a folder: never a result.
    // Each candidate was reached through real folders. This second look asks
    // the same: a path below a folder that became a link after the look at
    // the candidates, or that cannot be reached now, is never a result.
    let mut folders = Folders::of(repository, &below);
    let results: Vec<Value> = ranked
        .iter()
        .filter(|entry| folders.file(entry.path))
        .take(limit)
        .map(|entry| {
            json!({"path": entry.path, "matches": utf16_offsets(entry.path, &entry.matches)})
        })
        .collect();
    reply.set("results", Value::Array(results));
    reply.set("truncated", json!(cut || total > limit));
    reply.set("total_matches", json!(u32::try_from(total).unwrap_or(u32::MAX)));
    Ok(reply)
}

struct Ranked<'a> {
    path: &'a str,
    score: i32,
    /// Character indexes into `path`.
    matches: Vec<usize>,
}

/// The searched folder, as a path from the work tree's top folder: git's
/// prefix for `directory`, so a symlinked path reads as git sees it. The top
/// folder itself is the empty path. The path has git's own bytes: a name
/// that is not UTF-8 stays the name that is on the disk.
pub fn folder(
    repository: &Repository,
    directory: &Path,
    operation: &'static str,
) -> Result<PathBuf, GitOpError> {
    let output = run_git(
        directory,
        &repository.overrides,
        &["rev-parse", "--show-prefix"],
        MAX_SMALL_OUTPUT_BYTES,
    )
    .map_err(|failure| git_failed(operation, &failure))?;
    // git ends the prefix with one `/` and its line with one line break. A
    // folder's name can end with a line break too: no more is taken off.
    let prefix = output.stdout.as_slice();
    let prefix = prefix.strip_suffix(b"\n").unwrap_or(prefix);
    let prefix = prefix.strip_suffix(b"/").unwrap_or(prefix);
    Ok(path_of(prefix))
}

#[cfg(unix)]
fn path_of(bytes: &[u8]) -> PathBuf {
    use std::os::unix::ffi::OsStrExt as _;
    PathBuf::from(std::ffi::OsStr::from_bytes(bytes))
}

/// A system that is not Unix has no path of bytes, and git gives UTF-8
/// there. Other bytes give a name that is not on the disk, and a path below
/// a name that is not there is no candidate.
#[cfg(not(unix))]
fn path_of(bytes: &[u8]) -> PathBuf {
    PathBuf::from(String::from_utf8_lossy(bytes).into_owned())
}

/// `below`, the result of [`folder`], in the repository's own spelling, for
/// a reply.
pub fn spelled(repository: &Repository, below: &Path) -> String {
    let folder = if below.as_os_str().is_empty() {
        repository.root.clone()
    } else {
        repository.root.join(below)
    };
    folder.to_string_lossy().into_owned()
}

/// Looks at the paths that git lists under a folder of the work tree. Each
/// look goes through real folders only: each folder above a path is opened
/// through its parent, from the work tree's top folder, and a link is never
/// followed ([`super::work_tree_entry`]). The listed folder is one of these
/// folders, and so is each folder between it and the top folder.
pub struct Folders {
    /// `None` when the work tree's top folder did not open: no look.
    tree: Option<Tree>,
    /// The listed folder, from the work tree's top folder.
    below: PathBuf,
}

impl Folders {
    /// For the paths that git lists under `below`, the result of [`folder`].
    pub fn of(repository: &Repository, below: &Path) -> Self {
        Self { tree: Tree::open(&repository.root), below: below.to_path_buf() }
    }

    /// What `path`, relative to the listed folder, is in the work tree.
    /// `None` when nothing has its name, and when the daemon cannot reach
    /// the name through real folders: a folder above it is a link, is not
    /// there or cannot be opened, the path has too many folders, or there
    /// is no look at all. A path with no kind is no candidate and no result.
    pub fn kind(&mut self, path: &str) -> Option<Kind> {
        #[cfg(test)]
        LOOKS.with(|looks| looks.set(looks.get().saturating_add(1)));
        let tree = self.tree.as_mut()?;
        if self.below.as_os_str().is_empty() {
            tree.entry(Path::new(path)).ok()?.kind()
        } else {
            tree.entry(&self.below.join(path)).ok()?.kind()
        }
    }

    /// True when `path`, relative to the listed folder, can be a search
    /// result: the daemon reaches it, and it is no real folder.
    fn file(&mut self, path: &str) -> bool {
        self.kind(path).is_some_and(|kind| kind != Kind::Folder)
    }
}

#[cfg(test)]
thread_local! {
    /// Looks ([`Folders::kind`]) made on this thread: the stress tests count
    /// work with it (`files_stress_tests`).
    pub static LOOKS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// The paths git lists under `directory`, relative to it, sorted and with no
/// repeat, and whether the listing was cut.
///
/// git gives the names: the paths of its index and the untracked names. It
/// is not asked if a tracked path is still there, because git looks at a
/// path by its name and so through a link. The daemon looks itself
/// ([`Folders::kind`]): a candidate is a listed path that it reaches through
/// real folders and that has a name on the disk. That look is the caller's,
/// made only for the paths it needs (a match, a child), so its cost is what
/// the reply shows, not every path below `directory`.
pub fn listed(
    repository: &Repository,
    directory: &Path,
    operation: &'static str,
) -> Result<(Vec<String>, bool), GitOpError> {
    // Run in the folder itself, so paths are relative to it and only files
    // under it are listed.
    #[cfg(any(test, feature = "test-support"))]
    super::read_probe::ran(super::read_probe::Read::Listing, &repository.root);
    let mut listing =
        vec!["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "."];
    // In the home folder itself, the home folder's repository lists what it
    // tracks only: its untracked files are every file the person has
    // (`cmux_git::home`). A folder below it lists the files below that folder.
    if !repository.lists_untracked() && is_top(repository, directory) {
        listing.retain(|argument| !matches!(*argument, "--others" | "--exclude-standard"));
    }
    let listed = run_git(directory, &repository.overrides, &listing, MAX_LISTING_BYTES)
        .map_err(|failure| git_failed(operation, &failure))?;
    let mut bytes = listed.stdout;
    if listed.truncated {
        // The last path may be cut mid-name.
        let end = bytes.iter().rposition(|byte| *byte == 0).map_or(0, |end| end.saturating_add(1));
        bytes.truncate(end);
    }
    let mut files = parse::file_list(&bytes);
    // Sorted, the paths of one folder follow each other: the look opens each
    // folder one time.
    files.sort_unstable();
    files.dedup();
    files.retain(|path| !path.contains('\u{FFFD}'));
    Ok((files, listed.truncated))
}

/// Whether `directory` is the repository's top folder, as spelled or with its
/// symlinks resolved (git names the top folder resolved).
fn is_top(repository: &Repository, directory: &Path) -> bool {
    directory == repository.root
        || std::fs::canonicalize(directory).is_ok_and(|resolved| resolved == repository.root)
}

/// What scoring one path found.
pub enum Scored {
    /// The score and the matched character indexes, ascending.
    Match(i32, Vec<usize>),
    NoMatch,
    /// The search's work budget is spent; this path was not scored.
    OutOfBudget,
}

/// Scores paths against one query, reusing its tables across paths and
/// stopping when a whole search has filled its budget of table cells.
pub struct Scorer {
    wanted: Vec<char>,
    /// Lowercase ASCII bytes when every query character is ASCII (the common case).
    wanted_ascii: Option<Vec<u8>>,
    original: Vec<char>,
    lower: Vec<char>,
    lower_ascii: Vec<u8>,
    bonuses: Vec<i32>,
    /// Row-major `wanted.len()` x columns: the best score of query[..=i]
    /// with query[i] at path[j].
    scores: Vec<i32>,
    /// Where query[i - 1] sat on that best alignment.
    from: Vec<usize>,
    cells_left: usize,
}

const MATCH: i32 = 16;
const BOUNDARY: i32 = 8;
const AFTER_SLASH: i32 = 10;
const CONSECUTIVE: i32 = 8;
const IN_NAME: i32 = 6;
const GAP_START: i32 = 3;
const GAP_EXTEND: i32 = 1;
const NONE: i32 = i32::MIN / 2;

impl Scorer {
    pub fn new(query: &[char], budget: usize) -> Self {
        let wanted: Vec<char> = query.iter().map(|character| fold(*character)).collect();
        let wanted_ascii = if query.iter().all(char::is_ascii) {
            Some(
                query
                    .iter()
                    .map(|c| u8::try_from(u32::from(*c)).unwrap_or(0).to_ascii_lowercase())
                    .collect(),
            )
        } else {
            None
        };
        Self {
            wanted,
            wanted_ascii,
            original: Vec::new(),
            lower: Vec::new(),
            lower_ascii: Vec::new(),
            bonuses: Vec::new(),
            scores: Vec::new(),
            from: Vec::new(),
            cells_left: budget,
        }
    }

    /// The best alignment of the query in `path`, or `NoMatch` when `path`
    /// does not contain every query character in order (case-insensitively).
    pub fn score(&mut self, path: &str) -> Scored {
        if self.wanted_ascii.is_some() && path.is_ascii() {
            return self.score_ascii(path.as_bytes());
        }
        self.score_unicode(path)
    }

    fn score_ascii(&mut self, bytes: &[u8]) -> Scored {
        let Some(wanted) = self.wanted_ascii.as_deref() else {
            return Scored::NoMatch;
        };
        let rows = wanted.len();
        let columns = bytes.len();
        if rows == 0 || columns > MAX_RANKED_PATH_CHARS || rows > columns {
            return Scored::NoMatch;
        }
        // Cheap zero-allocation byte rejection with early exit.
        let mut next = 0usize;
        let Some(mut cur_w) = wanted.first().copied() else {
            return Scored::NoMatch;
        };
        for &b in bytes {
            if b.to_ascii_lowercase() == cur_w {
                next = next.saturating_add(1);
                if next == rows {
                    break;
                }
                if let Some(&w) = wanted.get(next) {
                    cur_w = w;
                }
            }
        }
        if next < rows {
            return Scored::NoMatch;
        }
        let cells = rows.saturating_mul(columns);
        if cells > self.cells_left {
            return Scored::OutOfBudget;
        }
        self.cells_left = self.cells_left.saturating_sub(cells);

        let name_start =
            bytes.iter().rposition(|&b| b == b'/').map_or(0, |at| at.saturating_add(1));
        self.lower_ascii.clear();
        self.bonuses.clear();
        self.lower_ascii.reserve(columns);
        self.bonuses.reserve(columns);
        let mut prev_byte: Option<u8> = None;
        for (j, &b) in bytes.iter().enumerate() {
            self.lower_ascii.push(b.to_ascii_lowercase());
            let mut bonus = MATCH;
            if j >= name_start {
                bonus = bonus.saturating_add(IN_NAME);
            }
            let boundary = match prev_byte {
                None | Some(b'/') => AFTER_SLASH,
                Some(b'_' | b'-' | b'.' | b' ') => BOUNDARY,
                Some(before) if before.is_ascii_lowercase() && b.is_ascii_uppercase() => BOUNDARY,
                Some(before) if !before.is_ascii_alphanumeric() => BOUNDARY,
                _ => 0,
            };
            self.bonuses.push(bonus.saturating_add(boundary));
            prev_byte = Some(b);
        }

        if self.scores.len() < cells {
            self.scores.resize(cells, NONE);
        }
        if self.from.len() < cells {
            self.from.resize(cells, usize::MAX);
        }

        let lower = &self.lower_ascii;
        let bonuses = &self.bonuses;
        let scores = &mut self.scores;
        let from = &mut self.from;

        if let (Some(first_w), Some(row0)) = (wanted.first().copied(), scores.get_mut(..columns)) {
            for ((&ch, &b), slot) in lower.iter().zip(bonuses.iter()).zip(row0.iter_mut()) {
                *slot = if ch == first_w { b } else { NONE };
            }
        }
        for i in 1..rows {
            let Some(&w_i) = wanted.get(i) else { break };
            let split_at = i.saturating_mul(columns);
            let Some((prev_all, rest_scores)) = scores.split_at_mut_checked(split_at) else {
                break;
            };
            let Some(prev_row) = prev_all.get(split_at.saturating_sub(columns)..) else { break };
            let Some(cur_row) = rest_scores.get_mut(..columns) else { break };
            let Some(cur_from) = from.get_mut(split_at..split_at.saturating_add(columns)) else {
                break;
            };
            if let Some(first_slot) = cur_row.first_mut() {
                *first_slot = NONE;
            }
            let mut gap_best = NONE;
            let mut gap_from = usize::MAX;
            let mut prev_j2 = NONE;
            let mut prev_j1 = prev_row.first().copied().unwrap_or(NONE);
            let mut j = 1usize;
            for ((((&ch, &b), &prev_cur), cur_slot), from_slot) in lower
                .get(1..)
                .unwrap_or_default()
                .iter()
                .zip(bonuses.get(1..).unwrap_or_default().iter())
                .zip(prev_row.get(1..).unwrap_or_default().iter())
                .zip(cur_row.get_mut(1..).unwrap_or_default().iter_mut())
                .zip(cur_from.get_mut(1..).unwrap_or_default().iter_mut())
            {
                if prev_j2 > NONE {
                    let opened = prev_j2.saturating_sub(GAP_START);
                    let extended = gap_best.saturating_sub(GAP_EXTEND);
                    if opened >= extended {
                        gap_best = opened;
                        gap_from = j.saturating_sub(2);
                    } else {
                        gap_best = extended;
                    }
                } else if gap_best > NONE {
                    gap_best = gap_best.saturating_sub(GAP_EXTEND);
                }
                if ch == w_i {
                    let run =
                        if prev_j1 > NONE { prev_j1.saturating_add(CONSECUTIVE) } else { NONE };
                    let (best, previous) = if run >= gap_best {
                        (run, j.saturating_sub(1))
                    } else {
                        (gap_best, gap_from)
                    };
                    if best > NONE {
                        *cur_slot = best.saturating_add(b);
                        *from_slot = previous;
                    } else {
                        *cur_slot = NONE;
                    }
                } else {
                    *cur_slot = NONE;
                }
                prev_j2 = prev_j1;
                prev_j1 = prev_cur;
                j = j.saturating_add(1);
            }
        }
        Self::extract_result(rows, columns, scores, from)
    }

    fn score_unicode(&mut self, path: &str) -> Scored {
        let rows = self.wanted.len();
        self.original.clear();
        self.original.extend(path.chars());
        let columns = self.original.len();
        if rows == 0 || columns > MAX_RANKED_PATH_CHARS || rows > columns {
            return Scored::NoMatch;
        }
        self.lower.clear();
        self.lower.extend(self.original.iter().map(|character| fold(*character)));
        // Cheap rejection before the table, with early exit.
        let mut next = 0usize;
        for &character in &self.lower {
            if self.wanted.get(next) == Some(&character) {
                next = next.saturating_add(1);
                if next == rows {
                    break;
                }
            }
        }
        if next < rows {
            return Scored::NoMatch;
        }
        let cells = rows.saturating_mul(columns);
        if cells > self.cells_left {
            return Scored::OutOfBudget;
        }
        self.cells_left = self.cells_left.saturating_sub(cells);

        let name_start = self
            .original
            .iter()
            .rposition(|character| *character == '/')
            .map_or(0, |at| at.saturating_add(1));
        self.bonuses.clear();
        self.bonuses.reserve(columns);
        for j in 0..columns {
            let cur = self.original.get(j).copied().unwrap_or('\0');
            let mut bonus = MATCH;
            if j >= name_start {
                bonus = bonus.saturating_add(IN_NAME);
            }
            let boundary =
                match j.checked_sub(1).and_then(|before| self.original.get(before).copied()) {
                    None | Some('/') => AFTER_SLASH,
                    Some('_' | '-' | '.' | ' ') => BOUNDARY,
                    Some(before) if before.is_lowercase() && cur.is_uppercase() => BOUNDARY,
                    Some(before) if !before.is_alphanumeric() => BOUNDARY,
                    _ => 0,
                };
            self.bonuses.push(bonus.saturating_add(boundary));
        }

        self.scores.clear();
        self.scores.resize(cells, NONE);
        self.from.clear();
        self.from.resize(cells, usize::MAX);
        let (lower, wanted, bonuses) = (&self.lower, &self.wanted, &self.bonuses);
        let (scores, from) = (&mut self.scores, &mut self.from);

        if let (Some(&first_w), Some(row0)) = (wanted.first(), scores.get_mut(..columns)) {
            for ((&ch, &b), slot) in lower.iter().zip(bonuses.iter()).zip(row0.iter_mut()) {
                if ch == first_w {
                    *slot = b;
                }
            }
        }
        for i in 1..rows {
            let Some(&w_i) = wanted.get(i) else { break };
            let split_at = i.saturating_mul(columns);
            let Some((prev_all, rest_scores)) = scores.split_at_mut_checked(split_at) else {
                break;
            };
            let Some(prev_row) = prev_all.get(split_at.saturating_sub(columns)..) else { break };
            let Some(cur_row) = rest_scores.get_mut(..columns) else { break };
            let Some(cur_from) = from.get_mut(split_at..split_at.saturating_add(columns)) else {
                break;
            };
            let mut gap_best = NONE;
            let mut gap_from = usize::MAX;
            for j in 1..columns {
                if j >= 2 {
                    let prev_gap = prev_row.get(j.saturating_sub(2)).copied().unwrap_or(NONE);
                    if prev_gap > NONE {
                        let opened = prev_gap.saturating_sub(GAP_START);
                        let extended = gap_best.saturating_sub(GAP_EXTEND);
                        if opened >= extended {
                            gap_best = opened;
                            gap_from = j.saturating_sub(2);
                        } else {
                            gap_best = extended;
                        }
                    } else if gap_best > NONE {
                        gap_best = gap_best.saturating_sub(GAP_EXTEND);
                    }
                } else if gap_best > NONE {
                    gap_best = gap_best.saturating_sub(GAP_EXTEND);
                }
                if lower.get(j).copied() != Some(w_i) {
                    continue;
                }
                let diagonal = prev_row.get(j.saturating_sub(1)).copied().unwrap_or(NONE);
                let run = if diagonal > NONE { diagonal.saturating_add(CONSECUTIVE) } else { NONE };
                let (best, previous) =
                    if run >= gap_best { (run, j.saturating_sub(1)) } else { (gap_best, gap_from) };
                if best > NONE {
                    let b = bonuses.get(j).copied().unwrap_or(0);
                    if let Some(slot) = cur_row.get_mut(j) {
                        *slot = best.saturating_add(b);
                    }
                    if let Some(slot) = cur_from.get_mut(j) {
                        *slot = previous;
                    }
                }
            }
        }
        Self::extract_result(rows, columns, scores, from)
    }

    fn extract_result(rows: usize, columns: usize, scores: &[i32], from: &[usize]) -> Scored {
        let last = rows.saturating_sub(1);
        let last_start = last.saturating_mul(columns);
        let Some(last_row) = scores.get(last_start..last_start.saturating_add(columns)) else {
            return Scored::NoMatch;
        };
        let Some((mut column, best)) = last_row
            .iter()
            .copied()
            .enumerate()
            .filter(|(_, score)| *score > NONE)
            .max_by(|left, right| left.1.cmp(&right.1).then_with(|| right.0.cmp(&left.0)))
        else {
            return Scored::NoMatch;
        };
        let mut matches = vec![0usize; rows];
        for i in (0..rows).rev() {
            if let Some(slot) = matches.get_mut(i) {
                *slot = column;
            }
            if i > 0 {
                let idx = i.saturating_mul(columns).saturating_add(column);
                column = from.get(idx).copied().unwrap_or(0);
            }
        }
        Scored::Match(best, matches)
    }
}

fn fold(character: char) -> char {
    character.to_lowercase().next().unwrap_or(character)
}

/// Character indexes as UTF-16 offsets, the way the page indexes a string.
fn utf16_offsets(path: &str, matches: &[usize]) -> Vec<usize> {
    if path.is_ascii() {
        return matches.to_vec();
    }
    let mut offsets = Vec::with_capacity(matches.len());
    let mut wanted = matches.iter().peekable();
    let mut offset = 0usize;
    for (index, character) in path.chars().enumerate() {
        while wanted.peek() == Some(&&index) {
            offsets.push(offset);
            wanted.next();
        }
        offset = offset.saturating_add(character.len_utf16());
    }
    offsets
}

#[cfg(all(test, unix))]
mod tests {
    use std::fs;

    use super::*;

    /// A work tree with the file `below.txt` in the folder `real`, and the
    /// link `dir` to that folder.
    fn tree_with_a_link() -> PathBuf {
        let mut bytes = [0_u8; 6];
        getrandom::fill(&mut bytes).unwrap();
        let hex: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
        let root = std::env::temp_dir().join(format!("cmux-files-second-look-{hex}"));
        fs::create_dir_all(&root).unwrap();
        // The path of a top folder, as git gives it, has real folders only.
        let root = fs::canonicalize(root).unwrap();
        fs::create_dir_all(root.join("real")).unwrap();
        fs::write(root.join("real/below.txt"), "below").unwrap();
        std::os::unix::fs::symlink("real", root.join("dir")).unwrap();
        root
    }

    /// The second look of a search, with no candidate filter before it: the
    /// state of a folder that became a link after the look at the candidates.
    #[test]
    fn the_second_look_of_a_search_gives_no_path_below_a_link() {
        let root = tree_with_a_link();
        let mut folders = Folders { tree: Tree::open(&root), below: PathBuf::new() };
        assert!(folders.tree.is_some(), "the work tree opens");
        assert!(folders.file("real/below.txt"), "a file below a real folder");
        assert!(!folders.file("dir/below.txt"), "a path below a link");
        assert!(folders.file("dir"), "the link itself is a leaf");
        assert!(!folders.file("real"), "a real folder is no file");
        fs::remove_dir_all(root).unwrap();
    }

    /// The second look gives no path that it cannot look at: a folder above
    /// the path is not there, nothing has the path's name, or the work tree
    /// did not open.
    #[test]
    fn the_second_look_of_a_search_gives_no_path_that_it_cannot_reach() {
        let root = tree_with_a_link();
        let mut folders = Folders { tree: Tree::open(&root), below: PathBuf::new() };
        assert!(folders.tree.is_some(), "the work tree opens");
        let below_nothing = folders.file("none/below.txt");
        let no_name = folders.file("real/none.txt");
        let mut no_tree = Folders { tree: None, below: PathBuf::new() };
        let no_work_tree = no_tree.file("real/below.txt");
        fs::remove_dir_all(root).unwrap();
        assert!(!below_nothing, "a path below a folder that is not there");
        assert!(!no_name, "a name that is not there");
        assert!(!no_work_tree, "a work tree that did not open");
    }

    #[test]
    fn ascii_fast_path_matches_unicode_scorer_bit_for_bit() {
        let paths = [
            "a",
            "src/git_ops/files.rs",
            "Packages/CmuxCore/Sources/CamelCaseFile.swift",
            "webviews/src/my-component_v2.test.tsx",
            "a/b/c/foo bar/baz+qux.rs",
            "CMUX_TUI/GIT/DIFF.RS",
            "no-match-here.txt",
        ];
        let queries = ["a", "frs", "ccf", "mcv2", "diff", "gitopsfiles", "zzz", "bq"];
        for q in queries {
            let qchars: Vec<char> = q.chars().collect();
            let mut ascii = Scorer::new(&qchars, 1_000_000);
            let mut unicode = Scorer::new(&qchars, 1_000_000);
            for path in paths {
                let got = ascii.score(path);
                let want = unicode.score_unicode(path);
                match (got, want) {
                    (Scored::Match(s1, m1), Scored::Match(s2, m2)) => {
                        assert_eq!((s1, m1), (s2, m2), "mismatch for q={q:?} path={path:?}");
                    }
                    (Scored::NoMatch, Scored::NoMatch)
                    | (Scored::OutOfBudget, Scored::OutOfBudget) => {}
                    _ => panic!("variant mismatch for q={q:?} path={path:?}"),
                }
            }
        }
        assert_eq!(utf16_offsets("src/main.rs", &[0, 4, 10]), vec![0, 4, 10]);
        assert_eq!(utf16_offsets("🚀/a.rs", &[0, 1, 2]), vec![0, 2, 3]);
    }
}
