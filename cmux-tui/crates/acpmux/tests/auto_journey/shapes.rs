//! The folder-shape grid of a chat moved by hand under Auto mode: for each shape of folder a
//! person's chat runs in, the chat goes to the Cloud machine, the machine's agent changes the
//! folder, and the chat comes home. Each cell says what arrived on the machine and what the
//! laptop's folder holds after the round trip (`MATRIX auto <shape> green|red: why`), and
//! every cell runs before any assertion, so one run names all the red ones.
//!
//! Leo, 2026-12-01: "claude/chatgpt/gemini/opencode stuff i wonder if they have differneces or
//! not really in moving back and forth and if github/non github are different annd if big
//! folders are different and if folders with multiple .git things or worktrees are different".
//! The same shapes run through `acpmux session move` on two real machines
//! (`scripts/measure/move-matrix.py`); this is the Auto column, on every pull request.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use acpmux::hub::NewRequest;
use cmux_auto_session::AutoCloud;
use cmux_auto_session::consts::RENEW_MS;
use cmux_auto_session::wire::{InboxPost, MoveRequest};

use super::logs::{log_when, send, until};
use super::steps::answered;
use super::world::{World, device, git, vm, write};

/// Every file under `root` but `.git` folders: its path, and its bytes or its link's target.
fn files(root: &Path) -> BTreeMap<String, String> {
    fn walk(root: &Path, dir: &Path, out: &mut BTreeMap<String, String>) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            let name = path.strip_prefix(root).unwrap().to_string_lossy().into_owned();
            let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
            if entry.file_name() == ".git" {
                continue;
            }
            if meta.file_type().is_symlink() {
                let to = std::fs::read_link(&path).unwrap_or_default();
                out.insert(name, format!("-> {}", to.display()));
            } else if meta.is_dir() {
                walk(root, &path, out);
            } else {
                out.insert(name, String::from_utf8_lossy(&std::fs::read(&path).unwrap()).into());
            }
        }
    }
    let mut out = BTreeMap::new();
    walk(root, root, &mut out);
    out
}

/// The paths `a` and `b` disagree on, as `-gone +new ~changed`, without the names in `but`.
fn differ(a: &BTreeMap<String, String>, b: &BTreeMap<String, String>, but: &[&str]) -> Vec<String> {
    let mut out = Vec::new();
    for (name, text) in a {
        match b.get(name) {
            _ if but.contains(&name.as_str()) => {}
            None => out.push(format!("-{name}")),
            Some(other) if other != text => out.push(format!("~{name}")),
            Some(_) => {}
        }
    }
    out.extend(
        b.keys()
            .filter(|n| !a.contains_key(*n) && !but.contains(&n.as_str()))
            .map(|n| format!("+{n}")),
    );
    out
}

/// One shape: what its fixture makes of the laptop's checkout, the chat's folder in it, and
/// what the round trip is known to leave different (an empty list: nothing).
struct Shape {
    name: &'static str,
    /// Makes the folder under the world's own; answers the chat's folder and the folder whose
    /// files are compared (the checkout's top, or the folder itself).
    make: fn(&World) -> (PathBuf, PathBuf),
    /// Paths that do not reach the machine, by design (ignored files, secrets, nested repos).
    stays: &'static [&'static str],
    /// Whether the chat comes home into the folder it left.
    home: bool,
}

fn branch(world: &World) -> (PathBuf, PathBuf) {
    let work = world.work.clone();
    git(&work, &["checkout", "--quiet", "-b", "feat/x"]);
    write(&work, "b.txt", "two\n");
    git(&work, &["add", "b.txt"]);
    git(&work, &["commit", "--quiet", "-m", "second"]);
    (work.clone(), work)
}

fn on_main(world: &World) -> (PathBuf, PathBuf) {
    (world.work.clone(), world.work.clone())
}

