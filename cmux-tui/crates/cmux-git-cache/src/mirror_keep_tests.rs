use std::path::Path;

use super::{Consolidate, Mirrors, has_persistent_keep, pack_sizes};

fn sh_git(dir: &Path, args: &[&str]) -> String {
    let out = std::process::Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_COUNT", "2")
        .env("GIT_CONFIG_KEY_0", "maintenance.auto")
        .env("GIT_CONFIG_VALUE_0", "false")
        .env("GIT_CONFIG_KEY_1", "gc.auto")
        .env("GIT_CONFIG_VALUE_1", "0")
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

fn packs(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir.join("objects/pack"))
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|n| n.ends_with(".pack"))
        .collect();
    names.sort();
    names
}

#[test]
fn persistent_keep_detection_ignores_fetch_pack_locks() {
    let dir = tempfile::tempdir().unwrap();
    let pack = dir.path().join("objects/pack");
    std::fs::create_dir_all(&pack).unwrap();
    assert!(!has_persistent_keep(dir.path()));

    // A transient `git fetch` lock is not a persistent operator `.keep`.
    let fetch_keep = pack.join("pack-fetch.keep");
    std::fs::write(&fetch_keep, b"fetch-pack 12345 on host-1\n").unwrap();
    assert!(!has_persistent_keep(dir.path()));

    // An empty `.keep` or a custom-reason `.keep` counts as persistent.
    let op_keep = pack.join("pack-base.keep");
    std::fs::write(&op_keep, b"shared-base-alternate\n").unwrap();
    assert!(has_persistent_keep(dir.path()));

    std::fs::write(&op_keep, b"").unwrap();
    assert!(has_persistent_keep(dir.path()));

    std::fs::write(&op_keep, b"receive-pack 1 on host-1\n").unwrap();
    assert!(has_persistent_keep(dir.path()));

    std::fs::write(&op_keep, b"fetch-pack custom operator note\n").unwrap();
    assert!(has_persistent_keep(dir.path()));

    std::fs::remove_file(&op_keep).unwrap();
    assert!(!has_persistent_keep(dir.path()));
}

#[tokio::test]
async fn full_consolidation_downgrades_to_geometric_when_persistent_keep_is_present() {
    let up = tempfile::tempdir().unwrap();
    sh_git(up.path(), &["init", "-q", "-b", "main"]);
    // Build an incompressible base blob so any duplication into a second pack is obvious.
    let mut state: u64 = 0x9e37_79b9_7f4a_7c15;
    let base_blob: Vec<u8> = (0..65_536)
        .map(|_| {
            state = state.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
            (state >> 32) as u8
        })
        .collect();
    std::fs::write(up.path().join("base.bin"), &base_blob).unwrap();
    sh_git(up.path(), &["add", "base.bin"]);
    sh_git(up.path(), &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"]);
    let base_blob_oid = sh_git(up.path(), &["rev-parse", "HEAD:base.bin"]);

    let mirror = tempfile::tempdir().unwrap();
    sh_git(mirror.path(), &["init", "-q", "--bare"]);
    let url = format!("file://{}", up.path().display());
    sh_git(
        mirror.path(),
        &["-c", "fetch.unpackLimit=1", "fetch", "-q", &url, "+refs/heads/*:refs/heads/*"],
    );

    let initial_packs = packs(mirror.path());
    assert_eq!(initial_packs.len(), 1);
    let base_pack_name = initial_packs[0].clone();
    let pack_dir = mirror.path().join("objects/pack");
    let base_pack_path = pack_dir.join(&base_pack_name);
    let base_keep_path = base_pack_path.with_extension("keep");
    let base_pack_size = std::fs::metadata(&base_pack_path).unwrap().len();
    std::fs::write(&base_keep_path, b"shared-base-alternate\n").unwrap();
    assert!(has_persistent_keep(mirror.path()));

    // Fetch three small incremental commits, each creating an unkept pack beside the kept base.
    for i in 0..3 {
        let name = format!("inc-{i}.txt");
        std::fs::write(up.path().join(&name), format!("increment-{i}\n")).unwrap();
        sh_git(up.path(), &["add", &name]);
        sh_git(
            up.path(),
            &[
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@t",
                "commit",
                "-q",
                "-m",
                &format!("inc {i}"),
            ],
        );
        sh_git(
            mirror.path(),
            &["-c", "fetch.unpackLimit=1", "fetch", "-q", &url, "+refs/heads/*:refs/heads/*"],
        );
    }
    assert_eq!(packs(mirror.path()).len(), 4, "1 kept base pack + 3 incremental packs");
    assert_eq!(pack_sizes(mirror.path()).len(), 3);

    // Request Full consolidation with bitmaps enabled: must downgrade to Geometric.
    Mirrors::consolidate(mirror.path(), Consolidate::Full, &crate::quiet::Host::SERVER).await;

    // (a) The persistent `.keep` pack is preserved untouched.
    assert!(base_pack_path.exists(), "kept base pack must stay");
    assert!(base_keep_path.exists(), "persistent .keep file must stay");

    // (b) The incremental packs are consolidated cleanly with no bitmap written.
    let after_packs = packs(mirror.path());
    assert_eq!(
        after_packs.len(),
        2,
        "expected kept base pack + 1 consolidated increment pack, got {after_packs:?}"
    );
    assert_eq!(pack_sizes(mirror.path()).len(), 1);
    let bitmaps = std::fs::read_dir(&pack_dir)
        .unwrap()
        .flatten()
        .filter(|e| e.path().extension().is_some_and(|x| x == "bitmap"))
        .count();
    assert_eq!(bitmaps, 0, "downgraded geometric repack must not write a bitmap");
    assert_eq!(sh_git(mirror.path(), &["rev-list", "--count", "main"]), "4");
    sh_git(mirror.path(), &["fsck", "--no-progress"]);

    // (c) None of the kept base pack's objects were duplicated into the new incremental pack.
    let inc_pack_name = after_packs.iter().find(|n| **n != base_pack_name).unwrap();
    let inc_pack_path = pack_dir.join(inc_pack_name);
    let inc_pack_size = std::fs::metadata(&inc_pack_path).unwrap().len();
    assert!(
        inc_pack_size < base_pack_size / 2,
        "incremental pack ({inc_pack_size} B) should not duplicate kept base pack ({base_pack_size} B)"
    );
    let inc_idx_path = inc_pack_path.with_extension("idx");
    let listing = sh_git(mirror.path(), &["verify-pack", "-v", inc_idx_path.to_str().unwrap()]);
    assert!(
        !listing.contains(&base_blob_oid),
        "kept base blob {base_blob_oid} must not be duplicated into {inc_pack_name}"
    );
}
