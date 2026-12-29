//! Profiles: `profiles/<generation>/` with `bin/` (a symlink farm into the
//! store), `pkgs/<name>` (one link per package root), `packages.json`, the
//! manifest, its signature and its SHA-256. Links are relative, so a store
//! root can move.

use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::error::{Error, IoContext, Result};
use crate::fsx;

/// One package in a profile.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub name: String,
    pub version: String,
    pub sha256: String,
}

/// What a profile records besides its links.
pub struct ProfileInput<'a> {
    pub generation: u64,
    pub entries: &'a [Entry],
    pub manifest: &'a [u8],
    pub signature: &'a [u8],
    /// Lowercase hex SHA-256 of `manifest`.
    pub manifest_sha256: &'a str,
}

pub fn profile_dir(profiles: &Path, generation: u64) -> PathBuf {
    profiles.join(generation.to_string())
}

/// Generations present under `profiles`, ascending.
pub fn generations(profiles: &Path) -> Vec<u64> {
    let mut out: Vec<u64> = fs::read_dir(profiles)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            // Skip non-directories via d_type before parsing or statting packages.json.
            if e.file_type().is_ok_and(|ft| !ft.is_dir()) {
                return None;
            }
            let generation: u64 = e.file_name().to_str()?.parse().ok()?;
            e.path().join("packages.json").is_file().then_some(generation)
        })
        .collect();
    out.sort_unstable();
    out
}

/// The generation `current` points at (`profiles/<g>`), if any.
pub fn current_generation(current: &Path) -> Option<u64> {
    let target = fs::read_link(current).ok()?;
    let mut parts = target.components();
    match (parts.next(), parts.next(), parts.next()) {
        (Some(a), Some(b), None) if a.as_os_str() == "profiles" => {
            b.as_os_str().to_str()?.parse().ok()
        }
        _ => None,
    }
}

pub fn read_entries(profile: &Path) -> Result<Vec<Entry>> {
    let path = profile.join("packages.json");
    let bytes = fs::read(&path).ctx(path.display())?;
    serde_json::from_slice(&bytes).map_err(|e| Error::internal(format!("{}: {e}", path.display())))
}

/// Builds the profile unless it exists with the same manifest. Returns
/// whether it was built. A profile with this generation but other manifest
/// bytes is refused (CI never signs two manifests with one sequence).
pub fn build(store: &Path, profiles: &Path, input: &ProfileInput<'_>) -> Result<bool> {
    let dir = profile_dir(profiles, input.generation);
    if fsx::exists_no_follow(&dir) {
        let recorded = fs::read_to_string(dir.join("manifest.sha256")).unwrap_or_default();
        if recorded.trim() == input.manifest_sha256 {
            return Ok(false);
        }
        return Err(Error::verification(format!(
            "profile {} exists with a different manifest; refusing",
            input.generation
        )));
    }
    fsx::ensure_dir(profiles, 0o755)?;
    let staging = fsx::temp_sibling(&dir, "staging");
    let result = fill(store, &staging, input).and_then(|()| {
        fs::rename(&staging, &dir).ctx(dir.display())?;
        crate::sys::fsync_dir(profiles).ctx(profiles.display())
    });
    if result.is_err() {
        let _ = fsx::remove_tree(&staging);
    }
    result.map(|()| true)
}

fn fill(store: &Path, staging: &Path, input: &ProfileInput<'_>) -> Result<()> {
    // Keep staging private (0o700) while populating so no other local account
    // can plant entries even under a permissive umask; widen to 0o755 only
    // after every link and metadata file is in place.
    create_dir_mode(staging, 0o700)?;
    let bin = staging.join("bin");
    let pkgs = staging.join("pkgs");
    create_dir_mode(&bin, 0o755)?;
    create_dir_mode(&pkgs, 0o755)?;
    // From profiles/<g>/bin and profiles/<g>/pkgs, the store is ../../../store.
    let up = Path::new("../../../store");
    for entry in input.entries {
        let package = store.join(&entry.sha256);
        let pkg_up = up.join(&entry.sha256);
        link(&pkg_up, &pkgs.join(&entry.name))?;
        let package_bin = package.join("bin");
        let Ok(files) = fs::read_dir(&package_bin) else { continue };
        let mut names: Vec<_> = files.flatten().map(|f| f.file_name()).collect();
        names.sort();
        let pkg_up_bin = pkg_up.join("bin");
        for name in names {
            let at = bin.join(&name);
            link_exclusive(&pkg_up_bin.join(&name), &at, &name)?;
        }
    }
    crate::sys::fsync_dir(&bin).ctx(bin.display())?;
    crate::sys::fsync_dir(&pkgs).ctx(pkgs.display())?;
    let json =
        serde_json::to_vec_pretty(input.entries).map_err(|e| Error::internal(e.to_string()))?;
    fsx::write_new_file(&staging.join("packages.json"), &json, 0o644)?;
    fsx::write_new_file(&staging.join("manifest.json"), input.manifest, 0o644)?;
    fsx::write_new_file(&staging.join("manifest.json.sig"), input.signature, 0o644)?;
    let sha = format!("{}\n", input.manifest_sha256);
    fsx::write_new_file(&staging.join("manifest.sha256"), sha.as_bytes(), 0o644)?;
    fsx::set_mode(staging, 0o755).ctx(staging.display())?;
    crate::sys::fsync_dir(staging).ctx(staging.display())
}

