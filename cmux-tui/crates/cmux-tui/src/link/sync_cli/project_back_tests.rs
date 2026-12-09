use super::*;
use cmux_projection::manifest::Item;

fn file(path: &str) -> Item {
    Item { path: path.into(), kind: Kind::File, mode: 0o644, size: 1, mtime_ns: 1, link: None }
}

#[test]
fn a_new_path_belongs_to_the_nearest_repository_the_manifest_lists() {
    let manifest = Manifest::build(
        1,
        vec![file("top.txt"), file("app/.git/HEAD"), file("app/src/a.rs"), file(".git/HEAD")],
    )
    .unwrap();
    assert_eq!(repository_of(&manifest, "app/src/new.rs").as_deref(), Some("app"));
    assert_eq!(repository_of(&manifest, "app/target/x.o").as_deref(), Some("app"));
    assert_eq!(repository_of(&manifest, "notes/n.md").as_deref(), Some(""));
    let plain = Manifest::build(1, vec![file("notes/n.md")]).unwrap();
    assert_eq!(repository_of(&plain, "notes/new.md"), None);
}

#[test]
fn ignored_new_paths_stay_on_the_machine_and_edits_of_listed_files_never_do() {
    let root = tempfile::tempdir().unwrap();
    let repo = root.path().join("app");
    std::fs::create_dir_all(&repo).unwrap();
    let init = std::process::Command::new("git").arg("-C").arg(&repo).args(["init", "-q"]).status();
    assert!(init.unwrap().success());
    std::fs::write(repo.join(".gitignore"), "target/\n*.log\n").unwrap();
    let manifest = Manifest::build(
        1,
        vec![file("app/.git/HEAD"), file("app/.gitignore"), file("app/debug.log")],
    )
    .unwrap();
    let write = |path: &str, kind: Kind, replaces: Option<Kind>| way_back::Write {
        path: path.into(),
        kind,
        mode: 0o644,
        link: None,
        replaces,
    };
    let mut plan = Plan {
        writes: vec![
            write("app/target", Kind::Dir, None),
            write("app/target/debug/x.o", Kind::File, None),
            write("app/new.log", Kind::File, None),
            write("app/src/new.rs", Kind::File, None),
            // A file the manifest listed comes back even when git would ignore it now.
            write("app/debug.log", Kind::File, Some(Kind::File)),
        ],
        ..Plan::default()
    };
    let ignored = keep_ignored_home(root.path(), &manifest, &mut plan).unwrap();
    // The outermost ignored paths: a file under an ignored folder goes with it.
    assert_eq!(ignored, ["app/new.log", "app/target"]);
    let kept: Vec<&str> = plan.writes.iter().map(|write| write.path.as_str()).collect();
    assert_eq!(kept, ["app/src/new.rs", "app/debug.log"]);
}

#[test]
fn detach_record_preserves_manual_names_and_disambiguates_shared_folders() {
    let record = |name: &str| Recorded {
        name: name.to_owned(),
        remote: "/remote/shared".into(),
        local: "/local/shared".into(),
        machine: None,
    };
    let manual = record("manual");
    assert_eq!(detach_record([manual.clone()].into_iter(), None).unwrap(), manual);
    let other = record("chat-page-key");
    let records = [manual.clone(), other.clone()];
    assert!(detach_record(records.clone().into_iter(), None).is_err());
    assert!(detach_record(records.clone().into_iter(), Some("chat-removing")).is_err());
    assert_eq!(detach_record(records.into_iter(), Some(&other.name)).unwrap(), other);
}

#[test]
fn detach_reports_server_cleanup_failure_without_losing_the_detached_state() {
    let detached = json!({"data": {"mark": "retained-edits", "was_mounted": true}});
    let failure = anyhow::anyhow!("permission denied").context("opening the registration lock");
    let answer = detached_answer(&detached, Err(failure));
    assert_eq!(answer["ok"], false);
    assert_eq!(answer["detached"], true);
    assert_eq!(answer["mark"], "retained-edits");
    assert_eq!(answer["was_mounted"], true);
    assert_eq!(answer["server_stopped"], false);
    assert_eq!(answer["error_code"], "projection.stop_failed");
    assert_eq!(
        answer["error"],
        "the folder detached, but its server could not be stopped: opening the registration lock: permission denied"
    );
}

#[test]
fn detach_distinguishes_stopping_its_server_from_leaving_a_replacement_running() {
    let detached = json!({"data": {"mark": "retained-edits", "was_mounted": false}});
    for stopped in [false, true] {
        let answer = detached_answer(&detached, Ok(stopped));
        assert_eq!(answer["ok"], true);
        assert_eq!(answer["detached"], true);
        assert_eq!(answer["server_stopped"], stopped);
        assert_eq!(answer["was_mounted"], false);
        assert!(answer.get("error").is_none());
    }
}

