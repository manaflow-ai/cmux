//! Pure process-tree walk, parent-index, and `/proc/<pid>/stat` parsing helpers.

#[cfg(feature = "full")]
use std::collections::{HashMap, HashSet, VecDeque};
#[cfg(feature = "full")]
use std::hash::{BuildHasher, Hasher};

/// Largest number of processes reported for one terminal. A larger tree is
/// cut in breadth-first order and reported as truncated.
#[cfg(feature = "full")]
pub const MAX_PROCESSES_PER_TERMINAL: usize = 512;

/// Fast non-cryptographic hasher tuned for `u32` process IDs in short-lived
/// request-local tables (`ChildIndex`, `Sampler`, `walk_tree`).
#[cfg(feature = "full")]
#[derive(Debug, Default, Clone, Copy)]
pub(crate) struct BuildPidHasher;

#[cfg(feature = "full")]
#[derive(Default)]
pub(crate) struct PidHasher {
    hash: u64,
}

#[cfg(feature = "full")]
impl Hasher for PidHasher {
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut h = self.hash ^ 0xcbf2_9ce4_8422_2325;
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0100_0000_01b3);
        }
        self.hash = h;
    }

    #[inline]
    fn write_u32(&mut self, i: u32) {
        // Fibonacci / SplitMix32 mixing spreads sequential PIDs evenly across hash buckets.
        let x = u64::from(i).wrapping_mul(0x9e37_79b9_7f4a_7c15);
        self.hash = x ^ (x >> 32);
    }

    #[inline]
    fn finish(&self) -> u64 {
        self.hash
    }
}

#[cfg(feature = "full")]
impl BuildHasher for BuildPidHasher {
    type Hasher = PidHasher;

    #[inline]
    fn build_hasher(&self) -> Self::Hasher {
        PidHasher::default()
    }
}

#[cfg(feature = "full")]
pub(crate) type PidMap<V> = HashMap<u32, V, BuildPidHasher>;
#[cfg(feature = "full")]
pub(crate) type PidSet = HashSet<u32, BuildPidHasher>;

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
    let init = cap.min(64);
    let mut nodes = Vec::with_capacity(init);
    nodes.push(TreeNode { pid: root, parent: None });
    let mut visited = PidSet::with_capacity_and_hasher(init, BuildPidHasher);
    visited.insert(root);
    let mut queue = VecDeque::with_capacity(init.min(32));
    queue.push_back(root);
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

