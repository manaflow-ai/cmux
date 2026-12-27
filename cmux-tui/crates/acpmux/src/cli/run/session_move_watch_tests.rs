use super::*;
use std::cell::Cell;

#[test]
fn a_script_is_stopped_when_the_disk_fills() {
    let base = tempfile::tempdir().unwrap();
    let mark = base.path().join("mark");
    let script =
        format!("git -c alias.slow='!exec sleep 30' slow; echo late >'{}'", mark.display());
    let script = quiet::alone(&script);
    for (first, then) in [(100 << 30, 89 << 30), (2 << 30, 1 << 20)] {
        let asked = Cell::new(false);
        let free = || Some(if asked.replace(true) { then } else { first });
        let started = std::time::Instant::now();
        let why = run_with(&script, b"", &free).expect_err("it went on").to_string();
        assert!(why.contains("the disk was filling"), "{why}");
        assert!(started.elapsed() < Duration::from_secs(20), "its program went on");
    }
    assert!(!mark.exists());
}

#[test]
fn a_script_with_room_answers_as_usual() {
    let input = vec![b'x'; 1 << 20];
    // Other programs write too.
    let asked = Cell::new(100u64 << 30);
    let free = || Some(asked.replace(asked.get() - (1 << 20)));
    let out = run_with("cat; printf 'a\\033[2Jb\\n' >&2; exit 3", &input, &free).unwrap();
    assert_eq!((out.ok, out.stdout.len()), (false, 1 << 20));
    assert_eq!(out.stderr, "a\\u{1b}[2Jb\n");
    // One that reads nothing.
    assert!(run_with("exit 0", &input, &|| None).unwrap().ok);
}

/// Ctrl-C ends the command, and so what it runs, which is in a group of its own.
#[test]
fn a_script_ends_when_the_command_is_gone() {
    use std::os::unix::process::CommandExt as _;
    let started = std::time::Instant::now();
    // The inner shell stands for the command, and the outer one waits for it, as a terminal's
    // does. The pipes close once the script is gone too.
    let out = StdCommand::new("/bin/sh")
        .args(["-c", "(/bin/sh -c \"$0\" & sleep 1); :", &format!("{GROUP}sleep 60; echo late")])
        .process_group(0)
        .output()
        .unwrap();
    assert!(started.elapsed() < Duration::from_secs(30), "it went on");
    assert!(out.stdout.is_empty(), "{out:?}");
}

/// A parent can start acpmux with `SIGCHLD` ignored. Then the system forgets a script when it
/// ends, and its number can be another program's.
#[test]
fn a_script_whose_end_cannot_be_read_is_an_error() {
    use std::os::unix::process::CommandExt as _;
    use wait_timeout::ChildExt as _;
    const INNER: &str = "ACPMUX_TEST_NO_CHILD_SIGNAL";
    if std::env::var_os(INNER).is_some() {
        let why = run_with("exit 0", b"", &|| None).expect_err("it has no status").to_string();
        assert!(why.contains("could not be read"), "{why}");
        return;
    }
    let name = "a_script_whose_end_cannot_be_read_is_an_error";
    let mut again = StdCommand::new(std::env::current_exe().unwrap());
    again.args([name, "--test-threads=1"]).env(INNER, "1").stdout(Stdio::null());
    // SAFETY: only `signal` between fork and exec, which is async-signal-safe.
    unsafe {
        again.pre_exec(|| {
            libc::signal(libc::SIGCHLD, libc::SIG_IGN);
            Ok(())
        });
    }
    let mut again = again.spawn().unwrap();
    let status = again.wait_timeout(Duration::from_secs(20)).unwrap();
    if status.is_none() {
        let _ = again.kill();
        let _ = again.wait();
    }
    assert!(status.is_some_and(|s| s.success()), "{status:?}");
}

fn git(at: &Path, args: &[&str]) {
    let who = ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "core.compression=1"];

    let out = StdCommand::new("git").arg("-C").arg(at).args(who).args(args).output().unwrap();
    assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
}

/// A repository in `base` with `files` files of `mib` MiB of zeros and one own byte.
fn repository(base: &Path, files: u8, mib: u64) -> PathBuf {
    use std::io::{Seek as _, Write as _};
    let from = base.join("from");
    std::fs::create_dir(&from).unwrap();
    git(&from, &["init", "-q", "-b", "main"]);
    for at in 0..files {
        let mut file = std::fs::File::create(from.join(at.to_string())).unwrap();
        file.seek(std::io::SeekFrom::Start(mib << 20)).unwrap();
        file.write_all(&[at + 1]).unwrap();
        drop(file);
        git(&from, &["add", "."]);
    }
    git(&from, &["commit", "-qm", "one", "--allow-empty"]);
    from
}

