//! The RFD 0166 replay harness (rows U2, W1, B1): given the trees of consecutive published
//! artifacts, oldest first, print what `cas/1` moves against today's whole-archive download.
//!
//! `cas-replay [--behind K]... [--archive-bytes N]... DIR...` hashes each DIR into a manifest and,
//! for every pair K trees apart (K defaults to 1; U2's row is `--behind 20`) and for the oldest
//! against the newest, prints one JSON line:
//! `{from, to, full, want_raw, want_wire, ranges, range_bytes, ms}`. `full` is the archive a
//! client downloads today (its `--archive-bytes`, in DIR order, else the tree's size), `want_wire`
//! the compressed chunk files a client holding `from` lacks, and `range_bytes` what Range GETs
//! on one pack of the newest tree read for them (wants coalesced under [`pack::GAP`]). No
//! network: every number comes from the trees on disk.

use cmux_cas::manifest::Manifest;
use cmux_cas::{Id, Result, pack, plan, store};
use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::path::PathBuf;
use std::time::Instant;

fn main() -> Result<()> {
    let mut dirs = Vec::new();
    let mut full = Vec::new();
    let mut behind = Vec::new();
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        if a == "--behind" {
            behind.push(args.next().ok_or("--behind needs a number")?.parse::<usize>()?);
        } else if a == "--archive-bytes" {
            full.push(args.next().ok_or("--archive-bytes needs a number")?.parse::<u64>()?);
        } else {
            dirs.push(PathBuf::from(a));
        }
    }
    if dirs.len() < 2 {
        return Err("usage: cas-replay [--behind K]... [--archive-bytes N]... DIR DIR...".into());
    }
    let mut wire: HashMap<Id, u64> = HashMap::new();
    let mut ms = Vec::new();
    for dir in &dirs {
        let t = Instant::now();
        let m = Manifest::of_dir(dir, |id, bytes| {
            if let Entry::Vacant(e) = wire.entry(id) {
                e.insert(store::encode(bytes, store::LEVEL)?.len() as u64);
            }
            Ok(())
        })?;
        ms.push((m, t.elapsed().as_millis()));
    }
    let row = |from: usize, to: usize| -> Result<()> {
        let (next, t) = ms.get(to).ok_or("missing destination manifest")?;
        let (previous, _) = ms.get(from).ok_or("missing source manifest")?;
        let from_dir = dirs.get(from).ok_or("missing source directory")?;
        let to_dir = dirs.get(to).ok_or("missing destination directory")?;
        let want = plan::want_after(next, &[previous]);
        let want_raw: u64 = want.iter().map(|c| u64::from(c.len)).sum();
        let want_wire = want.iter().try_fold(0u64, |total, c| -> Result<u64> {
            Ok(total.saturating_add(*wire.get(&c.id).ok_or("missing wanted chunk size")?))
        })?;
        // One pack of the newest tree's chunks, in manifest order, as the floor would publish it.
        let mut placed = 0u64;
        let mut idx = pack::Index { pack: Some(next.id()?), entries: Vec::new() };
        for c in next.distinct_chunks() {
            let len = *wire.get(&c.id).ok_or("missing packed chunk size")?;
            idx.entries.push(pack::Entry { id: c.id, offset: placed, len: u32::try_from(len)? });
            placed = placed.saturating_add(len);
        }
        let (ranges, missing) = pack::ranges(&[idx], &want, pack::GAP);
        if !missing.is_empty() {
            return Err("pack is missing wanted chunks".into());
        }
        let range_bytes: u64 = ranges.iter().map(pack::Range::len).sum();
        let full = full.get(to).copied().unwrap_or_else(|| next.size());
        println!(
            "{}",
            serde_json::json!({
                "behind": to.saturating_sub(from), "from": from_dir, "to": to_dir, "full": full, "tree": next.size(),
                "want_raw": want_raw, "want_wire": want_wire, "ranges": ranges.len(),
                "range_bytes": range_bytes, "pct_of_full": (range_bytes as f64) * 100.0 / (full as f64),
                "ms": t,
            })
        );
        Ok(())
    };
    if behind.is_empty() {
        behind.push(1);
    }
    for &k in &behind {
        for i in k.max(1)..dirs.len() {
            row(i.saturating_sub(k.max(1)), i)?;
        }
    }
    if let Some(last) = dirs.len().checked_sub(1)
        && dirs.len() > 2
        && !behind.contains(&last)
    {
        row(0, last)?;
    }
    Ok(())
}