#[test]
fn files_come_over_in_bounded_batches_in_order() {
    let paths: Vec<String> = (0..10_000).map(|n| format!("f{n:05}")).collect();
    let runs = batches(&paths, |_| 1);
    assert_eq!(runs.iter().map(|run| run.len()).collect::<Vec<_>>(), [4096, 4096, 1808]);
    assert_eq!(runs.concat(), paths);

    // Bytes cut too, and a file past the byte bound goes alone rather than never.
    let paths: Vec<String> = ["a", "huge", "b", "c"].map(String::from).to_vec();
    let size = |path: &str| if path == "huge" { BATCH_BYTES * 2 } else { BATCH_BYTES / 2 };
    let runs = batches(&paths, size);
    assert_eq!(runs, [&paths[0..1], &paths[1..2], &paths[2..4]]);
    assert!(batches(&[], |_| 0).is_empty());
}

#[test]
fn a_folder_moved_more_than_once_comes_back_from_the_projection_it_serves_else_the_newest() {
    let record = |name: &str| Recorded {
        name: name.to_owned(),
        remote: "/remote/probe".into(),
        local: "/local/probe".into(),
        machine: None,
    };
    // A move whose machine was deleted before Bring Back left its record (oldest first here).
    let stale = record("chat-move-p153e26cb1e2512a6-18ecb371360a72a0");
    let newer = record("chat-move-p153e26cb1e2512a6-18ecd0aa00000000");
    let newest = record("chat-move-p153e26cb1e2512a6-18ecd5ff00000000");
    let all = vec![stale.clone(), newer.clone(), newest.clone()];
    assert_eq!(pick(all.clone(), None), Some(newest.clone()));
    assert_eq!(pick(all.clone(), Some(&newer.name)), Some(newer));
    assert_eq!(pick(all.clone(), Some("chat-move-gone")), Some(newest));
    assert_eq!(pick(vec![stale.clone()], None), Some(stale));
    assert_eq!(pick(Vec::new(), Some("x")), None);
}

#[test]
fn bring_back_uses_only_this_machines_projection_records() {
    let record = |name: &str, machine: Option<&str>| Recorded {
        name: name.to_owned(),
        remote: "/home/cmux/work/repo-6b77d9".into(),
        local: "/private/tmp/cml/repo".into(),
        machine: machine.map(str::to_owned),
    };
    // 2026-12-04: the records an earlier move to a since-deleted machine left, one from before records
    // named their machine; the chat now on machine "new" was copied there, not projected.
    let legacy = record("chat-move-p1d70602316aedee0-18ede56baaff8dc0", None);
    let gone = record("chat-move-p1d70602316aedee0-18ee02aba37128e0", Some("993114c5"));
    let all = vec![legacy.clone(), gone.clone()];
    assert!(
        of_machine(all.clone(), Some("new"), None).is_empty(),
        "the copy's pull, not a stale projection"
    );
    let own = record("chat-move-p1d70602316aedee0-18ee10000000000", Some("new"));
    let mut with_own = all.clone();
    with_own.push(own.clone());
    assert_eq!(of_machine(with_own, Some("new"), None), vec![own]);
    assert_eq!(
        of_machine(all.clone(), Some("new"), Some(&legacy.name)),
        vec![legacy],
        "its live server's"
    );
    assert_eq!(of_machine(all.clone(), None, None), all, "no machine id: every record, as before");
}

/// A machine link on a test socket: each accepted connection gets the next of `turns` (`None`:
/// closed without a word; `Some("")`: held silent past the dial's wait; else that answer line).
fn link_answering(
    turns: Vec<Option<&'static str>>,
) -> (tempfile::TempDir, PathBuf, std::thread::JoinHandle<usize>) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("link.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let served = std::thread::spawn(move || {
        let (mut accepted, mut held) = (0, Vec::new());
        for turn in turns {
            let Ok((stream, _)) = listener.accept() else { break };
            accepted += 1;
            let mut reader = BufReader::new(stream);
            let mut request = String::new();
            reader.read_line(&mut request).unwrap();
            let mut stream = reader.into_inner();
            match turn {
                None => drop(stream),
                Some("") => held.push(stream),
                Some(answer) => stream.write_all(format!("{answer}\n").as_bytes()).unwrap(),
            }
        }
        // A silent link stays open past every dial's wait, never closed under it.
        if !held.is_empty() {
            std::thread::sleep(Duration::from_millis(500));
        }
        accepted
    });
    (dir, socket, served)
}

