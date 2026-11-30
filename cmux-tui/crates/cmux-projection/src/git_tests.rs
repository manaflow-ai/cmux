use std::process::Command;

use super::*;

fn run(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(args)
        .current_dir(dir)
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8(out.stdout).unwrap()
}

/// A repo with a file, an executable, a link, a crate (so a `target` link) and a name that sorts
/// differently as a folder.
fn repo() -> (tempfile::TempDir, PathBuf, String) {
    let dir = tempfile::tempdir().unwrap();
    let work = dir.path().join("work");
    std::fs::create_dir_all(work.join("crate/src")).unwrap();
    std::fs::create_dir_all(work.join("a")).unwrap();
    std::fs::write(work.join("README.md"), "hello\n").unwrap();
    std::fs::write(work.join("a-b"), "dash\n").unwrap();
    std::fs::write(work.join("a/c"), "slash\n").unwrap();
    std::fs::write(work.join("crate/Cargo.lock"), "# lock\n").unwrap();
    std::fs::write(work.join("crate/src/main.rs"), "fn main() {}\n").unwrap();
    std::fs::write(work.join("run.sh"), "#!/bin/sh\n").unwrap();
    let mut perms = std::fs::metadata(work.join("run.sh")).unwrap().permissions();
    std::os::unix::fs::PermissionsExt::set_mode(&mut perms, 0o755);
    std::fs::set_permissions(work.join("run.sh"), perms).unwrap();
    std::os::unix::fs::symlink("README.md", work.join("link")).unwrap();
    run(&work, &["init", "-q"]);
    // As the lane mirrors have it, so a worktree keeps its own excludes.
    run(&work, &["config", "extensions.worktreeConfig", "true"]);
    run(&work, &["add", "-A"]);
    run(&work, &["commit", "-q", "-m", "one"]);
    let commit = run(&work, &["rev-parse", "HEAD"]).trim().to_owned();
    (dir, work.join(".git"), commit)
}

fn project(git_dir: &Path, commit: &str, book: &mut Book, now_ns: i64) -> Projection {
    let items = ls_tree(git_dir, commit).unwrap();
    let links = link_texts(git_dir, &items).unwrap();
    let layout = Layout {
        commit_ns: 1_000_000_000,
        now_ns,
        gitfile: Some("gitdir: /x\n".into()),
        real_root: Some(Path::new("/real")),
        links: &links,
    };
    Projection::build(commit, &items, book, &layout).unwrap()
}

#[test]
fn ls_tree_lines_parse_into_items() {
    let bytes = b"100644 blob 0123456789012345678901234567890123456789      12\tsrc/a b.rs\0\
160000 commit 1111111111111111111111111111111111111111       -\tvendor/sub\0";
    let items = parse_ls_tree(bytes).unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[0].path, "src/a b.rs");
    assert_eq!(items[0].mode, 0o100_644);
    assert_eq!(items[0].size, 12);
    assert_eq!(items[1].mode, GITLINK);
    assert_eq!(items[1].size, 0);
}

#[test]
fn the_book_keeps_an_mtime_while_the_blob_stays_and_resets_it_when_it_changes() {
    let mut book = Book::default();
    assert_eq!(book.mtime("a", "x", 10), 10);
    assert_eq!(book.mtime("a", "x", 20), 10, "same blob, same mtime");
    assert_eq!(book.mtime("a", "y", 30), 30, "new content is newer than any build");
    assert_eq!(book.mtime("a", "x", 40), 40, "going back to an old blob is new content too");
    book.retain(&BTreeSet::new());
    assert_eq!(book.mtime("a", "y", 50), 50, "a path that left and came back is new");
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("book");
    book.save(&file).unwrap();
    assert_eq!(Book::load(&file), book);
}

#[test]
fn a_commit_projects_with_links_a_gitfile_and_build_output_on_the_real_disk() {
    let (_dir, git_dir, commit) = repo();
    let mut book = Book::default();
    let projection = project(&git_dir, &commit, &mut book, 5_000_000_000);
    let manifest = &projection.manifest;
    let link = manifest.entry(manifest.resolve("link").unwrap()).unwrap();
    assert_eq!(link.kind, Kind::Link);
    assert_eq!(link.link.as_deref(), Some("README.md"));
    let run_sh = manifest.entry(manifest.resolve("run.sh").unwrap()).unwrap();
    assert_eq!(run_sh.mode, 0o755);
    assert_eq!(run_sh.mtime_ns, 5_000_000_000);
    let target = manifest.entry(manifest.resolve("crate/target").unwrap()).unwrap();
    assert_eq!(target.link.as_deref(), Some("/real/crate/target"));
    assert_eq!(projection.real_dirs, ["crate/target"]);
    let gitfile = manifest.resolve(".git").unwrap();
    assert_eq!(projection.sources[gitfile as usize], Source::Bytes(b"gitdir: /x\n".to_vec()));
    let blobs = GitBlobs::new(&git_dir, projection.sources.clone());
    let readme = manifest.resolve("README.md").unwrap();
    assert_eq!(blobs.read(readme, 0, 100).unwrap(), b"hello\n");
    assert_eq!(blobs.read(readme, 2, 2).unwrap(), b"ll");
    assert!(!blobs.cache());
    let paths: Vec<&str> = projection.index.iter().map(|entry| entry.path.as_str()).collect();
    assert_eq!(
        paths,
        ["README.md", "a-b", "a/c", "crate/Cargo.lock", "crate/src/main.rs", "link", "run.sh"]
    );

    // The same commit again: every mtime is the one served before.
    let again = project(&git_dir, &commit, &mut book, 9_000_000_000);
    let second = again.manifest.entry(again.manifest.resolve("run.sh").unwrap()).unwrap();
    assert_eq!(second.mtime_ns, 5_000_000_000);
}

