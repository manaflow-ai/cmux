//! `acpmux fork-merge` (hidden; RFD 0168 Building row 7): the three merge-back steps of
//! `placement/fork_merge.rs` run on a checkout directly, no daemon, so a staging run can drive
//! them over ssh on two machines. The daemon's `_acpmux/fork_merge` runs the same steps in a
//! chat's folder and tells the parent chat.
//! - `base --checkout DIR --child ID`: prints the base commit;
//! - `pack --checkout DIR --base OID --parent ID --child ID --out FILE`: writes the bundle and
//!   prints the branch, or prints nothing and writes no file when nothing changed;
//! - `apply --checkout DIR --branch B --bundle FILE`: merges into the files and prints the
//!   result as JSON (`branch`, `files`, `conflicts`, `note`).

use acpmux::placement::fork_merge;
use std::path::PathBuf;

#[derive(clap::Args, Debug)]
pub struct ForkMergeArgs {
    /// base, pack, or apply.
    pub op: String,
    /// The checkout to work in.
    #[arg(long)]
    pub checkout: PathBuf,
    /// The fork's session id (base, pack).
    #[arg(long)]
    pub child: Option<String>,
    /// The parent's session id (pack).
    #[arg(long)]
    pub parent: Option<String>,
    /// The base commit `base` printed (pack).
    #[arg(long)]
    pub base: Option<String>,
    /// The branch `pack` printed (apply).
    #[arg(long)]
    pub branch: Option<String>,
    /// The bundle file to read (apply).
    #[arg(long)]
    pub bundle: Option<PathBuf>,
    /// The bundle file to write (pack).
    #[arg(long)]
    pub out: Option<PathBuf>,
}

fn need<T: Clone>(v: &Option<T>, name: &str) -> anyhow::Result<T> {
    v.clone().ok_or_else(|| anyhow::anyhow!("--{name} is required"))
}

pub fn run(a: &ForkMergeArgs) -> anyhow::Result<()> {
    match a.op.as_str() {
        "base" => {
            let base = fork_merge::take_base(&a.checkout, &need(&a.child, "child")?)
                .map_err(anyhow::Error::msg)?;
            println!("{base}");
        }
        "pack" => {
            let branch =
                fork_merge::branch_name(&need(&a.parent, "parent")?, &need(&a.child, "child")?);
            let out = need(&a.out, "out")?;
            if let Some(bytes) = fork_merge::pack(&a.checkout, &need(&a.base, "base")?, &branch)
                .map_err(anyhow::Error::msg)?
            {
                acpmux::home_fs::write(&out, bytes)?;
                println!("{branch}");
            }
        }
        "apply" => {
            let bundle = std::fs::read(need(&a.bundle, "bundle")?)?;
            let merged = fork_merge::merge_back(&a.checkout, &bundle, &need(&a.branch, "branch")?)
                .map_err(anyhow::Error::msg)?;
            let mut out = serde_json::to_value(&merged)?;
            out["note"] = serde_json::Value::String(fork_merge::note(&merged));
            println!("{out}");
        }
        other => anyhow::bail!("op {other:?} is not one of base, pack, apply"),
    }
    Ok(())
}