fn dirty(world: &World) -> (PathBuf, PathBuf) {
    let (work, _) = branch(world);
    write(&work, ".gitignore", "build/\n*.log\n.env\n");
    git(&work, &["add", ".gitignore"]);
    git(&work, &["commit", "--quiet", "-m", "ignore"]);
    write(&work, "a.txt", "one\nedited\n");
    write(&work, "staged.txt", "staged\n");
    git(&work, &["add", "staged.txt"]);
    write(&work, "untracked.txt", "untracked\n");
    std::fs::create_dir_all(work.join("build")).unwrap();
    write(&work, "build/out.bin", "out\n");
    write(&work, "debug.log", "log\n");
    write(&work, ".env", "SECRET=1\n");
    (work.clone(), work)
}

fn detached(world: &World) -> (PathBuf, PathBuf) {
    let work = world.work.clone();
    git(&work, &["checkout", "--quiet", "--detach"]);
    (work.clone(), work)
}

fn no_origin(world: &World) -> (PathBuf, PathBuf) {
    let repo = world.dir.path().join("alone");
    std::fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "--quiet"]);
    write(&repo, "a.txt", "one\n");
    git(&repo, &["add", "a.txt"]);
    git(&repo, &["commit", "--quiet", "-m", "first"]);
    (repo.clone(), repo)
}

fn plain(world: &World) -> (PathBuf, PathBuf) {
    let dir = world.dir.path().join("plain");
    std::fs::create_dir_all(dir.join("deep/er")).unwrap();
    write(&dir, "a.txt", "one\n");
    write(&dir, "deep/er/c.txt", "three\n");
    (dir.clone(), dir)
}

fn worktree(world: &World) -> (PathBuf, PathBuf) {
    let lane = world.dir.path().join("lane");
    git(&world.work, &["worktree", "add", "--quiet", "-b", "lane/x", lane.to_str().unwrap()]);
    write(&lane, "lane.txt", "lane\n");
    git(&lane, &["add", "lane.txt"]);
    git(&lane, &["commit", "--quiet", "-m", "lane"]);
    (lane.clone(), lane)
}

fn nested(world: &World) -> (PathBuf, PathBuf) {
    let (work, _) = branch(world);
    let origin = world.origin.to_str().unwrap().to_owned();
    git(
        &work,
        &["-c", "protocol.file.allow=always", "submodule", "add", "--quiet", &origin, "vendor/sub"],
    );
    git(&work, &["commit", "--quiet", "-m", "submodule"]);
    let inner = work.join("tools/inner");
    std::fs::create_dir_all(&inner).unwrap();
    git(&inner, &["init", "--quiet"]);
    write(&inner, "inner.txt", "inner\n");
    git(&inner, &["add", "inner.txt"]);
    git(&inner, &["commit", "--quiet", "-m", "inner"]);
    (work.clone(), work)
}

fn monorepo(world: &World) -> (PathBuf, PathBuf) {
    let (work, _) = branch(world);
    std::fs::create_dir_all(work.join("packages/app")).unwrap();
    std::fs::create_dir_all(work.join("packages/lib")).unwrap();
    write(&work, "packages/app/app.ts", "app\n");
    write(&work, "packages/lib/lib.ts", "lib\n");
    git(&work, &["add", "packages"]);
    git(&work, &["commit", "--quiet", "-m", "packages"]);
    write(&work, "packages/lib/lib.ts", "lib\nwip\n");
    (work.join("packages/app"), work)
}

fn symlinks(world: &World) -> (PathBuf, PathBuf) {
    let (work, _) = branch(world);
    let outside = world.dir.path().join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    write(&outside, "data.txt", "outside\n");
    std::os::unix::fs::symlink(outside.join("data.txt"), work.join("out.txt")).unwrap();
    std::os::unix::fs::symlink("a.txt", work.join("in.txt")).unwrap();
    git(&work, &["add", "out.txt", "in.txt"]);
    git(&work, &["commit", "--quiet", "-m", "links"]);
    (work.clone(), work)
}

fn lfs_pointer(world: &World) -> (PathBuf, PathBuf) {
    let (work, _) = branch(world);
    write(&work, ".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n");
    let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\nsize 12345\n";
    write(&work, "model.bin", pointer);
    // Committed with the filter off, as a clone with no git-lfs holds it.
    git(
        &work,
        &[
            "-c",
            "filter.lfs.clean=cat",
            "-c",
            "filter.lfs.smudge=cat",
            "-c",
            "filter.lfs.required=false",
            "add",
            ".gitattributes",
            "model.bin",
        ],
    );
    git(
        &work,
        &[
            "-c",
            "filter.lfs.clean=cat",
            "-c",
            "filter.lfs.smudge=cat",
            "commit",
            "--quiet",
            "-m",
            "pointer",
        ],
    );
    (work.clone(), work)
}

