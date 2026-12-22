//! Finding a chat's transcript for `usage_stats.rs`: its own folder first, else one shared
//! listing of the harness's home ([`TranscriptIndex`]).

use super::*;

/// The chat's transcript: Claude's under its project folder (else any project
/// folder, for a chat whose cwd moved), Codex's rollout under its creation day
/// (else any day). Its file name ends in `ext`: `.jsonl`, or `.jsonl.zst` once compressed.
///
/// The "else" lookups go through [`TranscriptIndex`], one listing of the harness's home shared by
/// every tracker for [`INDEX_TTL_MS`]. Leo's Mac, 2026-12-08 ("You should help improve these and
/// fix these yourself"): each tracker with no transcript yet stat'ed `<sid>.jsonl`, then
/// `<sid>.jsonl.zst`, in every one of 1,640 project folders every [`LOOK_AGAIN_MS`]; with ~100
/// such trackers that was ~328,000 lstat calls a round and the daemon walking the disk most of
/// the time. The index lists each folder once per round (~1,800 calls) whatever the tracker count.
pub(super) fn locate(source: &Source, ext: &str, now: u64) -> Option<PathBuf> {
    let sid = source.agent_session_id.as_str();
    if sid.is_empty() || sid.contains(['/', '\\']) {
        return None;
    }
    if source.family == "antigravity" {
        return antigravity::locate(source, ext);
    }
    let home = source.home()?;
    match source.family.as_str() {
        "claude" => {
            let projects = home.join("projects");
            let name = format!("{sid}{ext}");
            let direct = projects.join(claude_project_dir(&source.cwd)).join(&name);
            if direct.is_file() {
                return Some(direct);
            }
            TranscriptIndex::lookup(&projects, now, IndexKind::Claude, |index| {
                index.claude.get(name.as_str()).cloned()
            })
            .filter(|p| p.is_file())
        }
        "codex" => {
            let sessions = home.join("sessions");
            let suffix = format!("-{sid}{ext}");
            let day = source.created_at / DAY_MS;
            let near = [day.saturating_sub(1), day, day.saturating_add(1)].map(|d| {
                let (y, m, d) = civil_from_days(d);
                sessions.join(format!("{y:04}")).join(format!("{m:02}")).join(format!("{d:02}"))
            });
            let found = |dir: &Path| {
                std::fs::read_dir(dir).ok()?.flatten().map(|e| e.path()).find(|p| {
                    p.file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|n| n.starts_with("rollout-") && n.ends_with(&suffix))
                })
            };
            near.iter().find_map(|d| found(d)).or_else(|| {
                TranscriptIndex::lookup(&sessions, now, IndexKind::Codex, |index| {
                    // Newest day first: a running chat's rollout is a recent one.
                    index.codex.iter().find(|(n, _)| n.ends_with(&suffix)).map(|(_, p)| p.clone())
                })
                .filter(|p| p.is_file())
            })
        }
        _ => None,
    }
}

/// How long one listing of a harness home answers [`locate`]'s "any folder" lookups. Well under
/// [`LOOK_AGAIN_MS`]: a transcript that appears in another folder is found on the tracker's next
/// look, as before, at most this much later.
pub(super) const INDEX_TTL_MS: u64 = MINUTE_MS;

#[derive(Clone, Copy, PartialEq, Eq)]
enum IndexKind {
    Claude,
    Codex,
}

/// One listing of a harness home, shared by every tracker ([`locate`]).
#[derive(Default)]
struct TranscriptIndex {
    built_at: u64,
    /// Claude: `<sid>.jsonl` / `<sid>.jsonl.zst` file name to its path, from every project folder.
    claude: HashMap<String, PathBuf>,
    /// Codex: every `rollout-*` file name and path, newest day first.
    codex: Vec<(String, PathBuf)>,
}

static TRANSCRIPT_INDEX: std::sync::LazyLock<std::sync::Mutex<HashMap<PathBuf, TranscriptIndex>>> =
    std::sync::LazyLock::new(Default::default);

impl TranscriptIndex {
    /// `find` over `root`'s listing, made again when older than [`INDEX_TTL_MS`] at `now` (or
    /// made at a later `now`, a clock that went back).
    fn lookup<T>(root: &Path, now: u64, kind: IndexKind, find: impl FnOnce(&Self) -> T) -> T {
        let mut all = TRANSCRIPT_INDEX.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let fresh = all
            .get(root)
            .is_some_and(|i| i.built_at <= now && now < i.built_at.saturating_add(INDEX_TTL_MS));
        if !fresh {
            all.insert(root.to_path_buf(), Self::build(root, now, kind));
        }
        find(&all[root])
    }

    /// One `read_dir` per folder, no `stat`: [`locate`] checks the one path it takes.
    fn build(root: &Path, now: u64, kind: IndexKind) -> Self {
        let mut index = Self { built_at: now, ..Self::default() };
        let list = |dir: &Path| -> Vec<std::fs::DirEntry> {
            std::fs::read_dir(dir).map(|d| d.flatten().collect()).unwrap_or_default()
        };
        match kind {
            IndexKind::Claude => {
                for project in list(root) {
                    for entry in list(&project.path()) {
                        let Ok(name) = entry.file_name().into_string() else { continue };
                        if name.ends_with(".jsonl") || name.ends_with(".jsonl.zst") {
                            index.claude.entry(name).or_insert_with(|| entry.path());
                        }
                    }
                }
            }
            IndexKind::Codex => {
                let mut days = Vec::new();
                for y in list(root) {
                    for m in list(&y.path()) {
                        days.extend(list(&m.path()).into_iter().map(|d| d.path()));
                    }
                }
                days.sort_by(|a, b| b.cmp(a));
                for day in days {
                    for entry in list(&day) {
                        let Ok(name) = entry.file_name().into_string() else { continue };
                        if name.starts_with("rollout-") {
                            index.codex.push((name, entry.path()));
                        }
                    }
                }
            }
        }
        index
    }
}

/// Claude Code's project folder name for a cwd: every character other than an
/// ASCII letter or digit becomes `-`.
fn claude_project_dir(cwd: &Path) -> String {
    cwd.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect()
}