#[test]
fn an_unread_mount_ends_its_git_processes_and_drops_its_recent_blobs() {
    let (_dir, git_dir, commit) = repo();
    let projection = project(&git_dir, &commit, &mut Book::default(), 5_000_000_000);
    let readme = projection.manifest.resolve("README.md").unwrap();
    let blobs = GitBlobs::new(&git_dir, projection.sources);
    assert_eq!(blobs.read(readme, 0, 100).unwrap(), b"hello\n");
    assert_eq!(blobs.pooled(), 1, "a read leaves its git cat-file in the pool");

    // A sweep before the idle time keeps both.
    blobs.held.sweep(Instant::now(), IDLE, PACK_CHECK);
    assert_eq!(blobs.pooled(), 1);
    assert_eq!(blobs.held.recent.lock().unwrap().len(), 1);

    // After it, the process ends and the recent blobs go.
    blobs.held.sweep(Instant::now() + IDLE, IDLE, PACK_CHECK);
    assert_eq!(blobs.pooled(), 0, "an idle mount holds no git process");
    assert!(blobs.held.recent.lock().unwrap().is_empty(), "nor any blob bytes");

    // The next read starts a new one and reads the same bytes.
    assert_eq!(blobs.read(readme, 2, 2).unwrap(), b"ll");
    assert_eq!(blobs.pooled(), 1);
}

/// Whether the held child `pid` maps a deleted pack file (git maps a small pack whole and closes
/// its file).
#[cfg(target_os = "linux")]
fn maps_deleted_pack(pid: u32) -> bool {
    std::fs::read_to_string(format!("/proc/{pid}/maps"))
        .unwrap()
        .lines()
        .any(|line| line.trim_end().ends_with(" (deleted)") && line.contains("/objects/pack/"))
}

#[test]
fn a_repack_retires_the_git_processes_holding_the_old_packs() {
    let (dir, git_dir, commit) = repo();
    let work = dir.path().join("work");
    run(&work, &["repack", "-adq"]);
    let projection = project(&git_dir, &commit, &mut Book::default(), 5_000_000_000);
    let readme = projection.manifest.resolve("README.md").unwrap();
    let blobs = GitBlobs::new(&git_dir, projection.sources);
    assert_eq!(blobs.read(readme, 0, 100).unwrap(), b"hello\n");
    assert_eq!(blobs.pooled(), 1);
    #[cfg_attr(not(target_os = "linux"), allow(unused_variables))]
    let pid = blobs.held.pool.lock().unwrap().free[0].cat.pid();

    // Before the next check is due, a busy process stays (nothing has changed yet).
    blobs.held.sweep(Instant::now(), IDLE, PACK_CHECK);
    assert_eq!(blobs.pooled(), 1);

    // A new commit and a repack: the pack the process opened is deleted.
    std::fs::write(work.join("README.md"), "hello again\n").unwrap();
    run(&work, &["commit", "-qam", "two"]);
    run(&work, &["repack", "-adq"]);
    run(&work, &["prune-packed"]);
    #[cfg(target_os = "linux")]
    assert!(maps_deleted_pack(pid), "git cat-file keeps the deleted pack mapped");

    // The pooled process is from before the change: the next read uses it once, then it ends.
    let generation = blobs.held.generation();
    blobs.held.packs.lock().unwrap().check(Instant::now() + PACK_CHECK, PACK_CHECK);
    assert_eq!(blobs.held.generation(), generation + 1, "the pack folder moved");
    blobs.held.recent.lock().unwrap().clear();
    assert_eq!(blobs.read(readme, 0, 100).unwrap(), b"hello\n", "the old blob is in the new pack");
    assert_eq!(blobs.pooled(), 0, "a process from before the repack ends after its read");

    // A new one serves the next read and stays, and a sweep with no change keeps it.
    blobs.held.recent.lock().unwrap().clear();
    assert_eq!(blobs.read(readme, 0, 100).unwrap(), b"hello\n");
    assert_eq!(blobs.pooled(), 1);
    blobs.held.sweep(Instant::now() + 2 * PACK_CHECK, IDLE * 100, PACK_CHECK);
    assert_eq!(blobs.pooled(), 1, "unchanged packs keep a busy process");

    // A pooled one, never idle, is retired by the sweep once the packs change again.
    run(&work, &["commit", "-q", "--allow-empty", "-m", "three"]);
    run(&work, &["repack", "-adq"]);
    blobs.held.sweep(Instant::now() + 3 * PACK_CHECK, IDLE * 100, PACK_CHECK);
    assert_eq!(blobs.pooled(), 0, "a repack retires the pooled process");
    #[cfg(target_os = "linux")]
    assert!(!Path::new(&format!("/proc/{pid}")).exists(), "and it is reaped, not a zombie");
}

