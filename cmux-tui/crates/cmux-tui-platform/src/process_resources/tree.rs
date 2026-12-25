//! Pure process-tree walk, parent-index, and `/proc/<pid>/stat` parsing helpers.

#[cfg(feature = "full")]
use std::collections::{HashMap, HashSet, VecDeque};

/// Largest number of processes reported for one terminal. A larger tree is
/// cut in breadth-first order and reported as truncated.
#[cfg(feature = "full")]
pub const MAX_PROCESSES_PER_TERMINAL: usize = 512;

/// One process of a walked tree and the parent it was reached from.
#[cfg(feature = "full")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TreeNode {
    pub pid: u32,
    /// The walk parent. `None` for the root, whose parent is outside the tree.
    pub parent: Option<u32>,
}

/// A process tree in breadth-first order, root first, each pid once.
#[cfg(feature = "full")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessTree {
    pub nodes: Vec<TreeNode>,
    /// The tree had more processes than the cap.
    pub truncated: bool,
}

/// Walk the tree under `root` breadth-first. Each pid appears at most once,
/// so a pid cycle or a reused pid that shows up again ends that branch. At
/// most `cap` processes are returned; `truncated` is set when a further
/// process was found.
#[cfg(feature = "full")]
pub fn walk_tree(
    root: u32,
    cap: usize,
    mut children_of: impl FnMut(u32) -> Vec<u32>,
) -> ProcessTree {
    if cap == 0 {
        return ProcessTree { nodes: Vec::new(), truncated: true };
    }
    let mut nodes = vec![TreeNode { pid: root, parent: None }];
    let mut visited = HashSet::from([root]);
    let mut queue = VecDeque::from([root]);
    while let Some(pid) = queue.pop_front() {
        for child in children_of(pid) {
            if !visited.insert(child) {
                continue;
            }
            if nodes.len() == cap {
                return ProcessTree { nodes, truncated: true };
            }
            nodes.push(TreeNode { pid: child, parent: Some(pid) });
            queue.push_back(child);
        }
    }
    ProcessTree { nodes, truncated: false }
}

/// Children of every process, built from a pid to ppid map. Children are in
/// ascending pid order so a walk is deterministic.
#[cfg(feature = "full")]
#[derive(Debug, Default)]
pub struct ChildIndex {
    children: HashMap<u32, Vec<u32>>,
}

#[cfg(feature = "full")]
impl ChildIndex {
    pub fn from_ppid_map(ppids: &HashMap<u32, u32>) -> Self {
        let mut children = HashMap::<u32, Vec<u32>>::new();
        for (&pid, &ppid) in ppids {
            if pid != ppid {
                children.entry(ppid).or_default().push(pid);
            }
        }
        for list in children.values_mut() {
            list.sort_unstable();
        }
        Self { children }
    }

    pub fn children(&self, pid: u32) -> Vec<u32> {
        self.children.get(&pid).cloned().unwrap_or_default()
    }
}

/// One line of `/proc/<pid>/stat`, reduced to the fields this module uses.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcStat {
    pub ppid: u32,
    pub name: String,
    /// utime + stime in clock ticks.
    pub cpu_ticks: u64,
    /// starttime: when the process started, in clock ticks since the boot.
    pub start_ticks: u64,
}

/// Parse `/proc/<pid>/stat`. The command name is in parentheses and may hold
/// spaces and parentheses itself, so the fields start after the last `)`.
pub fn parse_proc_stat(stat: &str) -> Option<ProcStat> {
    let open = stat.find('(')?;
    let close = stat.rfind(')')?;
    let name = stat.get(open + 1..close)?.to_string();
    // After the name: state(3) ppid(4) ... utime(14) stime(15) ...
    // starttime(22), so ppid is index 1, utime/stime are 11 and 12 and
    // starttime is 19 of the remaining fields.
    let fields: Vec<&str> = stat.get(close + 1..)?.split_whitespace().collect();
    let ppid = fields.get(1)?.parse().ok()?;
    let utime: u64 = fields.get(11)?.parse().ok()?;
    let stime: u64 = fields.get(12)?.parse().ok()?;
    let start_ticks = fields.get(19)?.parse().ok()?;
    Some(ProcStat { ppid, name, cpu_ticks: utime.saturating_add(stime), start_ticks })
}

/// The stat line of a process, from its file `path` (`/proc/<pid>/stat`).
///
/// The line is read as bytes. The system keeps 15 bytes of a program's name
/// and can cut it inside a character, so the line is not always UTF-8. Each
/// field after the name is ASCII, and the name's bytes that are no character
/// become U+FFFD here. A reader of the line finds the fields after the last
/// `)`.
pub fn stat_line(path: impl AsRef<std::path::Path>) -> std::io::Result<String> {
    let stat = std::fs::read(path)?;
    Ok(String::from_utf8_lossy(&stat).into_owned())
}

/// Resident pages from `/proc/<pid>/statm` (the second field).
#[cfg(feature = "full")]
pub fn parse_statm_resident_pages(statm: &str) -> Option<u64> {
    statm.split_whitespace().nth(1)?.parse().ok()
}

/// The basename of an executable path.
#[cfg(feature = "full")]
pub fn executable_basename(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}