/// The script that unpacks the bundle of `from` in `to`, and its input.
fn unbundle(from: &Path, to: &Path) -> (String, Vec<u8>) {
    // Not as a child of this process: git takes much memory here too, and only what the script
    // takes is measured.
    let make =
        "(git bundle create -q ../bundle- HEAD --branches --tags; mv ../bundle- ../bundle) &";
    assert!(
        StdCommand::new("/bin/sh").args(["-c", make]).current_dir(from).status().unwrap().success()
    );
    let started = std::time::Instant::now();
    while !from.with_file_name("bundle").exists() {
        assert!(started.elapsed() < Duration::from_secs(600), "no bundle was made");
        std::thread::sleep(EVERY);
    }
    let head = StdCommand::new("git").arg("-C").arg(from).args(["rev-parse", "HEAD"]).output();
    let head = String::from_utf8(head.unwrap().stdout).unwrap();
    let mut input = format!("{}\nmain\n{head}\n", to.display()).into_bytes();
    input.extend(std::fs::read(from.with_file_name("bundle")).unwrap());
    let script = quiet::alone(&format!("limit={} most=1000\n{UNBUNDLE_SCRIPT}", 8u64 << 30));
    (script, input)
}

/// The packs of the repository `at` whose name starts with `start`.
fn packs(at: &Path, start: &str) -> usize {
    let dir = std::fs::read_dir(at.join(".git/objects/pack")).into_iter().flatten();
    dir.filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().starts_with(start)).count()
}

/// git unpacks a bundle in a program of its own (`index-pack`), which ends with the script.
#[test]
fn a_fetch_that_is_stopped_leaves_no_program() {
    let base = tempfile::tempdir().unwrap();
    let (from, to) = (repository(base.path(), 4, 192), base.path().join("to"));
    let (script, input) = unbundle(&from, &to);
    let free = || Some(if packs(&to, "tmp_pack") > 0 { 1 << 20 } else { 100 << 30 });
    let why = run_with(&script, &input, &free).expect_err("it went on").to_string();
    assert!(why.contains("the disk was filling"), "{why}");
    // One that goes on gives its pack a name at the end.
    assert_eq!(packs(&to, "pack-"), 0, "index-pack went on");
}

/// `from` with a tag whose text has `mib` MiB: git holds such an object whole.
fn tagged(from: &Path, mib: usize) {
    std::fs::write(from.with_file_name("text"), vec![b'x'; mib << 20]).unwrap();
    git(from, &["tag", "-a", "-F", "../text", "--cleanup=verbatim", "big"]);
}

const TOO_LARGE: &str = "needs more than 1 GiB of memory";

/// A few KiB can stand for an object of many GiB.
#[test]
fn an_object_that_takes_too_much_memory_is_refused() {
    let base = tempfile::tempdir().unwrap();
    let (from, to) = (repository(base.path(), 1, 1), base.path().join("to"));
    tagged(&from, 16);
    let (script, input) = unbundle(&from, &to);
    assert!(input.len() < 1 << 20, "{}", input.len());
    // The same at a size that a test can hold.
    let script = script.replace("GIT_ALLOC_LIMIT=1g", "GIT_ALLOC_LIMIT=8m");
    let out = run_with(&script, &input, &|| None).unwrap();
    assert!(!out.ok, "it was taken");
    assert!(folder_failure("here", &out).to_string().contains(TOO_LARGE), "{}", out.stderr);
}

/// The same at full size, and what still comes: many objects just below git's own limit for a
/// whole one, and a file above it.
#[test]
#[ignore = "takes 3 GiB of memory, 12 GiB of disk and some minutes"]
fn a_fetch_at_full_size_stays_in_its_memory() {
    let peak = || {
        // SAFETY: a zeroed `rusage` is a value of this plain struct, and the call fills it.
        let used = unsafe {
            let mut used: libc::rusage = std::mem::zeroed();
            assert_eq!(libc::getrusage(libc::RUSAGE_CHILDREN, &raw mut used), 0);
            used.ru_maxrss as u64
        };
        if cfg!(target_os = "macos") { used } else { used << 10 }
    };
    let run = |files, mib, tag: Option<usize>| {
        let base = tempfile::tempdir().unwrap();
        let (from, to) = (repository(base.path(), files, mib), base.path().join("to"));
        if let Some(tag) = tag {
            tagged(&from, tag);
        }
        let (script, input) = unbundle(&from, &to);
        let before = peak();
        (run_with(&script, &input, &|| None).unwrap(), input.len(), before, peak())
    };
    // First, since the peak never goes down.
    let (out, sent, before, after) = run(8, 511, None);
    eprintln!("8 of 511 MiB: {sent} bytes, peak {before} then {after}, {}", out.stderr);
    assert!(out.ok && after < 3 << 29, "{after}: {}", out.stderr);
    let (out, ..) = run(1, 1200, None);
    assert!(out.ok, "a file of 1200 MiB: {}", out.stderr);
    let (out, sent, ..) = run(1, 1, Some(1100));
    eprintln!("a tag of 1100 MiB: {sent} bytes, {}", out.stderr);
    assert!(!out.ok && out.stderr.contains(TOO_LARGE), "{}", out.stderr);
}
