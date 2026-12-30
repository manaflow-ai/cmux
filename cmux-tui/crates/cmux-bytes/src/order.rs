//! The order a folder's files fill in the background: what an agent reads
//! first goes first. The manifest always leads; faulted reads jump the queue
//! ([`crate::lanes`]); this orders the rest.

/// A file the fill will send.
#[derive(Clone, Debug)]
pub struct Entry {
    pub path: String,
    pub size: u64,
    /// Seconds since the file was last modified, when known.
    pub age_secs: Option<u64>,
}

#[inline(always)]
fn is_cold_segment(seg: &[u8], prev_is_dot_git: bool) -> bool {
    matches!(
        seg,
        b"node_modules" | b"target" | b"dist" | b"build" | b"vendor" | b".next" | b"DerivedData"
    ) || (prev_is_dot_git && seg == b"objects")
}

/// Lower is hotter.
pub fn heat(e: &Entry) -> u32 {
    const SLASH_MASK: u64 = 0x2f2f_2f2f_2f2f_2f2f;
    const LO_01: u64 = 0x0101_0101_0101_0101;
    const HI_80: u64 = 0x8080_8080_8080_8080;

    let p = e.path.as_str();
    let bytes = p.as_bytes();
    let mut depth = 0u32;
    let mut seg_start = 0usize;
    let mut cold_dir = false;
    let mut prev_is_dot_git = false;

    let (chunks, rem) = bytes.as_chunks::<8>();
    let mut base = 0usize;
    for chunk in chunks {
        let w = u64::from_le_bytes(*chunk) ^ SLASH_MASK;
        let mut hit = w.wrapping_sub(LO_01) & !w & HI_80;
        while hit != 0 {
            let lane = usize::try_from(hit.trailing_zeros() >> 3).unwrap_or(0);
            let i = base.wrapping_add(lane);
            depth = depth.saturating_add(1);
            if !cold_dir {
                let seg = bytes.get(seg_start..i).unwrap_or_default();
                if is_cold_segment(seg, prev_is_dot_git) {
                    cold_dir = true;
                }
                prev_is_dot_git = seg == b".git";
            }
            seg_start = i.wrapping_add(1);
            hit &= hit.wrapping_sub(1);
        }
        base = base.wrapping_add(8);
    }
    for (off, &b) in rem.iter().enumerate() {
        if b == b'/' {
            let i = base.wrapping_add(off);
            depth = depth.saturating_add(1);
            if !cold_dir {
                let seg = bytes.get(seg_start..i).unwrap_or_default();
                if is_cold_segment(seg, prev_is_dot_git) {
                    cold_dir = true;
                }
                prev_is_dot_git = seg == b".git";
            }
            seg_start = i.wrapping_add(1);
        }
    }

    let name = p.get(seg_start..).unwrap_or(p);
    // What an agent opens on its first turn: the instructions, the manifests, the readme.
    if matches!(
        name,
        "AGENTS.md"
            | "CLAUDE.md"
            | "README.md"
            | "package.json"
            | "Cargo.toml"
            | "pyproject.toml"
            | "go.mod"
            | "Makefile"
            | "tsconfig.json"
            | ".gitignore"
            | "Package.swift"
    ) {
        return depth.min(3);
    }

    let mut h = 10u32.saturating_add(depth.saturating_mul(2));
    if cold_dir {
        h = h.saturating_add(1000);
    }
    match e.age_secs {
        Some(a) if a < 3600 => h = h.saturating_sub(8),
        Some(a) if a < 86_400 * 7 => h = h.saturating_sub(4),
        _ => {}
    }
    // Big files later: a 200 MB asset should not hold up a thousand source files.
    h.saturating_add(
        64u32.saturating_sub(e.size.max(1).leading_zeros()).saturating_sub(14).saturating_mul(5),
    )
}

/// `entries` sorted hottest first, path as the tie-break so the order is stable.
pub fn fill_order(entries: &mut [Entry]) {
    if entries.len() <= 1 {
        return;
    }
    let mut perm: Vec<usize> = {
        let mut keyed: Vec<(u32, &str, usize)> =
            entries.iter().enumerate().map(|(i, e)| (heat(e), e.path.as_str(), i)).collect();
        keyed.sort_unstable_by(|a, b| {
            a.0.cmp(&b.0).then_with(|| a.1.cmp(b.1)).then_with(|| a.2.cmp(&b.2))
        });
        keyed.into_iter().map(|(_, _, i)| i).collect()
    };
    // Apply the target permutation in place via O(n) cycle chasing without cloning `Entry`.
    for i in 0..perm.len() {
        let mut cur = i;
        while let Some(&next) = perm.get(cur) {
            if next == cur {
                break;
            }
            if let Some(slot) = perm.get_mut(cur) {
                *slot = cur;
            }
            if next == i {
                break;
            }
            entries.swap(cur, next);
            cur = next;
        }
    }
}

#[cfg(test)]
#[path = "order_tests.rs"]
mod tests;