#[cfg(target_os = "linux")]
#[test]
fn a_mounted_commit_is_a_clean_worktree_and_writes_land_in_the_upper_folder() {
    let fuse = Path::new("/dev/fuse").exists()
        && Command::new("fusermount3")
            .arg("--version")
            .output()
            .is_ok_and(|out| out.status.success());
    if !fuse {
        println!("skipping: no FUSE here (no /dev/fuse or no fusermount3)");
        return;
    }
    let (dir, git_dir, commit) = repo();
    let at = dir.path().join("mnt");
    std::fs::create_dir_all(&at).unwrap();
    let items = ls_tree(&git_dir, &commit).unwrap();
    let links = link_texts(&git_dir, &items).unwrap();
    let admin = git_dir.join("worktrees").join("projected");
    let real_root = dir.path().join("real");
    let layout = Layout {
        commit_ns: 1_000_000_000,
        now_ns: 5_000_000_000,
        gitfile: Some(Worktree::gitfile(&admin)),
        real_root: Some(&real_root),
        links: &links,
    };
    let projection = Projection::build(&commit, &items, &mut Book::default(), &layout).unwrap();
    for real in &projection.real_dirs {
        std::fs::create_dir_all(real_root.join(real)).unwrap();
    }
    // SAFETY: getuid and getgid cannot fail.
    let owner = unsafe { (libc::getuid(), libc::getgid()) };
    let index = index_bytes(&projection.index, ObjectFormat::Sha1, owner.0, owner.1).unwrap();
    Worktree::write(&git_dir, "projected", &at, &commit, &index, &projection.real_dirs).unwrap();
    let blobs = Arc::new(GitBlobs::new(&git_dir, projection.sources));
    let state = dir.path().join("state");
    let overlay = Arc::new(
        crate::overlay::Overlay::open(Arc::new(projection.manifest), &state, blobs, owner).unwrap(),
    );
    let mounted = crate::mount::mount(overlay, &at).unwrap();
    assert_eq!(std::fs::read_to_string(at.join("crate/src/main.rs")).unwrap(), "fn main() {}\n");
    assert_eq!(run(&at, &["status", "--porcelain"]), "", "every file matches its index entry");
    assert_eq!(run(&at, &["rev-parse", "HEAD"]).trim(), commit);
    std::fs::write(at.join("crate/target/out"), "built").unwrap();
    assert!(real_root.join("crate/target/out").exists(), "build output is on the real disk");
    std::fs::write(at.join("README.md"), "changed\n").unwrap();
    assert_eq!(run(&at, &["status", "--porcelain"]), " M README.md\n");
    assert!(state.join("upper/README.md").exists());
    mounted.unmount();
}

#[test]
fn registering_the_same_checkout_again_leaves_head_untouched() {
    let (dir, git_dir, commit) = repo();
    let at = dir.path().join("mnt");
    let first = Worktree::write(&git_dir, "projected", &at, &commit, b"index", &[]).unwrap();
    let head = first.admin.join("HEAD");
    let old = std::time::SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
    std::fs::File::options().write(true).open(&head).unwrap().set_modified(old).unwrap();
    Worktree::write(&git_dir, "projected", &at, &commit, b"index", &[]).unwrap();
    assert_eq!(
        std::fs::metadata(&head).unwrap().modified().unwrap(),
        old,
        "a build script watches HEAD"
    );
}

#[test]
fn registration_refuses_an_ordinary_worktree_without_touching_its_index() {
    let (dir, git_dir, commit) = repo();
    let work = git_dir.parent().unwrap();
    let ordinary = dir.path().join("projected");
    let ordinary_text = ordinary.to_str().unwrap();
    run(work, &["worktree", "add", "--detach", ordinary_text, &commit]);
    std::fs::write(ordinary.join("README.md"), "staged\n").unwrap();
    run(&ordinary, &["add", "README.md"]);
    let admin = git_dir.join("worktrees/projected");
    let before = std::fs::read(admin.join("index")).unwrap();
    let error =
        Worktree::write(&git_dir, "projected", &dir.path().join("mnt"), &commit, b"new", &[])
            .err()
            .expect("ordinary worktrees must never be replaced");
    assert!(error.to_string().contains("not owned by this projection"));
    assert_eq!(std::fs::read(admin.join("index")).unwrap(), before);
    assert_eq!(run(&ordinary, &["status", "--porcelain"]), "M  README.md\n");
}

#[test]
fn a_second_mount_name_cannot_take_over_an_owned_admin_directory() {
    let (dir, git_dir, commit) = repo();
    let first_at = dir.path().join("first");
    let second_at = dir.path().join("second");
    let first = Worktree::write(&git_dir, "projected", &first_at, &commit, b"first", &[]).unwrap();
    let before_gitdir = std::fs::read(first.admin.join("gitdir")).unwrap();
    let before_index = std::fs::read(first.admin.join("index")).unwrap();
    assert!(Worktree::write(&git_dir, "projected", &second_at, &commit, b"second", &[]).is_err());
    assert_eq!(std::fs::read(first.admin.join("gitdir")).unwrap(), before_gitdir);
    assert_eq!(std::fs::read(first.admin.join("index")).unwrap(), before_index);
}

