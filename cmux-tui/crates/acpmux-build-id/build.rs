// Stamp acpmux with a build id so peers can tell whether they run the
// same code: <git short hash>[+dirty.<diff fingerprint>] <UTC date>, where the date
// comes from SOURCE_DATE_EPOCH when it is set. acpmux lives inside the
// cmux repository, so git paths are resolved by git and the dirty check is
// limited to the acpmux crate's directory (../acpmux). Without git (a source
// archive) the hash comes from CMUX_GIT_SHORT_SHA and there is no dirty tag.
//
// This script is in its own leaf crate, not in acpmux: a build script that
// reruns makes Cargo recompile every target of its package, and this one
// reruns on every new stamp (CMUX_GIT_SHORT_SHA, SOURCE_DATE_EPOCH) and every
// commit. See src/lib.rs.
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

#[path = "src/git_short_sha.rs"]
mod git_short_sha;
#[path = "src/source_date_epoch.rs"]
mod source_date_epoch;

/// The acpmux crate: every git call runs there, as when this script was
/// acpmux's own.
fn acpmux_dir() -> &'static Path {
    static DIR: OnceLock<PathBuf> = OnceLock::new();
    DIR.get_or_init(|| {
        let manifest = std::env::var_os("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR is unset");
        Path::new(&manifest)
            .parent()
            .expect("acpmux-build-id has no parent directory")
            .join("acpmux")
    })
}

fn git(args: &[&str]) -> Option<String> {
    Command::new("git")
        .current_dir(acpmux_dir())
        .args(args)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
}

fn git_path(path: &str) -> Option<PathBuf> {
    git(&["rev-parse", "--path-format=absolute", "--git-path", path]).map(PathBuf::from)
}

/// What to watch for the branch `reference` (`refs/heads/...`): its loose ref
/// file, or, when the ref is packed and has no loose file, the nearest
/// existing directory under refs/ that the file will be created in, so the
/// first commit on a packed branch (which writes the loose file) still reruns
/// this script.
fn branch_ref_watch_path(reference: &str) -> Option<PathBuf> {
    let loose = git_path(reference)?;
    if loose.exists() {
        return Some(loose);
    }
    let refs = git_path("refs")?;
    loose
        .ancestors()
        .skip(1)
        .take_while(|dir| dir.starts_with(&refs))
        .find(|dir| dir.is_dir())
        .map(Path::to_owned)
}

