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

/// Lower is hotter.
pub fn heat(e: &Entry) -> u32 {
    let p = e.path.as_str();
    let bytes = p.as_bytes();
    let mut depth = 0u32;
    let mut seg_start = 0usize;
    let mut cold_dir = false;
    let mut prev_is_dot_git = false;

    for (i, &b) in bytes.iter().enumerate() {
        if b == b'/' {
            depth += 1;
            if !cold_dir {
                let seg = bytes.get(seg_start..i).unwrap_or_default();
                if matches!(
                    seg,
                    b"node_modules"
                        | b"target"
                        | b"dist"
                        | b"build"
                        | b"vendor"
                        | b".next"
                        | b"DerivedData"
                ) || (prev_is_dot_git && seg == b"objects")
                {
                    cold_dir = true;
                }
                prev_is_dot_git = seg == b".git";
            }
            seg_start = i + 1;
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

    let mut h = 10 + depth * 2;
    if cold_dir {
        h += 1000;
    }
    match e.age_secs {
        Some(a) if a < 3600 => h = h.saturating_sub(8),
        Some(a) if a < 86_400 * 7 => h = h.saturating_sub(4),
        _ => {}
    }
    // Big files later: a 200 MB asset should not hold up a thousand source files.
    h + (64 - e.size.max(1).leading_zeros()).saturating_sub(14) * 5
}

/// `entries` sorted hottest first, path as the tie-break so the order is stable.
pub fn fill_order(entries: &mut [Entry]) {
    if entries.len() <= 1 {
        return;
    }
    let mut order: Vec<(u32, usize)> =
        entries.iter().enumerate().map(|(i, e)| (heat(e), i)).collect();
    order.sort_unstable_by(|(ha, ia), (hb, ib)| {
        ha.cmp(hb)
            .then_with(|| {
                let pa = entries.get(*ia).map_or("", |e| e.path.as_str());
                let pb = entries.get(*ib).map_or("", |e| e.path.as_str());
                pa.cmp(pb)
            })
            .then_with(|| ia.cmp(ib))
    });
    // Apply the target permutation in place via O(n) cycle chasing without cloning `Entry`.
    for i in 0..order.len() {
        let mut cur = i;
        while let Some(&(_, next)) = order.get(cur) {
            if next == cur {
                break;
            }
            if let Some(slot) = order.get_mut(cur) {
                slot.1 = cur;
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