#[test]
fn concurrent_different_mounts_can_claim_a_name_only_once() {
    let (dir, git_dir, commit) = repo();
    let first_at = dir.path().join("first");
    let second_at = dir.path().join("second");
    let barrier = Arc::new(std::sync::Barrier::new(2));
    let (first, second) = std::thread::scope(|scope| {
        let first_barrier = barrier.clone();
        let first_git = git_dir.clone();
        let first_commit = commit.clone();
        let first_at = first_at.clone();
        let first = scope.spawn(move || {
            first_barrier.wait();
            Worktree::write(&first_git, "racing", &first_at, &first_commit, b"first", &[]).is_ok()
        });
        let second_barrier = barrier.clone();
        let second_git = git_dir.clone();
        let second_commit = commit.clone();
        let second_at = second_at.clone();
        let second = scope.spawn(move || {
            second_barrier.wait();
            Worktree::write(&second_git, "racing", &second_at, &second_commit, b"second", &[])
                .is_ok()
        });
        (first.join().unwrap(), second.join().unwrap())
    });
    assert_ne!(first, second, "exactly one racing claimant must own the admin directory");
    let admin = git_dir.join("worktrees/racing");
    let gitdir = std::fs::read_to_string(admin.join("gitdir")).unwrap();
    assert!(
        gitdir == format!("{}/.git\n", first_at.display())
            || gitdir == format!("{}/.git\n", second_at.display())
    );
}

#[test]
fn bare_mirrors_enable_worktree_config_for_projection_excludes() {
    let dir = tempfile::tempdir().unwrap();
    let git_dir = dir.path().join("mirror.git");
    let git_dir_text = git_dir.to_str().unwrap();
    run(dir.path(), &["init", "--bare", "-q", git_dir_text]);
    let at = dir.path().join("mnt");
    Worktree::write(&git_dir, "projected", &at, "deadbeef", b"index", &["target".into()]).unwrap();

    assert_eq!(
        run(
            dir.path(),
            &["--git-dir", git_dir_text, "config", "--bool", "extensions.worktreeConfig"]
        ),
        "true\n"
    );
    let config = git_dir.join("worktrees/projected/config.worktree");
    let config_text = config.to_str().unwrap();
    let exclude = git_dir.join("worktrees/projected/projection-exclude");
    assert_eq!(
        run(dir.path(), &["config", "--file", config_text, "--get", "core.excludesFile"]),
        format!("{}\n", exclude.display())
    );
    assert_eq!(
        run(dir.path(), &["config", "--file", config_text, "--get", "core.bare"]),
        "false\n"
    );
}

#[test]
fn bare_mirror_moves_core_bare_out_of_shared_config_without_breaking_ordinary_worktrees() {
    let (dir, source_git, commit) = repo();
    let source = source_git.parent().unwrap();
    let mirror = dir.path().join("mirror.git");
    let source_text = source.to_str().unwrap();
    let mirror_text = mirror.to_str().unwrap();
    run(dir.path(), &["clone", "--bare", source_text, mirror_text]);
    let ordinary = dir.path().join("ordinary");
    let ordinary_text = ordinary.to_str().unwrap();
    run(
        dir.path(),
        &["--git-dir", mirror_text, "worktree", "add", "--detach", ordinary_text, &commit],
    );

    let at = dir.path().join("mnt");
    Worktree::write(&mirror, "projected", &at, &commit, b"index", &[]).unwrap();
    Worktree::write(&mirror, "projected", &at, &commit, b"index", &[]).unwrap();
    assert_eq!(run(&ordinary, &["status", "--porcelain"]), "");

    let shared = mirror.join("config");
    let shared_text = shared.to_str().unwrap();
    let shared_bare = Command::new("git")
        .args(["config", "--file", shared_text, "--get", "core.bare"])
        .output()
        .unwrap();
    assert!(!shared_bare.status.success(), "core.bare must not leak to ordinary worktrees");
    let main = mirror.join("config.worktree");
    let main_text = main.to_str().unwrap();
    assert_eq!(run(dir.path(), &["config", "--file", main_text, "--get", "core.bare"]), "true\n");
}

#[test]
fn symbolic_head_remount_is_refused_without_reset_and_preserves_the_index() {
    let (dir, git_dir, commit) = repo();
    let at = dir.path().join("mnt");
    let first = Worktree::write(&git_dir, "projected", &at, &commit, b"initial", &[]).unwrap();
    std::fs::write(first.admin.join("HEAD"), b"ref: refs/heads/topic\n").unwrap();
    std::fs::write(first.admin.join("index"), b"staged-state\n").unwrap();

    let error = remount_needs_reset(&first.admin, &commit, false).unwrap_err();
    assert!(error.to_string().contains("symbolic HEAD"));
    assert_eq!(std::fs::read(first.admin.join("index")).unwrap(), b"staged-state\n");
    assert!(remount_needs_reset(&first.admin, &commit, true).unwrap());
}

#[test]
fn worktree_names_cannot_escape_the_mirror_admin_directory() {
    let (_dir, git_dir, commit) = repo();
    let at = git_dir.parent().unwrap().join("mnt");
    for name in ["", ".", "..", "nested/projected", "/tmp/projected"] {
        assert!(Worktree::write(&git_dir, name, &at, &commit, b"index", &[]).is_err(), "{name:?}");
    }
}