fn create_dir_mode(path: &Path, mode: u32) -> Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt as _;
        builder.mode(mode);
    }
    builder.create(path).ctx(path.display())?;
    fsx::set_mode(path, mode).ctx(path.display())
}

fn link(target: &Path, at: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(target, at).ctx(at.display())
    }
    #[cfg(not(unix))]
    {
        let _ = target;
        Err(Error::internal(format!("{}: profiles need a Unix platform", at.display())))
    }
}

fn link_exclusive(target: &Path, at: &Path, name: &std::ffi::OsStr) -> Result<()> {
    #[cfg(unix)]
    {
        match std::os::unix::fs::symlink(target, at) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Err(Error::rejected(
                format!("two packages provide bin/{}; refusing", name.to_string_lossy()),
            )),
            Err(e) => Err(Error::io(at.display(), e)),
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (target, name);
        Err(Error::internal(format!("{}: profiles need a Unix platform", at.display())))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_rejects_duplicate_bin_and_generations_skips_non_dirs() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = dir.path().join("store");
        let profiles = dir.path().join("profiles");
        fs::create_dir_all(store.join("aa/bin")).expect("pkg a");
        fs::create_dir_all(store.join("bb/bin")).expect("pkg b");
        fs::write(store.join("aa/bin/cmux"), b"a").expect("bin a");
        fs::write(store.join("bb/bin/cmux"), b"b").expect("bin b");

        let dup_entries = [
            Entry { name: "a".into(), version: "1".into(), sha256: "aa".into() },
            Entry { name: "b".into(), version: "1".into(), sha256: "bb".into() },
        ];
        let input = ProfileInput {
            generation: 1,
            entries: &dup_entries,
            manifest: b"{}",
            signature: "sig".as_bytes(),
            manifest_sha256: "11",
        };
        #[cfg(unix)]
        {
            let err = build(&store, &profiles, &input).expect_err("duplicate bin must fail");
            assert!(err.to_string().contains("two packages provide bin/cmux"), "got: {err}");
        }

        // Single package builds cleanly; unrelated regular file & incomplete dir are ignored.
        let ok_entries = [Entry { name: "a".into(), version: "1".into(), sha256: "aa".into() }];
        let ok_input = ProfileInput {
            generation: 7,
            entries: &ok_entries,
            manifest: b"{}",
            signature: "sig".as_bytes(),
            manifest_sha256: "77",
        };
        #[cfg(unix)]
        {
            assert!(build(&store, &profiles, &ok_input).expect("build gen 7"));
            assert!(!build(&store, &profiles, &ok_input).expect("idempotent gen 7"));
            fs::write(profiles.join("99"), b"not a dir").expect("file named 99");
            fs::create_dir_all(profiles.join("42")).expect("incomplete gen 42");
            let gen7 = profile_dir(&profiles, 7);
            assert_eq!(fsx::mode_of(&fs::symlink_metadata(&gen7).expect("gen7 meta")), 0o755);
            assert_eq!(
                fsx::mode_of(&fs::symlink_metadata(gen7.join("bin")).expect("bin meta")),
                0o755
            );
            assert_eq!(
                fsx::mode_of(&fs::symlink_metadata(gen7.join("pkgs")).expect("pkgs meta")),
                0o755
            );
            assert_eq!(generations(&profiles), vec![7]);
        }
    }
}