const SHAPES: &[Shape] = &[
    Shape { name: "branch-clean", make: branch, stays: &[], home: true },
    Shape { name: "default-branch", make: on_main, stays: &[], home: true },
    Shape {
        name: "uncommitted-untracked-ignored",
        make: dirty,
        stays: &[".env", "build/out.bin", "debug.log"],
        home: true,
    },
    Shape { name: "detached-head", make: detached, stays: &[], home: true },
    Shape { name: "no-origin", make: no_origin, stays: &[], home: true },
    Shape { name: "not-git", make: plain, stays: &[], home: true },
    Shape { name: "worktree-of-another-checkout", make: worktree, stays: &[], home: true },
    Shape {
        name: "submodule-and-nested-repo",
        make: nested,
        stays: &["tools/inner/inner.txt"],
        home: true,
    },
    Shape { name: "monorepo-subfolder", make: monorepo, stays: &[], home: true },
    Shape { name: "symlinks-out-of-the-folder", make: symlinks, stays: &[], home: true },
    Shape { name: "lfs-pointer", make: lfs_pointer, stays: &[], home: true },
];

/// The top of the checkout `cwd` is in, or `cwd` itself outside git.
fn top_of(cwd: &Path) -> PathBuf {
    let out = std::process::Command::new("git")
        .arg("-C")
        .arg(cwd)
        .args(["rev-parse", "--show-toplevel"])
        .output();
    match out {
        Ok(out) if out.status.success() => {
            PathBuf::from(String::from_utf8_lossy(&out.stdout).trim())
        }
        _ => cwd.to_owned(),
    }
}

/// How long a chat the store gave home may take to run on the laptop: the import is one
/// local git fetch and a patch.
const HOME_WAIT: std::time::Duration = std::time::Duration::from_secs(15);

