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
        let mut children = HashMap::<u32, Vec<u32>>::with_capacity(ppids.len() / 4);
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

    /// Build directly from parsed `/proc/<pid>/stat` entries without an intermediate ppid map.
    #[cfg(target_os = "linux")]
    pub(crate) fn from_stats(stats: &HashMap<u32, ProcStat>) -> Self {
        let mut children = HashMap::<u32, Vec<u32>>::with_capacity(stats.len() / 4);
        for (&pid, stat) in stats {
            if pid != stat.ppid {
                children.entry(stat.ppid).or_default().push(pid);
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

#[cfg(target_os = "linux")]
pub(crate) fn parse_u64_ascii(bytes: &[u8]) -> Option<u64> {
    if bytes.is_empty() {
        return None;
    }
    let mut acc = 0u64;
    for &b in bytes {
        let digit = b.checked_sub(b'0')?;
        if digit > 9 {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add(u64::from(digit))?;
    }
    Some(acc)
}

#[cfg(target_os = "linux")]
pub(crate) fn parse_u32_ascii(bytes: &[u8]) -> Option<u32> {
    u32::try_from(parse_u64_ascii(bytes)?).ok()
}

/// Parse `/proc/<pid>/stat`. The command name is in parentheses and may hold
/// spaces and parentheses itself, so the fields start after the last `)`.
pub fn parse_proc_stat(stat: &str) -> Option<ProcStat> {
    let open = stat.find('(')?;
    let close = stat.rfind(')')?;
    let name = stat.get(open.checked_add(1)?..close)?.to_string();
    // After the name: state(3) ppid(4) ... utime(14) stime(15) ...
    // starttime(22), so ppid is index 1, utime/stime are 11 and 12 and
    // starttime is 19 of the remaining fields.
    let mut fields = stat.get(close.checked_add(1)?..)?.split_whitespace();
    let ppid = fields.nth(1)?.parse().ok()?;
    let utime: u64 = fields.nth(9)?.parse().ok()?;
    let stime: u64 = fields.next()?.parse().ok()?;
    let start_ticks = fields.nth(6)?.parse().ok()?;
    Some(ProcStat { ppid, name, cpu_ticks: utime.saturating_add(stime), start_ticks })
}

/// Parse raw `/proc/<pid>/stat` bytes directly without allocating an intermediate line `String`.
/// Non-UTF-8 bytes in a kernel-truncated 15-byte `comm` become U+FFFD, matching [`stat_line`].
#[cfg(target_os = "linux")]
pub(crate) fn parse_proc_stat_bytes(stat: &[u8]) -> Option<ProcStat> {
    let open = stat.iter().position(|&b| b == b'(')?;
    let close = stat.iter().rposition(|&b| b == b')')?;
    let name_bytes = stat.get(open + 1..close)?;
    let rest = stat.get(close + 1..)?;
    let (ppid, utime, stime, start_ticks) = if rest.is_ascii() {
        let mut fields = rest.split(u8::is_ascii_whitespace).filter(|f| !f.is_empty());
        let ppid = parse_u32_ascii(fields.nth(1)?)?;
        let utime = parse_u64_ascii(fields.nth(9)?)?;
        let stime = parse_u64_ascii(fields.next()?)?;
        let start_ticks = parse_u64_ascii(fields.nth(6)?)?;
        (ppid, utime, stime, start_ticks)
    } else {
        let rest_str = String::from_utf8_lossy(rest);
        let mut fields = rest_str.split_whitespace();
        let ppid = fields.nth(1)?.parse().ok()?;
        let utime: u64 = fields.nth(9)?.parse().ok()?;
        let stime: u64 = fields.next()?.parse().ok()?;
        let start_ticks = fields.nth(6)?.parse().ok()?;
        (ppid, utime, stime, start_ticks)
    };
    let name = String::from_utf8_lossy(name_bytes).into_owned();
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
    use std::io::Read;
    let mut file = std::fs::File::open(path)?;
    // `/proc/<pid>/stat` is a virtual file (`st_size == 0`) of ~200-350 bytes; reading into a
    // 512-byte stack buffer skips `fstat` and the 32->64->128->256->512 resize reads of `fs::read`.
    let mut buf = [0u8; 512];
    let mut len = 0usize;
    while let Some(slot) = buf.get_mut(len..) {
        if slot.is_empty() {
            break;
        }
        match file.read(slot) {
            Ok(0) => {
                let bytes = buf.get(..len).unwrap_or(&[]);
                return Ok(String::from_utf8_lossy(bytes).into_owned());
            }
            Ok(n) => len = len.saturating_add(n),
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        }
    }
    let mut full = Vec::with_capacity(1024);
    full.extend_from_slice(&buf);
    file.read_to_end(&mut full)?;
    Ok(String::from_utf8_lossy(&full).into_owned())
}

/// Resident pages from `/proc/<pid>/statm` (the second field).
#[cfg(feature = "full")]
pub fn parse_statm_resident_pages(statm: &str) -> Option<u64> {
    statm.split_whitespace().nth(1)?.parse().ok()
}

/// Resident pages from raw `/proc/<pid>/statm` bytes without UTF-8 validation or allocation.
#[cfg(all(target_os = "linux", feature = "full"))]
pub(crate) fn parse_statm_resident_pages_bytes(statm: &[u8]) -> Option<u64> {
    let field = statm.split(u8::is_ascii_whitespace).filter(|f| !f.is_empty()).nth(1)?;
    parse_u64_ascii(field)
}

/// The basename of an executable path.
#[cfg(feature = "full")]
pub fn executable_basename(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}