#[test]
fn git_reads_the_written_index_as_the_commit() {
    let (_dir, git_dir, commit) = repo();
    let mut book = Book::default();
    let projection = project(&git_dir, &commit, &mut book, 5_000_000_000);
    let bytes = index_bytes(&projection.index, ObjectFormat::Sha1, 1000, 1000).unwrap();
    let index = git_dir.join("index");
    std::fs::write(&index, bytes).unwrap();
    let work = git_dir.parent().unwrap();
    let staged = run(work, &["ls-files", "-s"]);
    let committed =
        run(work, &["ls-tree", "-r", "--format=%(objectmode) %(objectname) 0\t%(path)", &commit]);
    assert_eq!(staged, committed);
    let debug = run(work, &["ls-files", "--debug", "run.sh"]);
    assert!(debug.contains("mtime: 5:0"), "{debug}");
    assert!(debug.contains("size: 10"), "{debug}");
}

#[test]
fn a_kept_listing_answers_without_git_and_matches_it() {
    let (dir, git_dir, commit) = repo();
    let cache = dir.path().join("keep/trees").join(&commit);
    let listed = ls_tree_cached(&git_dir, &commit, &cache).unwrap();
    assert_eq!(listed, ls_tree(&git_dir, &commit).unwrap());
    assert!(cache.exists(), "the listing is kept");
    // A wrong git dir: only the kept listing can answer.
    let kept = ls_tree_cached(&dir.path().join("nowhere"), &commit, &cache).unwrap();
    assert_eq!(kept, listed);
}

#[test]
fn a_new_commits_listing_takes_its_sizes_from_a_kept_one_and_matches_git() {
    let (dir, git_dir, commit) = repo();
    let trees = dir.path().join("keep/trees");
    ls_tree_cached(&git_dir, &commit, &trees.join(&commit)).unwrap();
    let work = dir.path().join("work");
    std::fs::write(work.join("README.md"), "hello, a longer line\n").unwrap();
    std::fs::write(work.join("new.txt"), "new\n").unwrap();
    std::fs::remove_file(work.join("a-b")).unwrap();
    run(&work, &["add", "-A"]);
    run(&work, &["commit", "-q", "-m", "two"]);
    let two = run(&work, &["rev-parse", "HEAD"]).trim().to_owned();
    let listed = ls_tree_cached(&git_dir, &two, &trees.join(&two)).unwrap();
    assert_eq!(listed, ls_tree(&git_dir, &two).unwrap());
}

#[test]
fn a_sparse_index_holds_the_left_out_paths_as_skip_worktree() {
    let (dir, git_dir, commit) = repo();
    let projection = project(&git_dir, &commit, &mut Book::default(), 2_000_000_000);
    let kept: Vec<IndexEntry> =
        projection.index.iter().filter(|e| !e.path.starts_with("crate/")).cloned().collect();
    let skipped: Vec<TreeItem> = ls_tree(&git_dir, &commit)
        .unwrap()
        .into_iter()
        .filter(|item| item.path.starts_with("crate/"))
        .collect();
    let index = dir.path().join("sparse-index");
    std::fs::write(&index, index_bytes_sparse(&kept, &skipped, ObjectFormat::Sha1, 0, 0).unwrap())
        .unwrap();
    let git = |args: &[&str]| {
        let out = Command::new("git")
            .arg("--git-dir")
            .arg(&git_dir)
            .args(args)
            .env("GIT_INDEX_FILE", &index)
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8(out.stdout).unwrap()
    };
    let listed = git(&["ls-files", "-v"]);
    assert!(listed.contains("S crate/src/main.rs"), "{listed}");
    assert!(listed.contains("H README.md"), "{listed}");
    assert_eq!(git(&["diff-index", "--cached", "--name-only", &commit]), "", "nothing staged");
}

/// The loose object file of `oid`, to delete so the store lacks the blob.
fn loose(git_dir: &Path, oid: &str) -> PathBuf {
    git_dir.join("objects").join(&oid[..2]).join(&oid[2..])
}

fn oid_of(items: &[TreeItem], path: &str) -> String {
    items.iter().find(|item| item.path == path).unwrap().oid.clone()
}