/// One cell: the facts of the round trip, or the step that did not happen.
async fn cell(shape: &'static Shape) -> Vec<String> {
    let world = World::new().await;
    let laptop = world.start_laptop();
    let machine = &world.machine;
    let (cwd, top) = (shape.make)(&world);
    let before = files(&top);
    let mut said = Vec::new();

    let request = NewRequest { cwd: Some(cwd.clone()), ..NewRequest::default() };
    let session = laptop.hub.new_session(request).await.expect("a chat");
    let id = session.id.clone();
    let set = laptop.holder.set_auto(&id, true, None).await.expect("Auto on");
    assert_eq!(set["auto"], true, "{set}");
    world
        .until_view(&id, "the chat is registered and copied", |view| {
            view.holder == device() && view.snapshot >= 1
        })
        .await;
    send(&laptop.hub, &session, "p-hello", "hello").await;
    log_when(&laptop.hub, &id, "the laptop's turn", |log| answered(log, "hello")).await;

    // To the Cloud.
    world.phone.move_(&id, &MoveRequest::cloud()).await.expect("the move is taken");
    world.pass(RENEW_MS);
    world
        .until_view(&id, "the laptop gave the chat to the machine", |view| {
            view.holder == vm() && view.moving.is_none()
        })
        .await;
    until("the machine has the chat", || machine.hub.resolve(&id).is_ok()).await;
    world.machine_at_rest(&id).await;
    let there = machine.folder(&id);
    let there_top = top_of(&there);
    let arrived = differ(&before, &files(&there_top), shape.stays);
    if !arrived.is_empty() {
        said.push(format!("differs on the machine: {}", arrived.join(" ")));
    }
    let rel = cwd.strip_prefix(&top).unwrap();
    if there.strip_prefix(&there_top).ok() != Some(rel) {
        let at =
            there.strip_prefix(&there_top).map(|p| p.display().to_string()).unwrap_or_default();
        said.push(format!("the chat runs in '{at}' of the folder there, not '{}'", rel.display()));
    }

    // The machine's agent works: a new file and an edit, then a turn so a copy is stored.
    write(&there, "cloud-new.txt", "from the cloud\n");
    world
        .phone
        .post_inbox(&id, &InboxPost { id: "phone-1".into(), text: "on the machine".into() })
        .await
        .unwrap();
    log_when(&machine.hub, &id, "the machine's turn", |log| answered(log, "on the machine")).await;
    world.machine_at_rest(&id).await;

    // Home: the laptop stands by first (the store refuses a move home with nobody to take it).
    world
        .until_view(&id, "the laptop is listed as standby", |view| view.standby.contains(&device()))
        .await;
    world.phone.move_(&id, &MoveRequest::local()).await.expect("the move home is taken");
    world.pass(RENEW_MS);
    world
        .until_view(&id, "the store gives the chat home", |view| {
            view.holder == device() && view.epoch == 3
        })
        .await;
    world.pass(RENEW_MS);
    // It holds the chat once the Cloud's copy is in its folder; a copy that cannot be laid
    // over the folder leaves the chat not running anywhere, which the cell says.
    let deadline = std::time::Instant::now() + HOME_WAIT;
    let home_now = || {
        let row = laptop.row(&id);
        laptop.record(&id).is_some_and(|record| record.here && record.epoch == 3)
            && row["here"] == true
            && row["state"] == "local"
    };
    while !home_now() {
        if std::time::Instant::now() > deadline {
            let row = laptop.row(&id);
            said.push(format!(
                "never came home: the laptop's row stays {} and says {}",
                row["state"], row["blocked"]
            ));
            return said;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    let back = laptop.folder(&id);
    if back != cwd {
        said.push(format!("came home into {} not the folder it left", back.display()));
    }
    let mut want = before.clone();
    let new = rel.join("cloud-new.txt").to_string_lossy().into_owned();
    want.insert(new, "from the cloud\n".into());
    let home = differ(&want, &files(&top_of(&back)), &[]);
    if !home.is_empty() {
        said.push(format!("differs after the round trip: {}", home.join(" ")));
    }
    let _ = shape.home;
    said
}

/// What each shape is known to do today. A cell that says anything else is red: a fix that
/// closes a gap changes its line here, and a new gap never passes unseen.
fn known(shape: &str) -> &'static [&'static str] {
    match shape {
        // The laptop cannot lay a copy over a folder that is not a checkout with an origin
        // (auto_session/import/folder.rs PLAIN_BLOCKED): the chat goes and cannot come back.
        "no-origin" | "not-git" => {
            &["never came home: the laptop's row stays \"coming_back\" and says null"]
        }
        // The machine's folder is the repository; the chat runs at its top, not in the
        // subfolder it ran in, and what it writes there comes home at the top.
        "monorepo-subfolder" => &[
            "the chat runs in '' of the folder there, not 'packages/app'",
            "differs after the round trip: -packages/app/cloud-new.txt +cloud-new.txt",
        ],
        // The machine's folder is a clone of the top repository: no submodule is initialised.
        "submodule-and-nested-repo" => &["differs on the machine: -vendor/sub/a.txt"],
        _ => &[],
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn every_folder_shape_goes_to_the_cloud_and_comes_home() {
    let _hermetic = &crate::HERMETIC;
    let mut red = Vec::new();
    for shape in SHAPES {
        let ran = tokio::spawn(cell(shape)).await;
        let said = match ran {
            Ok(said) => said,
            Err(panic) => {
                let why = panic.try_into_panic().ok().and_then(|p| {
                    p.downcast_ref::<String>()
                        .cloned()
                        .or_else(|| p.downcast_ref::<&str>().map(|s| (*s).to_owned()))
                });
                vec![format!(
                    "did not finish: {}",
                    why.unwrap_or_default().lines().next().unwrap_or_default()
                )]
            }
        };
        let expected: Vec<String> = known(shape.name).iter().map(|s| (*s).to_owned()).collect();
        let ok = said == expected;
        println!(
            "MATRIX auto {} {}: {}",
            shape.name,
            if ok { "green" } else { "red" },
            if said.is_empty() { "same folder, same files".to_owned() } else { said.join("; ") }
        );
        if !ok {
            red.push(shape.name);
        }
    }
    assert!(red.is_empty(), "red cells: {red:?}");
}
