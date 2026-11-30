//! `acpmux gh-content -- ARGS`: which content write `gh ARGS` is (`github_content::content_kind`),
//! printed (`pr-create`, `receipt`, `merge`, `status`, `comment`, `census`), or nothing when it is
//! not one; exit 0 either way, so a failure of acpmux itself is never read as "not a write". With `--empty-out FILE` (gh's stdout from a write that
//! exited 0): `empty: <why>` on stdout when it made nothing, or no output when it made something
//! or that cannot be told (`github_content::empty_write`); exit 0 either way (no process exit:
//! the crash ratchet).
//!
//! The PATH shim's (leo-workspace `tools/gh-quota-shim`, `GH_SHIM_HELPERS_VIA_ACPMUX=1`) stand-in
//! for `gh_quota.py content-kind` and the check of `gh_quota.py content-empty`: no daemon, no
//! state, no interpreter. Any other exit (a usage error is 2) or other output means "ask gh_quota.py".

use anyhow::Result;

#[derive(clap::Args, Debug)]
pub struct GhContentArgs {
    /// gh's stdout from the write, which exited 0: is it empty?
    #[arg(long, value_name = "FILE")]
    pub empty_out: Option<std::path::PathBuf>,
    /// gh's words, after `--` (`acpmux gh-content -- pr comment 12 --body-file note.md`).
    #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
    pub args: Vec<String>,
}

/// Exits 0 unless clap refuses the words; what it found is on stdout, as the module doc says.
pub fn run(args: GhContentArgs) -> Result<()> {
    match &args.empty_out {
        None => {
            if let Some(kind) = crate::github_content::content_kind(&args.args, None) {
                println!("{kind}");
            }
            Ok(())
        }
        Some(file) => {
            // As gh_quota.py content-empty: an output that cannot be read is not judged empty.
            let Ok(bytes) = std::fs::read(file) else { return Ok(()) };
            let out = String::from_utf8_lossy(&bytes);
            let why = crate::github_content::empty_write(&args.args, &out, None);
            if let Some(why) = why {
                println!("empty: {why}");
            }
            Ok(())
        }
    }
}