#[test]
fn a_mount_with_blobs_missing_fetches_none_and_the_first_read_fetches_one() {
    let (dir, git_dir, commit) = repo();
    let cache = dir.path().join("keep/trees").join(&commit);
    let items = ls_tree_cached(&git_dir, &commit, &cache).unwrap();
    let readme = oid_of(&items, "README.md");
    let bytes = std::fs::read(loose(&git_dir, &readme)).unwrap();
    std::fs::remove_file(loose(&git_dir, &readme)).unwrap();

    // Mount again from the kept listing: nothing is asked for, though a blob is gone.
    let asked = Mutex::new(Vec::<String>::new());
    let items = ls_tree_cached_with(&git_dir, &commit, &cache, &|oids| {
        asked.lock().unwrap().extend(oids.iter().cloned());
        Ok(())
    })
    .unwrap();
    assert!(asked.lock().unwrap().is_empty(), "a kept listing fetches nothing");
    let links = link_texts(&git_dir, &items).unwrap();
    let layout = Layout {
        commit_ns: 1_000_000_000,
        now_ns: 5_000_000_000,
        gitfile: None,
        real_root: None,
        links: &links,
    };
    let projection = Projection::build(&commit, &items, &mut Book::default(), &layout).unwrap();
    let entry = projection.manifest.resolve("README.md").unwrap();

    let fetched = Arc::new(Mutex::new(Vec::<String>::new()));
    let (seen, root, wanted) = (fetched.clone(), git_dir.clone(), bytes);
    let blobs = GitBlobs::new(&git_dir, projection.sources.clone()).with_filler(Arc::new(
        move |oid: &str| {
            seen.lock().unwrap().push(oid.to_owned());
            // The "source": the bytes put back as the chain's `write_loose` does.
            std::fs::create_dir_all(loose(&root, oid).parent().unwrap()).unwrap();
            std::fs::write(loose(&root, oid), &wanted).unwrap();
            true
        },
    ));
    assert!(fetched.lock().unwrap().is_empty(), "mounting reads nothing");
    assert_eq!(blobs.read(entry, 0, 100).unwrap(), b"hello\n");
    assert_eq!(*fetched.lock().unwrap(), [readme]);
    // Read again, and another file: no more fetches.
    assert_eq!(blobs.read(entry, 0, 3).unwrap(), b"hel");
    let other = projection.manifest.resolve("a-b").unwrap();
    assert_eq!(blobs.read(other, 0, 100).unwrap(), b"dash\n");
    assert_eq!(fetched.lock().unwrap().len(), 1);
}

#[test]
fn a_blob_no_filler_can_get_fails_its_read() {
    let (_dir, git_dir, commit) = repo();
    let items = ls_tree(&git_dir, &commit).unwrap();
    let projection = project(&git_dir, &commit, &mut Book::default(), 5_000_000_000);
    std::fs::remove_file(loose(&git_dir, &oid_of(&items, "README.md"))).unwrap();
    let entry = projection.manifest.resolve("README.md").unwrap();
    let blobs = GitBlobs::new(&git_dir, projection.sources).with_filler(Arc::new(|_: &str| false));
    assert!(blobs.read(entry, 0, 10).is_err());
}

#[test]
fn only_blobs_with_no_kept_size_and_none_in_the_store_are_asked_for() {
    let (dir, git_dir, commit) = repo();
    let trees = dir.path().join("keep/trees");
    ls_tree_cached(&git_dir, &commit, &trees.join(&commit)).unwrap();
    let work = dir.path().join("work");
    std::fs::write(work.join("README.md"), "changed\n").unwrap();
    std::fs::write(work.join("new.txt"), "new\n").unwrap();
    run(&work, &["add", "-A"]);
    run(&work, &["commit", "-q", "-m", "two"]);
    let two = run(&work, &["rev-parse", "HEAD"]).trim().to_owned();
    let all = ls_tree(&git_dir, &two).unwrap();
    let (new, changed, kept) =
        (oid_of(&all, "new.txt"), oid_of(&all, "README.md"), oid_of(&all, "a-b"));
    // The changed blob stays in the store; the new one is gone; a kept-size one is gone too.
    let bytes = std::fs::read(loose(&git_dir, &new)).unwrap();
    std::fs::remove_file(loose(&git_dir, &new)).unwrap();
    std::fs::remove_file(loose(&git_dir, &kept)).unwrap();
    let asked = Mutex::new(Vec::<String>::new());
    let listed = ls_tree_cached_with(&git_dir, &two, &trees.join(&two), &|oids| {
        asked.lock().unwrap().extend(oids.iter().cloned());
        std::fs::create_dir_all(loose(&git_dir, &new).parent().unwrap())?;
        std::fs::write(loose(&git_dir, &new), &bytes)?;
        Ok(())
    })
    .unwrap();
    assert_eq!(*asked.lock().unwrap(), [new], "{changed}: in the store; a-b: size kept");
    assert_eq!(listed.iter().find(|i| i.path == "a-b").unwrap().size, 5);
    assert_eq!(listed.iter().find(|i| i.path == "new.txt").unwrap().size, 4);
}

#[test]
fn a_commit_with_the_same_tree_remounts_from_the_kept_listing() {
    let (dir, git_dir, commit) = repo();
    let work = dir.path().join("work");
    run(&work, &["commit", "-q", "--allow-empty", "-m", "same files"]);
    let two = run(&work, &["rev-parse", "HEAD"]).trim().to_owned();
    assert_ne!(commit, two);
    let tree = tree_of(&git_dir, &commit).unwrap();
    assert_eq!(tree, tree_of(&git_dir, &two).unwrap());
    let cache = dir.path().join("keep/trees").join(&tree);
    let listed = ls_tree_cached(&git_dir, &commit, &cache).unwrap();
    // A wrong git dir: only the listing kept under the tree id can answer.
    let again = ls_tree_cached(&dir.path().join("nowhere"), &two, &cache).unwrap();
    assert_eq!(again, listed);
}