fn main() {
    // ACPMUX_BUILD_OVERRIDE: a fixed build id for builds that never ship, as
    // cmux-build-identity's CMUX_TUI_BUILD_COMMIT is. The PR compile check
    // (cmux-next-fast-gates.yml) and the clippy seed it reads
    // (cmux-tui-clippy-seed.yml) set it: with git's stamp this script reran on
    // every commit, so every PR rechecked acpmux (~4.5 min, 9 GiB at -j1)
    // and its dependents over a seed where they were fresh (job 141746468213:
    // a change to two leaf crates spent 10.5 min on acpmux). No git call and
    // no git path is tracked then; the commit time is 0 (unknown).
    println!("cargo:rerun-if-env-changed=ACPMUX_BUILD_OVERRIDE");
    match std::env::var("ACPMUX_BUILD_OVERRIDE") {
        Ok(build) if !build.is_empty() => {
            if build.bytes().any(|b| b.is_ascii_control()) {
                panic!("acpmux build: ACPMUX_BUILD_OVERRIDE contains a control character");
            }
            println!("cargo:rustc-env=ACPMUX_BUILD={build}");
            println!("cargo:rustc-env=ACPMUX_COMMIT_TIME=0");
            return;
        }
        Err(std::env::VarError::NotUnicode(raw)) => {
            panic!("acpmux build: ACPMUX_BUILD_OVERRIDE={raw:?} is not valid Unicode")
        }
        _ => {}
    }
    // Git counts only when it tracks this crate, so an archive unpacked inside
    // some other repository does not take that repository's commit.
    let git_hash = git(&["ls-files", "--error-unmatch", "--", "Cargo.toml"])
        .and_then(|_| git(&["rev-parse", "--short=9", "HEAD"]));
    println!("cargo:rerun-if-env-changed=CMUX_GIT_SHORT_SHA");
    let env_hash = match std::env::var("CMUX_GIT_SHORT_SHA") {
        Ok(raw) => match git_short_sha::validate(&raw) {
            Ok(v) => Some(v.to_owned()),
            Err(e) => panic!("acpmux build: {e}"),
        },
        Err(std::env::VarError::NotUnicode(raw)) => {
            panic!("acpmux build: CMUX_GIT_SHORT_SHA={raw:?} is not valid Unicode")
        }
        Err(std::env::VarError::NotPresent) => None,
    };
    let (hash, warning) = git_short_sha::choose(git_hash.as_deref(), env_hash.as_deref());
    if let Some(w) = warning {
        println!("cargo:warning={w}");
    }
    let dirty = git_hash.is_some()
        && git(&["status", "--porcelain", "--untracked-files=no", "--", "."])
            .is_some_and(|s| !s.is_empty());
    // Two dirty trees at one commit differ in their diff; fingerprint it so
    // their build ids differ too.
    let dirty_tag = if dirty {
        let diff = git(&["diff", "--no-ext-diff", "HEAD", "--", "."]).unwrap_or_default();
        let mut fp: u64 = 0xcbf2_9ce4_8422_2325;
        for b in diff.bytes() {
            fp ^= b as u64;
            fp = fp.wrapping_mul(0x0100_0000_01b3);
        }
        format!("+dirty.{:08x}", fp as u32)
    } else {
        String::new()
    };
    // Reproducible builds pin the date with SOURCE_DATE_EPOCH
    // (reproducible-builds.org/specs/source-date-epoch). CI builders can also
    // pass ACPMUX_BUILD_DATE_EPOCH while holding SOURCE_DATE_EPOCH=0 so cc-rs
    // native crates (ring, zstd-sys, rquickjs-sys, libsqlite3-sys) are not
    // invalidated on every commit timestamp change. A malformed value fails
    // the build, as that spec asks, rather than silently embedding wall-clock time.
    println!("cargo:rerun-if-env-changed=ACPMUX_BUILD_DATE_EPOCH");
    println!("cargo:rerun-if-env-changed=SOURCE_DATE_EPOCH");
    let epoch_var = match std::env::var("ACPMUX_BUILD_DATE_EPOCH") {
        Ok(raw) if !raw.is_empty() => Some(("ACPMUX_BUILD_DATE_EPOCH", Ok(raw))),
        Ok(_) => None,
        Err(std::env::VarError::NotUnicode(raw)) => Some(("ACPMUX_BUILD_DATE_EPOCH", Err(raw))),
        Err(std::env::VarError::NotPresent) => None,
    }
    .or_else(|| match std::env::var("SOURCE_DATE_EPOCH") {
        Ok(raw) => Some(("SOURCE_DATE_EPOCH", Ok(raw))),
        Err(std::env::VarError::NotUnicode(raw)) => Some(("SOURCE_DATE_EPOCH", Err(raw))),
        Err(std::env::VarError::NotPresent) => None,
    });
    let (date, env_epoch_secs) = match epoch_var {
        Some((_, Ok(raw))) => match source_date_epoch::parse(&raw) {
            Ok(secs) => (source_date_epoch::utc_date(secs), Some(secs)),
            Err(e) => panic!("acpmux build: {e}"),
        },
        Some((name, Err(raw))) => {
            panic!("acpmux build: {name}={raw:?} is not valid Unicode")
        }
        None => (
            Command::new("date")
                .args(["-u", "+%Y-%m-%d"])
                .output()
                .ok()
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
                .unwrap_or_default(),
            None,
        ),
    };
    println!("cargo:rustc-env=ACPMUX_BUILD={hash}{dirty_tag} {date}");
    // The commit's committer time (Unix seconds), which a host's install
    // script compares so a push never replaces a binary of a newer commit
    // with one of an older one (acpmux `cli/hosts.rs`, `DOWNGRADE_CHECK`):
    // git's, else ACPMUX_BUILD_DATE_EPOCH / SOURCE_DATE_EPOCH, else 0 (unknown).
    // A dirty build keeps its commit's time.
    let commit_time = git_hash
        .as_ref()
        .and_then(|_| git(&["log", "-1", "--format=%ct", "HEAD"]))
        .and_then(|t| t.parse::<u64>().ok())
        .or(env_epoch_secs)
        .unwrap_or(0);
    println!("cargo:rustc-env=ACPMUX_COMMIT_TIME={commit_time}");
    // The commit: HEAD (a checkout, or a commit on a detached HEAD, rewrites
    // it), packed-refs, and the branch ref HEAD names (a commit, amend, reset
    // or rebase on the branch rewrites its loose file). Only files whose bytes
    // are the ref state: a fresh clone of the same commit has the same bytes,
    // so a cache that serves mtimes by content (hq build-fleet/cache-bench)
    // leaves this script fresh. Not logs/HEAD, though every ref move appends
    // to it: its lines carry wall-clock times, so every clone differs, and a
    // target/ restored under a fresh clone relinked acpmux (133 s, not ~1 s).
    // The case it covered, a commit on a branch whose ref is packed (no loose
    // file to watch yet), is covered by `branch_ref_watch_path`; a clone
    // writes its branch loose, so that case never meets a cache. Not
    // .git/index: `git status` and `git diff HEAD` rewrite it on a stat
    // refresh, including the calls in this script and cmux-remote's, so
    // tracking it reran both scripts on an unchanged tree (bin no-op 6.2-6.4 s,
    // 0.22 s without it, measured on a Testbox 2026-10-13). Cost: staging
    // alone (`git add` of a new file, `git rm --cached`) no longer refreshes
    // the dirty tag until the next source change or commit; the binary is the
    // same. Only paths that exist: Cargo reruns a script on every build for a
    // missing path.
    // reftable/tables.list is the ref store of a reftable repository.
    // cmux-build-identity's tests/git_watch_lint.rs keeps every cmux-tui
    // build script off logs/, index, FETCH_HEAD and ORIG_HEAD; its
    // tests/acpmux_build_id_git_watch.rs checks this script's watches.
    for path in ["HEAD", "packed-refs", "reftable/tables.list"] {
        if let Some(p) = git_path(path)
            && p.exists()
        {
            println!("cargo:rerun-if-changed={}", p.display());
        }
    }
    if let Some(reference) = git(&["symbolic-ref", "-q", "HEAD"])
        && let Some(p) = branch_ref_watch_path(&reference)
    {
        println!("cargo:rerun-if-changed={}", p.display());
    }
    // Everything the binary embeds, so the dirty check reruns for each.
    for dir in
        ["src", "docs", "web", "skills", "catalog", "data", "harnesses", "sandbox", "Cargo.toml"]
    {
        println!("cargo:rerun-if-changed={}", acpmux_dir().join(dir).display());
    }
}
