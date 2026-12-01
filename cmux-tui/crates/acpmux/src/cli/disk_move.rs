//! `acpmux disk-move --mount M --new N`: swap a live volume for a new filesystem without stopping
//! what uses it (`cmux_move`): every mount on it (FUSE checkouts, wt-overlays) is carried to the
//! new filesystem, the old one is detached lazily, the new one moved into place. `--copy` first
//! makes the new filesystem hold what the volume holds (a reflink or copy pass, then a delta just
//! before the swap). A dry run (`--dry-run`) prints the plan and changes nothing. Every run prints
//! a receipt (`--json`: one object): bytes, seconds, pause. Run as root.

use std::path::PathBuf;
use std::time::Instant;

use anyhow::{Result, anyhow};
use clap::Args;
use cmux_move::copy::{CopyStats, sync_tree};
use cmux_move::plan::{SwapRequest, plan};
use cmux_move::receipt::Receipt;
use cmux_move::swap::Outcome;

use crate::cli::output::print_json;

#[derive(Args, Debug, PartialEq, Eq)]
pub struct DiskMoveArgs {
    /// The live volume, e.g. /mnt/lane-data.
    #[arg(long)]
    pub mount: PathBuf,
    /// Where the new filesystem is mounted, staged under a private mount outside the volume.
    #[arg(long)]
    pub new: PathBuf,
    /// The source the live volume must have (e.g. /dev/loop0), a guard against the wrong disk.
    #[arg(long)]
    pub expect_source: Option<String>,
    /// Only carry mounts whose fstype starts with this (repeatable, e.g. fuse, overlay). Default: any.
    #[arg(long = "allow-fstype")]
    pub allow_fstypes: Vec<String>,
    /// Make a carried mount's missing mount point on the new filesystem (else refuse).
    #[arg(long)]
    pub create_mountpoints: bool,
    /// Refuse an overlay whose upper/work/lower dir is on the old volume, instead of carrying it
    /// pinned (it keeps working; the old volume stays alive until it unmounts).
    #[arg(long)]
    pub refuse_pinned: bool,
    /// Copy the volume onto the new filesystem first (reflink where it can), then a delta right
    /// before the swap.
    #[arg(long)]
    pub copy: bool,
    /// Print the plan; change nothing.
    #[arg(long)]
    pub dry_run: bool,
}

pub fn run(args: DiskMoveArgs, json_out: bool) -> Result<()> {
    let t0 = Instant::now();
    let req = SwapRequest {
        mount: args.mount,
        new: args.new,
        expect_source: args.expect_source,
        allow_fstypes: args.allow_fstypes,
        create_mountpoints: args.create_mountpoints,
        refuse_pinned: args.refuse_pinned,
    };
    let is_dir = |p: &std::path::Path| p.is_dir();
    let table = || {
        cmux_move::mountinfo::read_self().map_err(|e| anyhow!("reading /proc/self/mountinfo: {e}"))
    };
    let mut p = plan(&table()?, &req, &is_dir);
    let (mut copy, mut delta) = (CopyStats::default(), CopyStats::default());
    let outcome = if args.dry_run || !p.ok() {
        Outcome::default()
    } else {
        if args.copy {
            copy = sync_tree(&req.mount, &req.new, &p.copy_skip)?;
            delta = sync_tree(&req.mount, &req.new, &p.copy_skip)?;
            // The copy made the mount points; read the table and the new filesystem again.
            p = plan(&table()?, &req, &is_dir);
        }
        swap(&p)?
    };
    let receipt = Receipt::new(&p, args.dry_run, copy, delta, &outcome, t0.elapsed().as_secs_f64());
    if json_out {
        print_json(&serde_json::to_value(&receipt)?);
    } else {
        say(&receipt);
    }
    if receipt.ok {
        Ok(())
    } else {
        Err(anyhow!(
            "disk-move: {}",
            receipt.error.clone().unwrap_or_else(|| receipt.refusals.join("; "))
        ))
    }
}

#[cfg(target_os = "linux")]
fn swap(p: &cmux_move::Plan) -> Result<Outcome> {
    Ok(cmux_move::swap::apply(p, &mut cmux_move::swap::Linux))
}

#[cfg(not(target_os = "linux"))]
fn swap(_: &cmux_move::Plan) -> Result<Outcome> {
    Err(anyhow!("disk-move: the live mount swap is Linux only"))
}

fn say(r: &Receipt) {
    let verb = if r.dry_run { "would carry" } else { "carried" };
    let n = if r.dry_run { r.mounts_planned } else { r.mounts_carried };
    println!(
        "{} ({}) -> {} ({}): {verb} {n} mounts (+{} nested riding), {} pinned to the old volume, {} stacked under",
        r.mount.display(),
        r.old_source,
        r.new.display(),
        r.new_source,
        r.mounts_riding,
        r.pinned_old_fs_mounts,
        r.stacked_under
    );
    if !r.dry_run {
        println!(
            "copied {} B, cloned {} B; pause {:.2} ms; {:.2} s total{}",
            r.bytes_copied,
            r.bytes_cloned,
            r.pause_ms,
            r.seconds_total,
            if r.rolled_back { "; ROLLED BACK" } else { "" }
        );
    }
    for x in &r.refusals {
        println!("refused: {x}");
    }
    if let Some(e) = &r.error {
        println!("error: {e}");
    }
}