#[test]
fn sixteen_parallel_reads_run_at_most_the_cap_of_git_processes() {
    let (_dir, git_dir, commit) = repo();
    let projection = project(&git_dir, &commit, &mut Book::default(), 5_000_000_000);
    let readme = projection.manifest.resolve("README.md").unwrap();
    let main_rs = projection.manifest.resolve("crate/src/main.rs").unwrap();
    let blobs = Arc::new(GitBlobs::new(&git_dir, projection.sources));
    assert_eq!(blobs.pooled(), 0, "a mount nobody read starts no git process");

    let start = Arc::new(std::sync::Barrier::new(16));
    let readers: Vec<_> = (0..16)
        .map(|i| {
            let (blobs, start) = (blobs.clone(), start.clone());
            std::thread::spawn(move || {
                start.wait();
                for round in 0..50 {
                    // Drop the recent blobs now and then so reads reach git.
                    if (i + round) % 7 == 0 {
                        blobs.held.recent.lock().unwrap().clear();
                    }
                    let at = if (i + round) % 2 == 0 { readme } else { main_rs };
                    assert!(!blobs.read(at, 0, 100).unwrap().is_empty());
                }
            })
        })
        .collect();
    for reader in readers {
        reader.join().unwrap();
    }
    assert!(blobs.peak() >= 1);
    assert!(blobs.peak() <= MAX_CATS, "peak {} past the cap {MAX_CATS}", blobs.peak());
    assert!(blobs.pooled() <= MAX_CATS);

    blobs.held.sweep(Instant::now() + IDLE, IDLE, PACK_CHECK);
    assert_eq!(blobs.pooled(), 0);
    assert_eq!(blobs.held.pool.lock().unwrap().live, 0, "an idle mount holds no git process");
}

#[test]
fn object_reader_drains_non_blob_records_before_the_next_blob() {
    let (_dir, git_dir, commit) = repo();
    let readme = run(git_dir.parent().unwrap(), &["rev-parse", "HEAD:README.md"]).trim().to_owned();
    let mut reader = ObjectReader::spawn_local(&git_dir).unwrap();
    assert_eq!(reader.blob(&commit), None);
    assert_eq!(reader.blob(&readme), Some(b"hello\n".to_vec()));
}

#[test]
#[cfg(target_os = "linux")]
fn a_commit_with_case_only_distinct_paths_stays_distinct() {
    use std::os::unix::ffi::OsStrExt as _;
    let dir = tempfile::tempdir().unwrap();
    let work = dir.path().join("work");
    std::fs::create_dir_all(&work).unwrap();
    for (name, bytes) in [(b"Foo".as_slice(), b"upper\n".as_slice()), (b"foo", b"lower\n")] {
        std::fs::write(work.join(std::ffi::OsStr::from_bytes(name)), bytes).unwrap();
    }
    run(&work, &["init", "-q"]);
    run(&work, &["add", "-A"]);
    run(&work, &["commit", "-q", "-m", "one"]);
    let git_dir = work.join(".git");
    let commit = run(&work, &["rev-parse", "HEAD"]).trim().to_owned();
    let projection = project(&git_dir, &commit, &mut Book::default(), 5_000_000_000);
    assert!(projection.manifest.resolve("Foo").is_some());
    assert!(projection.manifest.resolve("foo").is_some());
    let index = index_bytes(&projection.index, ObjectFormat::Sha1, 1000, 1000).unwrap();
    std::fs::write(git_dir.join("index"), index).unwrap();
    assert_eq!(run(&work, &["ls-files", "--stage"]).lines().count(), 2);
}

#[test]
#[cfg(target_os = "linux")]
fn a_non_utf8_git_path_is_unsupported() {
    use std::os::unix::ffi::OsStrExt as _;
    let dir = tempfile::tempdir().unwrap();
    let work = dir.path().join("work");
    std::fs::create_dir_all(&work).unwrap();
    std::fs::write(work.join(std::ffi::OsStr::from_bytes(b"caf\xe9.txt")), b"latin\n").unwrap();
    run(&work, &["init", "-q"]);
    run(&work, &["add", "-A"]);
    run(&work, &["commit", "-q", "-m", "one"]);
    let commit = run(&work, &["rev-parse", "HEAD"]).trim().to_owned();
    let error = ls_tree(&work.join(".git"), &commit).unwrap_err();
    assert!(error.downcast_ref::<Unsupported>().is_some(), "{error:#}");
}

/// A repo whose commit holds `count` blobs of `size` bytes, each a distinct pattern; their ids.
fn big_repo(count: usize, size: usize) -> (tempfile::TempDir, PathBuf, Vec<String>) {
    let dir = tempfile::tempdir().unwrap();
    let work = dir.path().join("work");
    std::fs::create_dir_all(&work).unwrap();
    for n in 0..count {
        std::fs::write(work.join(format!("big{n}")), pattern(n as u8, 0, size)).unwrap();
    }
    run(&work, &["init", "-q"]);
    run(&work, &["add", "-A"]);
    run(&work, &["commit", "-q", "-m", "big"]);
    let oids = (0..count)
        .map(|n| run(&work, &["rev-parse", &format!("HEAD:big{n}")]).trim().to_owned())
        .collect();
    (dir, work.join(".git"), oids)
}

/// `len` bytes at `offset` of blob `seed`'s pattern: no two 4-byte words alike within a blob.
fn pattern(seed: u8, offset: usize, len: usize) -> Vec<u8> {
    (offset..offset + len)
        .map(|at| ((at / 4) as u32).to_le_bytes()[at % 4] ^ seed.wrapping_mul(37))
        .collect()
}