const QUICK: Patience =
    Patience { pauses: &[Duration::from_millis(10), Duration::from_millis(10)], silent_again: 1 };
const QUICK_MARK: Patience =
    Patience { pauses: &[Duration::from_millis(10), Duration::from_millis(10)], silent_again: 0 };

#[test]
fn a_link_that_closes_without_a_word_is_asked_again_and_its_answer_taken() {
    // 2026-12-05, Leo's window: "Couldn't copy the folder back from move-latency-15055: the
    // machine answered "": EOF while parsing a value at line 1 column 0" while the machine woke.
    let (_dir, socket, served) = link_answering(vec![None, Some(r#"{"id":1,"ok":true}"#)]);
    let line = json!({"cmd": "projection.layer", "name": "n"});
    let (answer, _) = dial_raw(&socket, &line, &[], Duration::from_secs(5), &QUICK).unwrap();
    assert_eq!(field(&answer, "/ok"), &json!(true));
    assert_eq!(served.join().unwrap(), 2);
}

#[test]
fn a_link_that_never_answers_names_that_and_every_ask_never_an_empty_parse() {
    let (_dir, socket, served) = link_answering(vec![None, None, None]);
    let line = json!({"cmd": "projection.layer", "name": "n"});
    let error = dial_raw(&socket, &line, &[], Duration::from_secs(5), &QUICK).unwrap_err();
    let text = format!("{error:#}");
    assert!(text.contains("closed the link without answering"), "{text}");
    assert!(text.contains("asked 3 times"), "{text}");
    assert!(!text.contains("EOF while parsing"), "{text}");
    assert_eq!(served.join().unwrap(), 3);
}

#[test]
fn a_silent_wait_is_named_as_a_wait_not_as_os_error_35() {
    // 2026-12-05: "Couldn't copy the folder back from move-latency-15055: Resource temporarily
    // unavailable (os error 35)": a socket read past its timeout is WouldBlock on macOS.
    let (_dir, socket, served) = link_answering(vec![Some(""), Some(r#"{"id":1,"ok":true}"#)]);
    let line = json!({"cmd": "projection.files", "name": "n"});
    let (answer, _) = dial_raw(&socket, &line, &[], Duration::from_millis(100), &QUICK).unwrap();
    assert_eq!(field(&answer, "/ok"), &json!(true), "a read is asked once more");
    assert_eq!(served.join().unwrap(), 2);

    let (_dir, socket, served) = link_answering(vec![Some("")]);
    let line = json!({"cmd": "projection.brought_back", "name": "n", "mark": "m"});
    let error = dial_raw(&socket, &line, &[], Duration::from_millis(100), &QUICK_MARK).unwrap_err();
    let text = format!("{error:#}");
    assert!(text.contains("did not answer within 100ms"), "{text}");
    assert!(!text.contains("os error"), "{text}");
    assert_eq!(served.join().unwrap(), 1, "a mark is never sent twice after a silent wait");
}

#[test]
fn a_link_not_up_is_asked_again_then_named() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("absent.sock");
    let line = json!({"cmd": "projection.layer", "name": "n"});
    let error = dial_raw(&socket, &line, &[], Duration::from_secs(1), &QUICK).unwrap_err();
    let text = format!("{error:#}");
    assert!(text.contains("link at") && text.contains("is not up"), "{text}");
    assert!(text.contains("asked 3 times"), "{text}");
}

/// A stream that hands out `turns` in order: bytes (at most what the read asks), an error, or
/// (when spent) the end.
struct Scripted(std::collections::VecDeque<Result<Vec<u8>, std::io::ErrorKind>>);

impl std::io::Read for Scripted {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self.0.pop_front() {
            None => Ok(0),
            Some(Err(kind)) => Err(kind.into()),
            Some(Ok(mut bytes)) => {
                let n = bytes.len().min(buf.len());
                if n < bytes.len() {
                    self.0.push_front(Ok(bytes.split_off(n)));
                }
                buf[..n].copy_from_slice(&bytes);
                Ok(n)
            }
        }
    }
}

fn steady(turns: Vec<Result<Vec<u8>, std::io::ErrorKind>>, wait: Duration) -> Steady<Scripted> {
    Steady { inner: Scripted(turns.into()), wait }
}

#[test]
fn a_listing_that_comes_in_pieces_is_read_whole() {
    use std::io::ErrorKind::Interrupted;
    let mut reader = steady(
        vec![Ok(b"ab".to_vec()), Err(Interrupted), Ok(b"c".to_vec()), Ok(b"defgh".to_vec())],
        Duration::from_secs(5),
    );
    assert_eq!(body(&mut reader, 6, "listing").unwrap(), b"abcdef");
    assert_eq!(body(&mut reader, 2, "pruned list").unwrap(), b"gh", "the rest stays readable");
}

#[test]
fn a_read_that_would_block_is_read_again_and_only_a_whole_silent_wait_fails_in_words() {
    use std::io::ErrorKind::{TimedOut, WouldBlock};
    let mut reader = steady(
        vec![Ok(b"ab".to_vec()), Err(WouldBlock), Err(WouldBlock), Ok(b"cd".to_vec())],
        Duration::from_secs(5),
    );
    assert_eq!(body(&mut reader, 4, "listing").unwrap(), b"abcd");

    let silent = vec![Ok(b"ab".to_vec())]
        .into_iter()
        .chain(std::iter::repeat_n(Err(WouldBlock), 1000))
        .collect();
    let mut reader = steady(silent, Duration::from_millis(60));
    let error = format!("{:#}", body(&mut reader, 4, "listing").unwrap_err());
    assert!(error.contains("went silent for 60ms in the middle of its answer"), "{error}");
    assert!(!error.contains("os error"), "{error}");
    let mut reader = steady(vec![Err(TimedOut); 1000], Duration::from_millis(60));
    let files = tempfile::tempdir().unwrap();
    let error = layer::receive_files(&mut reader, &["a".to_owned()], files.path(), 64)
        .map_err(|error| broke_off(error, "files"))
        .unwrap_err();
    assert!(format!("{error:#}").contains("the machine's files broke off"), "{error:#}");
}

#[test]
fn a_stream_that_ends_early_is_named_never_taken_as_a_shorter_copy() {
    let mut reader = steady(vec![Ok(b"abc".to_vec())], Duration::from_secs(5));
    let error = body(&mut reader, 6, "listing").unwrap_err().to_string();
    assert!(error.contains("listing ended early (3 of 6 bytes)"), "{error}");

    // One whole file, then the stream ends inside the second file's length.
    let mut stream = 2u64.to_le_bytes().to_vec();
    stream.extend_from_slice(b"hi");
    stream.extend_from_slice(&[5, 0, 0]);
    let mut reader = steady(vec![Ok(stream)], Duration::from_secs(5));
    let files = tempfile::tempdir().unwrap();
    let paths = ["a".to_owned(), "b".to_owned()];
    let error = layer::receive_files(&mut reader, &paths, files.path(), 64)
        .map_err(|error| broke_off(error, "files"))
        .unwrap_err()
        .to_string();
    assert_eq!(error, "the machine's files ended early; nothing changed here");

    // The stream ends inside a file's bytes.
    let mut stream = 4u64.to_le_bytes().to_vec();
    stream.extend_from_slice(b"hi");
    let mut reader = steady(vec![Ok(stream)], Duration::from_secs(5));
    let files = tempfile::tempdir().unwrap();
    let error = layer::receive_files(&mut reader, &paths[..1], files.path(), 64)
        .map_err(|error| broke_off(error, "files"))
        .unwrap_err();
    assert!(format!("{error:#}").contains("the stream ended inside a"), "{error:#}");
}

#[test]
fn a_silent_machine_ends_a_pull_at_its_deadline_not_at_answer_wait() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("link.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    // Takes the request and never answers (a hung-up machine link).
    let holder = std::thread::spawn(move || {
        let kept: Vec<_> = listener.incoming().take(3).flatten().collect();
        std::thread::sleep(Duration::from_secs(3));
        drop(kept);
    });
    PULL_DEADLINE.with(|d| d.set(Some(Instant::now() + Duration::from_millis(600))));
    let began = Instant::now();
    let error =
        dial_raw(&socket, &json!({"cmd": "projection.layer"}), &[], ANSWER_WAIT, &BRING_BACK_READ)
            .unwrap_err()
            .to_string();
    PULL_DEADLINE.with(|d| d.set(None));
    assert!(began.elapsed() < Duration::from_secs(5), "took {:?}", began.elapsed());
    assert!(error.contains("Bring Back stopped") || error.contains("did not answer"), "{error}");
    drop(holder);
}

#[test]
fn no_deadline_means_no_cap() {
    PULL_DEADLINE.with(|d| d.set(None));
    assert!(left_of_pull().unwrap().is_none());
    PULL_DEADLINE.with(|d| d.set(Some(Instant::now() - Duration::from_secs(1))));
    assert!(left_of_pull().unwrap_err().to_string().contains("nothing changed here"));
    PULL_DEADLINE.with(|d| d.set(None));
}