/// Zero-clone variant of [`walk_tree`] when the caller can return a borrowed child slice.
#[cfg(all(target_os = "linux", feature = "full"))]
pub(crate) fn walk_tree_slice<'a>(
    root: u32,
    cap: usize,
    mut children_of: impl FnMut(u32) -> &'a [u32],
) -> ProcessTree {
    if cap == 0 {
        return ProcessTree { nodes: Vec::new(), truncated: true };
    }
    let init = cap.min(64);
    let mut nodes = Vec::with_capacity(init);
    nodes.push(TreeNode { pid: root, parent: None });
    let mut visited = PidSet::with_capacity_and_hasher(init, BuildPidHasher);
    visited.insert(root);
    let mut queue = VecDeque::with_capacity(init.min(32));
    queue.push_back(root);
    while let Some(pid) = queue.pop_front() {
        for &child in children_of(pid) {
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
///
/// Stored in compact CSR form (one contiguous `edges` array plus a `ppid -> (start, end)`
/// index) to eliminate per-parent `Vec` allocations during construction and enable
/// zero-clone slice lookups.
#[cfg(feature = "full")]
#[derive(Debug, Default)]
pub struct ChildIndex {
    edges: Vec<u32>,
    spans: PidMap<(u32, u32)>,
}

#[cfg(feature = "full")]
impl ChildIndex {
    fn from_packed(mut packed: Vec<u64>) -> Self {
        if packed.is_empty() {
            return Self::default();
        }
        packed.sort_unstable();
        let mut edges = Vec::with_capacity(packed.len());
        let mut spans =
            PidMap::with_capacity_and_hasher((packed.len() >> 2).saturating_add(1), BuildPidHasher);
        let mut iter = packed.into_iter().peekable();
        while let Some(first) = iter.next() {
            let ppid = u32::try_from(first >> 32).unwrap_or(0);
            let start = u32::try_from(edges.len()).unwrap_or(u32::MAX);
            let [b0, b1, b2, b3, ..] = first.to_le_bytes();
            edges.push(u32::from_le_bytes([b0, b1, b2, b3]));
            while let Some(&next) = iter.peek() {
                if (next >> 32) != u64::from(ppid) {
                    break;
                }
                let [n0, n1, n2, n3, ..] = next.to_le_bytes();
                edges.push(u32::from_le_bytes([n0, n1, n2, n3]));
                let _ = iter.next();
            }
            let end = u32::try_from(edges.len()).unwrap_or(u32::MAX);
            spans.insert(ppid, (start, end));
        }
        Self { edges, spans }
    }

    pub fn from_ppid_map(ppids: &HashMap<u32, u32>) -> Self {
        let mut packed = Vec::with_capacity(ppids.len());
        for (&pid, &ppid) in ppids {
            if pid != ppid {
                packed.push((u64::from(ppid) << 32) | u64::from(pid));
            }
        }
        Self::from_packed(packed)
    }

    /// Build directly from parsed `/proc/<pid>/stat` entries without an intermediate ppid map.
    #[cfg(target_os = "linux")]
    pub(crate) fn from_stats(stats: &PidMap<ProcStat>) -> Self {
        let mut packed = Vec::with_capacity(stats.len());
        for (&pid, stat) in stats {
            if pid != stat.ppid {
                packed.push((u64::from(stat.ppid) << 32) | u64::from(pid));
            }
        }
        Self::from_packed(packed)
    }

    #[inline]
    pub(crate) fn children_slice(&self, pid: u32) -> &[u32] {
        let Some(&(start, end)) = self.spans.get(&pid) else {
            return &[];
        };
        let (Ok(start), Ok(end)) = (usize::try_from(start), usize::try_from(end)) else {
            return &[];
        };
        self.edges.get(start..end).unwrap_or(&[])
    }

    pub fn children(&self, pid: u32) -> Vec<u32> {
        self.children_slice(pid).to_vec()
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

#[inline]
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

#[inline]
pub(crate) fn parse_u32_ascii(bytes: &[u8]) -> Option<u32> {
    u32::try_from(parse_u64_ascii(bytes)?).ok()
}

enum AsciiStatResult {
    Parsed((u32, u64, u64, u64)),
    Invalid,
    NonAscii,
}

/// Single-pass ASCII parser for `/proc/<pid>/stat` fields after the closing `)`:
/// extracts `ppid` (index 1), `utime` (11), `stime` (12), and `start_ticks` (19),
/// stopping immediately once field 19 ends without scanning trailing fields or
/// running a separate `is_ascii()` pre-pass.
#[inline]
fn parse_proc_stat_rest_ascii(rest: &[u8]) -> AsciiStatResult {
    let mut iter = rest.iter();
    let mut field_idx = 0u8;
    let mut ppid = 0u32;
    let mut utime = 0u64;
    let mut stime = 0u64;

    loop {
        let first = loop {
            let Some(&b) = iter.next() else {
                return AsciiStatResult::Invalid;
            };
            if b >= 0x80 {
                return AsciiStatResult::NonAscii;
            }
            if !b.is_ascii_whitespace() {
                break b;
            }
        };

        match field_idx {
            1 | 11 | 12 | 19 => {
                let Some(mut acc) = first.checked_sub(b'0').filter(|&d| d <= 9).map(u64::from)
                else {
                    return AsciiStatResult::Invalid;
                };
                for &b in iter.by_ref() {
                    if b.is_ascii_whitespace() {
                        break;
                    }
                    if b >= 0x80 {
                        return AsciiStatResult::NonAscii;
                    }
                    let Some(d) = b.checked_sub(b'0').filter(|&d| d <= 9) else {
                        return AsciiStatResult::Invalid;
                    };
                    let Some(next) = acc.checked_mul(10).and_then(|v| v.checked_add(u64::from(d)))
                    else {
                        return AsciiStatResult::Invalid;
                    };
                    acc = next;
                }
                match field_idx {
                    1 => {
                        let Ok(val) = u32::try_from(acc) else {
                            return AsciiStatResult::Invalid;
                        };
                        ppid = val;
                    }
                    11 => utime = acc,
                    12 => stime = acc,
                    19 => return AsciiStatResult::Parsed((ppid, utime, stime, acc)),
                    _ => {}
                }
            }
            _ => {
                for &b in iter.by_ref() {
                    if b.is_ascii_whitespace() {
                        break;
                    }
                    if b >= 0x80 {
                        return AsciiStatResult::NonAscii;
                    }
                }
            }
        }
        field_idx = field_idx.saturating_add(1);
    }
}

/// Parse `/proc/<pid>/stat`. The command name is in parentheses and may hold
/// spaces and parentheses itself, so the fields start after the last `)`.
pub fn parse_proc_stat(stat: &str) -> Option<ProcStat> {
    let open = stat.find('(')?;
    let close = stat.rfind(')')?;
    let name = stat.get(open.checked_add(1)?..close)?.to_owned();
    let rest_start = close.checked_add(1)?;
    let rest_str = stat.get(rest_start..)?;
    let (ppid, utime, stime, start_ticks) = match parse_proc_stat_rest_ascii(rest_str.as_bytes()) {
        AsciiStatResult::Parsed(vals) => vals,
        AsciiStatResult::Invalid => return None,
        AsciiStatResult::NonAscii => {
            let mut fields = rest_str.split_whitespace();
            let ppid = fields.nth(1)?.parse().ok()?;
            let utime: u64 = fields.nth(9)?.parse().ok()?;
            let stime: u64 = fields.next()?.parse().ok()?;
            let start_ticks = fields.nth(6)?.parse().ok()?;
            (ppid, utime, stime, start_ticks)
        }
    };
    Some(ProcStat { ppid, name, cpu_ticks: utime.saturating_add(stime), start_ticks })
}

/// Parse raw `/proc/<pid>/stat` bytes directly without allocating an intermediate line `String`.
/// Non-UTF-8 bytes in a kernel-truncated 15-byte `comm` become U+FFFD, matching [`stat_line`].
#[cfg(target_os = "linux")]
pub(crate) fn parse_proc_stat_bytes(stat: &[u8]) -> Option<ProcStat> {
    let open = stat.iter().position(|&b| b == b'(')?;
    let close = stat.iter().rposition(|&b| b == b')')?;
    let name_bytes = stat.get(open.checked_add(1)?..close)?;
    let rest = stat.get(close.checked_add(1)?..)?;
    let (ppid, utime, stime, start_ticks) = match parse_proc_stat_rest_ascii(rest) {
        AsciiStatResult::Parsed(vals) => vals,
        AsciiStatResult::Invalid => return None,
        AsciiStatResult::NonAscii => {
            let rest_str = String::from_utf8_lossy(rest);
            let mut fields = rest_str.split_whitespace();
            let ppid = fields.nth(1)?.parse().ok()?;
            let utime: u64 = fields.nth(9)?.parse().ok()?;
            let stime: u64 = fields.next()?.parse().ok()?;
            let start_ticks = fields.nth(6)?.parse().ok()?;
            (ppid, utime, stime, start_ticks)
        }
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

#[cfg(feature = "full")]
enum AsciiStatmResult {
    Parsed(u64),
    Invalid,
    NonAscii,
}

#[cfg(feature = "full")]
#[inline]
fn parse_statm_resident_pages_ascii(statm: &[u8]) -> AsciiStatmResult {
    let mut iter = statm.iter();
    let mut in_field0 = false;
    for &b in iter.by_ref() {
        if b >= 0x80 {
            return AsciiStatmResult::NonAscii;
        }
        if b.is_ascii_whitespace() {
            if in_field0 {
                break;
            }
        } else {
            in_field0 = true;
        }
    }
    if !in_field0 {
        return AsciiStatmResult::Invalid;
    }
    let first = loop {
        let Some(&b) = iter.next() else {
            return AsciiStatmResult::Invalid;
        };
        if b >= 0x80 {
            return AsciiStatmResult::NonAscii;
        }
        if !b.is_ascii_whitespace() {
            break b;
        }
    };
    let Some(mut acc) = first.checked_sub(b'0').filter(|&d| d <= 9).map(u64::from) else {
        return AsciiStatmResult::Invalid;
    };
    for &b in iter {
        if b.is_ascii_whitespace() {
            break;
        }
        if b >= 0x80 {
            return AsciiStatmResult::NonAscii;
        }
        let Some(d) = b.checked_sub(b'0').filter(|&d| d <= 9) else {
            return AsciiStatmResult::Invalid;
        };
        let Some(next) = acc.checked_mul(10).and_then(|v| v.checked_add(u64::from(d))) else {
            return AsciiStatmResult::Invalid;
        };
        acc = next;
    }
    AsciiStatmResult::Parsed(acc)
}

/// Resident pages from raw `/proc/<pid>/statm` bytes without UTF-8 validation or allocation.
#[cfg(all(target_os = "linux", feature = "full"))]
#[inline]
pub(crate) fn parse_statm_resident_pages_bytes(statm: &[u8]) -> Option<u64> {
    match parse_statm_resident_pages_ascii(statm) {
        AsciiStatmResult::Parsed(pages) => Some(pages),
        AsciiStatmResult::Invalid => None,
        AsciiStatmResult::NonAscii => {
            let text = String::from_utf8_lossy(statm);
            text.split_whitespace().nth(1)?.parse().ok()
        }
    }
}

/// Resident pages from `/proc/<pid>/statm` (the second field).
#[cfg(feature = "full")]
pub fn parse_statm_resident_pages(statm: &str) -> Option<u64> {
    match parse_statm_resident_pages_ascii(statm.as_bytes()) {
        AsciiStatmResult::Parsed(pages) => Some(pages),
        AsciiStatmResult::Invalid => None,
        AsciiStatmResult::NonAscii => statm.split_whitespace().nth(1)?.parse().ok(),
    }
}

/// The basename of an executable path.
#[cfg(feature = "full")]
pub fn executable_basename(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}