#[test]
fn a_big_blob_reads_in_ranges_and_holds_only_what_was_asked() {
    let size = 3 * WHOLE_BYTES as usize + 5;
    let (_dir, git_dir, oids) = big_repo(1, size);
    let blobs = GitBlobs::new(&git_dir, vec![Source::Blob(oids[0].clone())]);
    let mib = 1024 * 1024;

    assert_eq!(blobs.read(0, 0, 4096).unwrap(), pattern(0, 0, 4096));
    assert!(blobs.retained() <= 4096, "a range holds only itself, not the blob");
    // On along the same stream, then back before it (a fresh stream), then past its end.
    assert_eq!(blobs.read(0, 10 * mib as u64, 65_536).unwrap(), pattern(0, 10 * mib, 65_536));
    assert_eq!(blobs.read(0, 2 * mib as u64, 16).unwrap(), pattern(0, 2 * mib, 16));
    assert_eq!(blobs.read(0, size as u64 - 3, 4096).unwrap(), pattern(0, size - 3, 3));
    assert_eq!(blobs.read(0, size as u64 + 10, 10).unwrap(), b"");
    // A range already read is answered from memory.
    assert_eq!(blobs.read(0, 10 * mib as u64 + 8, 8).unwrap(), pattern(0, 10 * mib + 8, 8));
    assert!(blobs.retained() < mib, "{} bytes held", blobs.retained());
    // Whole, it is refused: the overlay asks whole only for small files.
    assert!(blobs.batch(&[0])[0].is_err());
    assert!(blobs.peak() <= MAX_CATS);
}

#[test]
fn more_big_blobs_than_processes_never_wait_on_a_held_stream() {
    let count = MAX_CATS + 2;
    let size = WHOLE_BYTES as usize + 4 * 1024 * 1024;
    let (_dir, git_dir, oids) = big_repo(count, size);
    let blobs = GitBlobs::new(&git_dir, oids.into_iter().map(Source::Blob).collect());
    // Each blob started and left part way, round after round: every read must find a process.
    for round in 0..3_u64 {
        for entry in 0..count as u32 {
            let offset = round * 1_000_003 + u64::from(entry);
            let got = blobs.read(entry, offset, 4096).unwrap();
            assert_eq!(
                got,
                pattern(entry as u8, offset as usize, 4096),
                "blob {entry} round {round}"
            );
        }
    }
    assert!(blobs.peak() <= MAX_CATS, "peak {}", blobs.peak());
    assert!(blobs.held.streams.lock().unwrap().len() <= STREAMS);

    // An idle sweep ends the held streams and their processes.
    blobs.held.sweep(Instant::now() + IDLE, IDLE, PACK_CHECK);
    assert!(blobs.held.streams.lock().unwrap().is_empty());
    // Read apart: a guard held across `pooled()` would lock the pool twice on one thread.
    let live = blobs.held.pool.lock().unwrap().live;
    assert_eq!(live, blobs.pooled(), "no process counted twice");
}

#[test]
fn a_shared_listings_folder_keeps_only_the_newest_and_a_new_commit_lists_from_them() {
    let (dir, git_dir, commit) = repo();
    let trees = shared_trees(&git_dir);
    assert!(trees.starts_with(&git_dir), "one folder per mirror, shared by every mount of it");
    std::fs::create_dir_all(&trees).unwrap();
    let old = std::time::SystemTime::now() - Duration::from_secs(3600);
    for n in 0..KEPT_LISTINGS + 3 {
        let stale = trees.join(format!("{n:040}"));
        std::fs::write(&stale, b"").unwrap();
        std::fs::File::options().write(true).open(&stale).unwrap().set_modified(old).unwrap();
    }
    std::fs::write(trees.join("partial.tmp1"), b"").unwrap();
    ls_tree_cached(&git_dir, &commit, &trees.join(&commit)).unwrap();
    let names: Vec<String> = std::fs::read_dir(&trees)
        .unwrap()
        .flatten()
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .filter(|name| !name.contains('.'))
        .collect();
    assert_eq!(names.len(), KEPT_LISTINGS, "{names:?}");
    assert!(names.contains(&commit), "the listing just written is kept");
    assert!(trees.join("partial.tmp1").exists(), "a writer's temp file is left alone");

    // A second worktree's first mount of the next commit asks for no size the first one listed.
    let work = dir.path().join("work");
    std::fs::write(work.join("new.txt"), "new\n").unwrap();
    run(&work, &["add", "-A"]);
    run(&work, &["commit", "-q", "-m", "two"]);
    let two = run(&work, &["rev-parse", "HEAD"]).trim().to_owned();
    let all = ls_tree(&git_dir, &two).unwrap();
    let kept = oid_of(&all, "a-b");
    std::fs::remove_file(loose(&git_dir, &kept)).unwrap();
    let asked = Mutex::new(Vec::<String>::new());
    let listed = ls_tree_cached_with(&git_dir, &two, &trees.join(&two), &|oids| {
        asked.lock().unwrap().extend(oids.iter().cloned());
        Ok(())
    })
    .unwrap();
    assert!(asked.lock().unwrap().is_empty(), "every size came from the shared listing");
    assert_eq!(listed.iter().find(|i| i.path == "a-b").unwrap().size, 5);
}
