use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::time::Duration;

use serde_json::json;

use super::agent_home_pull::{
    Job, Outcome, TOKEN_ENV, Waited, argv, check_ask, note_for, reply_for, run,
};

fn job(bin: PathBuf, bound: Duration) -> Job {
    Job {
        origin: "https://platform.test".into(),
        token: "vm-bearer-secret".into(),
        bin,
        user: "cmux".into(),
        bound,
    }
}

/// A stand-in `cmux` that writes its argv and bearer beside itself, then runs `body`.
fn fake_cmux(dir: &tempfile::TempDir, body: &str) -> PathBuf {
    let bin = dir.path().join("cmux");
    let out = dir.path().join("seen");
    std::fs::write(
        &bin,
        format!(
            "#!/bin/sh\nprintf '%s\\n' \"$*\" \"${TOKEN_ENV}\" > '{}'\n{body}\n",
            out.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    bin
}

#[test]
fn the_ask_takes_no_fields() {
    assert!(check_ask(&json!({})).is_ok());
    assert!(check_ask(&json!(null)).is_ok());
    assert!(check_ask(&json!({"head": "https://evil.test"})).is_err());
    assert!(check_ask(&json!({"user": "root"})).is_err());
}

#[test]
fn the_pull_names_the_platform_and_work_user_and_never_the_bearer() {
    let job = job(PathBuf::from("/opt/cmux/current/bin/cmux"), Duration::from_secs(5));
    let args = argv(&job);
    assert_eq!(
        args,
        ["link", "memory", "pull", "--head", "https://platform.test", "--user", "cmux"]
    );
    assert!(!args.iter().any(|a| a.contains("secret")));
}

#[test]
fn only_exit_one_refuses_the_start() {
    assert_eq!(reply_for(&Outcome::Exited(0), 12), json!({"ok": true, "exit": 0, "ms": 12}));
    let revoked = reply_for(&Outcome::Exited(1), 3);
    assert_eq!(revoked["refuse"], json!(true));
    assert_eq!(revoked["code"], json!("agent_home.not_cleared"));
    for outcome in [Outcome::Exited(2), Outcome::Signaled, Outcome::TimedOut, Outcome::NotStarted] {
        let reply = reply_for(&outcome, 5);
        assert_eq!(
            (reply["ok"].clone(), reply["refuse"].clone()),
            (json!(false), json!(false)),
            "{outcome:?}"
        );
    }
}

#[test]
fn runs_the_pull_with_the_bearer_in_its_env() {
    let dir = tempfile::tempdir().unwrap();
    let bin = fake_cmux(&dir, "exit 0");
    let (outcome, _, _) = run(&job(bin, Duration::from_secs(5)));
    assert_eq!(outcome, Outcome::Exited(0));
    let seen = std::fs::read_to_string(dir.path().join("seen")).unwrap();
    assert_eq!(
        seen,
        "link memory pull --head https://platform.test --user cmux\nvm-bearer-secret\n"
    );
}

#[test]
fn reports_the_pulls_exit() {
    let dir = tempfile::tempdir().unwrap();
    let bin = fake_cmux(&dir, "echo 'could not clear claude/CLAUDE.md' >&2; exit 1");
    let (outcome, ms, tail) = run(&job(bin, Duration::from_secs(5)));
    assert_eq!(outcome, Outcome::Exited(1));
    assert!(tail.contains("could not clear"));
    assert!(note_for(&outcome, ms, &tail).contains("Exited(1)"));
}

#[test]
fn stops_a_pull_past_its_bound() {
    let dir = tempfile::tempdir().unwrap();
    let bin = fake_cmux(&dir, "exec sleep 30");
    let started = std::time::Instant::now();
    let (outcome, ms, _) = run(&job(bin, Duration::from_millis(200)));
    assert_eq!(outcome, Outcome::TimedOut);
    assert!(started.elapsed() < Duration::from_secs(5), "took {ms} ms");
}

#[test]
fn a_missing_binary_does_not_start() {
    let (outcome, _, _) = run(&job(PathBuf::from("/nonexistent/cmux"), Duration::from_secs(1)));
    assert_eq!(outcome, Outcome::NotStarted);
}

#[test]
fn the_journal_line_drops_a_credential_looking_line() {
    let note = note_for(&Outcome::Exited(2), 4, "bad\nAuthorization: Bearer abc\nok");
    assert!(!note.contains("Bearer"));
    assert!(note.contains("bad | ok"));
}

#[test]
fn the_reply_names_the_queue_wait_and_the_mint() {
    let waited = Waited { queued_ms: 1100, mint_ms: 40 };
    assert_eq!(
        waited.noted(reply_for(&Outcome::Exited(0), 859)),
        json!({"ok": true, "exit": 0, "ms": 859, "queued_ms": 1100, "mint_ms": 40})
    );
    let revoked = waited.noted(reply_for(&Outcome::Exited(1), 3));
    assert_eq!(revoked["refuse"], json!(true));
    assert_eq!(revoked["queued_ms"], json!(1100));
    let queued = std::time::Instant::now() - Duration::from_millis(30);
    let since = Waited::since(queued);
    assert!(since.queued_ms >= 30 && since.mint_ms == 0, "{since:?}");
    assert!(since.minted(std::time::Instant::now()).mint_ms < 1_000);
}

mod bind_pull {
    use std::io::{BufRead, BufReader};
    use std::os::unix::net::UnixStream;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::{Duration, Instant};

    use serde_json::Value;

    use super::job;
    use crate::cloud::agent_home_pull::{Outcome, Pulls, Waited, answer, start_with_for_tests};
    use crate::cloud::github_minter::Stop;

    fn slow_ok(_: &super::Job) -> (Outcome, u64, String) {
        std::thread::sleep(Duration::from_millis(300));
        (Outcome::Exited(0), 300, String::new())
    }

    fn revoked(_: &super::Job) -> (Outcome, u64, String) {
        (Outcome::Exited(1), 2, String::new())
    }

    fn a_job() -> super::Job {
        job("/nonexistent/cmux".into(), Duration::from_secs(5))
    }

    fn settle(pulls: &Pulls) {
        assert!(pulls.wait(Duration::from_secs(5)).is_some());
    }

    #[test]
    fn a_start_during_the_bind_pull_waits_for_it_and_starts_no_second() {
        static RUNS: AtomicUsize = AtomicUsize::new(0);
        fn counted(job: &super::Job) -> (Outcome, u64, String) {
            RUNS.fetch_add(1, Ordering::SeqCst);
            slow_ok(job)
        }
        let pulls = Arc::new(Pulls::default());
        assert!(start_with_for_tests(&pulls, a_job(), counted));
        // The start's ask: one runs, so this starts nothing.
        assert!(start_with_for_tests(&pulls, a_job(), counted));
        let ran = pulls.wait(Duration::from_secs(5)).expect("the bind's pull ends");
        assert_eq!(ran.outcome, Outcome::Exited(0));
        assert_eq!(RUNS.load(Ordering::SeqCst), 1);
    }

    fn fast_ok(_: &super::Job) -> (Outcome, u64, String) {
        (Outcome::Exited(0), 40, String::new())
    }

    /// A pull as slow as a cold one (bearer mint plus platform read, 3.6 s on a warm machine idle
    /// past 120 s in cmux#73990).
    fn cold_ok(_: &super::Job) -> (Outcome, u64, String) {
        std::thread::sleep(Duration::from_secs(3));
        (Outcome::Exited(0), 3_000, String::new())
    }

    fn failed(_: &super::Job) -> (Outcome, u64, String) {
        (Outcome::TimedOut, 5_000, String::new())
    }

    /// A finished good pull of `who`.
    fn pulled_good(who: &str) -> Arc<Pulls> {
        let pulls = Arc::new(Pulls::default());
        pulls.bind(who);
        start_with_for_tests(&pulls, a_job(), fast_ok);
        settle(&pulls);
        pulls
    }

    #[test]
    fn a_good_pull_answers_every_start_after_it_not_one() {
        let pulls = pulled_good("team/a");
        assert!(pulls.last_good().is_some());
        assert!(pulls.last_good().is_some(), "kept, not taken");
    }

    #[test]
    fn a_pull_that_left_revoked_files_never_answers_a_start() {
        let pulls = Arc::new(Pulls::default());
        start_with_for_tests(&pulls, a_job(), revoked);
        settle(&pulls);
        assert!(pulls.last_good().is_none());
    }

    #[test]
    fn a_good_pull_answers_no_start_after_a_later_pull_left_revoked_files() {
        let pulls = pulled_good("team/a");
        start_with_for_tests(&pulls, a_job(), revoked);
        settle(&pulls);
        assert!(pulls.last_good().is_none());
    }

    #[test]
    fn a_failed_pull_after_a_good_one_keeps_the_good_one() {
        // A timed-out pull left each file whole (part file, then rename): the home is the good
        // pull's, or newer.
        let pulls = pulled_good("team/a");
        start_with_for_tests(&pulls, a_job(), failed);
        settle(&pulls);
        assert_eq!(pulls.last_good().map(|ran| ran.outcome), Some(Outcome::Exited(0)));
    }

    #[test]
    fn a_bind_of_the_same_person_keeps_their_good_pull() {
        let pulls = pulled_good("team/a");
        pulls.bind("team/a");
        assert!(pulls.last_good().is_some());
    }

    #[test]
    fn a_bind_of_someone_else_forgets_the_good_pull() {
        let pulls = pulled_good("team/a");
        pulls.bind("team/b");
        assert!(pulls.last_good().is_none());
    }

    #[test]
    fn a_pull_of_the_person_before_lands_nowhere() {
        let pulls = Arc::new(Pulls::default());
        pulls.bind("team/a");
        start_with_for_tests(&pulls, a_job(), slow_ok);
        pulls.bind("team/b");
        std::thread::sleep(Duration::from_millis(700));
        assert!(pulls.last_good().is_none());
        assert!(pulls.wait(Duration::ZERO).is_none(), "no pull of team/b ended");
    }

    fn ask(pulls: &Arc<Pulls>) -> (Value, Duration) {
        let (ours, theirs) = UnixStream::pair().unwrap();
        let t0 = Instant::now();
        let write = |s: &mut UnixStream, v: &Value| {
            use std::io::Write;
            writeln!(s, "{v}")
        };
        // The pull binary is missing, so a pull this ask starts ends NotStarted at once.
        answer(pulls, a_job(), Waited::default(), theirs, Arc::new(Stop::default()), |_| {}, write);
        let mut line = String::new();
        BufReader::new(ours).read_line(&mut line).unwrap();
        (serde_json::from_str(&line).unwrap(), t0.elapsed())
    }

    #[test]
    fn a_start_after_the_bind_pull_is_answered_at_once_and_a_new_pull_runs_behind_it() {
        let pulls = Arc::new(Pulls::default());
        start_with_for_tests(&pulls, a_job(), slow_ok);
        settle(&pulls);
        let (reply, took) = ask(&pulls);
        assert_eq!(reply["ok"], Value::Bool(true), "{reply}");
        assert_eq!(reply["prefetched"], Value::Bool(true), "{reply}");
        assert!(took < Duration::from_millis(250), "{took:?}");
        // The pull behind it ran (here: the missing binary, NotStarted).
        let behind = pulls.wait(Duration::from_secs(5)).expect("the pull behind it ends");
        assert_eq!(behind.outcome, Outcome::NotStarted);
        // The next start is answered at once too: the home on disk is still the good pull's.
        let (again, took) = ask(&pulls);
        assert_eq!(again["prefetched"], Value::Bool(true), "{again}");
        assert!(took < Duration::from_millis(250), "{took:?}");
    }

    /// The budget guard (cmux#73990): a machine whose person has a good home on disk never makes
    /// a start wait for a pull, even one running as slow as a cold one, however old that home is.
    #[test]
    fn a_start_with_a_good_home_never_waits_for_a_slow_pull() {
        static RUNS: AtomicUsize = AtomicUsize::new(0);
        fn counted_cold(job: &super::Job) -> (Outcome, u64, String) {
            RUNS.fetch_add(1, Ordering::SeqCst);
            cold_ok(job)
        }
        let pulls = pulled_good("team/a");
        // A pull runs now (the bind's again, or the one behind the start before).
        assert!(start_with_for_tests(&pulls, a_job(), counted_cold));
        let (reply, took) = ask(&pulls);
        assert_eq!(reply["ok"], Value::Bool(true), "{reply}");
        assert_eq!(reply["prefetched"], Value::Bool(true), "{reply}");
        assert!(reply["age_ms"].as_u64().is_some(), "{reply}");
        assert!(took < Duration::from_millis(250), "the start waited {took:?} for a pull");
        // The pull running already is the one behind this start: no second one.
        let _ = pulls.wait(Duration::from_secs(5));
        assert_eq!(RUNS.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn a_start_with_no_bind_pull_runs_its_own_as_before() {
        let pulls = Arc::new(Pulls::default());
        let (reply, _) = ask(&pulls);
        assert_eq!(reply["code"], Value::String("agent_home.unavailable".into()), "{reply}");
        assert!(reply.get("prefetched").is_none(), "{reply}");
    }

    #[test]
    fn a_start_during_the_bind_pull_gets_its_answer() {
        let pulls = Arc::new(Pulls::default());
        start_with_for_tests(&pulls, a_job(), slow_ok);
        let (reply, took) = ask(&pulls);
        assert_eq!(reply["ok"], Value::Bool(true), "{reply}");
        assert_eq!(reply["ms"], Value::from(300), "{reply}");
        assert!(took < Duration::from_secs(3), "{took:?}");
    }
}

mod minter {
    use std::io::{BufRead, BufReader};
    use std::os::unix::net::UnixStream;
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use serde_json::Value;

    use crate::cloud::agent_home_pull::{Outcome, start_with_for_tests};
    use crate::cloud::client::Http;
    use crate::cloud::github_minter::{Ask, Minter};

    struct NoHttp;

    impl Http for NoHttp {
        fn post(&self, _: &str, _: &Value, _: Option<&str>) -> Result<(u16, Value), String> {
            Err("no network in this test".into())
        }
    }

    fn good(_: &super::Job) -> (Outcome, u64, String) {
        (Outcome::Exited(0), 40, String::new())
    }

    fn ask_home(minter: &Minter<NoHttp>) -> (Value, Duration) {
        let (ours, theirs) = UnixStream::pair().unwrap();
        ours.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let t0 = Instant::now();
        minter.ask(Ask::AgentHomePull(Ok(())), theirs);
        let mut line = String::new();
        BufReader::new(ours).read_line(&mut line).unwrap();
        (serde_json::from_str(&line).unwrap(), t0.elapsed())
    }

    /// With a good pull, the start's ask is answered before the minter's queue, with no bearer:
    /// this minter was never bound, so a queued ask would be refused `vm.unbound`.
    #[test]
    fn the_minter_answers_a_start_from_the_last_good_pull_without_its_queue_or_a_bearer() {
        let minter: Minter<NoHttp> = Minter::spawn(|| 0, |_| {}, Arc::default()).unwrap();
        let (unbound, _) = ask_home(&minter);
        assert_eq!(unbound["error"]["code"], "vm.unbound", "{unbound}");
        let pulls = minter.home_pulls();
        start_with_for_tests(
            pulls,
            super::job("/nonexistent/cmux".into(), Duration::from_secs(5)),
            good,
        );
        assert!(pulls.wait(Duration::from_secs(5)).is_some());
        let (reply, took) = ask_home(&minter);
        assert_eq!(reply["ok"], Value::Bool(true), "{reply}");
        assert_eq!(reply["prefetched"], Value::Bool(true), "{reply}");
        assert!(took < Duration::from_millis(250), "{took:?}");
    }
}
