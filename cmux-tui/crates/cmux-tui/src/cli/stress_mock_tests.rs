use super::target::{Target, profile_toml};
use super::*;
use std::path::Path;

#[test]
fn defaults_are_500_chats_over_8_groups_at_two_turns_a_second() {
    let o = parse_for_test(&["seed", "--tag", "ios-next"]).expect("parses");
    assert_eq!((o.count, o.groups, o.rate, o.active), (500, 8, 2.0, 80));
    let o = parse_for_test(&[
        "run",
        "--tag",
        "ios-next",
        "--rate",
        "5",
        "--active",
        "200",
        "--seconds",
        "60",
        "--json",
    ])
    .expect("parses");
    assert_eq!((o.rate, o.active, o.seconds, o.json), (5.0, 200, Some(60), true));
    assert_eq!((o.terminals, o.browsers), (0, 0), "chats only unless asked");
    let o = parse_for_test(&["seed", "--tag", "ios-next", "--terminals", "32", "--browsers", "16"])
        .expect("parses");
    assert_eq!((o.terminals, o.browsers), (32, 16));
}

#[test]
fn bad_command_lines_are_refused() {
    for args in [
        vec![],
        vec!["seed"],
        vec!["explode", "--tag", "x"],
        vec!["seed", "--tag", "x", "--count", "lots"],
        vec!["run", "--tag", "x", "--rate", "0"],
        vec!["run", "--tag", "x", "--rate", "-1"],
        vec!["seed", "--tag", "x", "--count", "5000"],
        vec!["seed", "--tag", "x", "--bogus", "1"],
        vec!["seed", "--tag"],
        vec!["seed", "--tag", "x", "--terminals", "201"],
        vec!["seed", "--tag", "x", "--browsers", "101"],
    ] {
        assert!(parse_for_test(&args).is_err(), "{args:?} parsed");
    }
}

#[test]
fn a_dev_tag_targets_only_that_builds_own_sockets() {
    let home = Path::new("/Users/p");
    let t = Target::of_tag("ios-next", home).expect("a DEV tag");
    assert_eq!(t.bundle_id, "com.cmuxterm.app.debug.ios.next");
    assert_eq!(t.acpmux_home, home.join(".acpmux/builds/com.cmuxterm.app.debug.ios.next"));
    assert_eq!(t.acpmux_socket, t.acpmux_home.join("acpmux.sock"));
    assert_eq!(t.app_socket, Path::new("/tmp/cmux-debug-ios-next.sock"));
    assert_eq!(t.app_session, "cmux-app-ios-next");
    assert!(t.profile_file().starts_with(&t.acpmux_home));
    assert!(t.state_file().starts_with(&t.acpmux_home));
}

#[test]
fn shipped_channels_and_odd_tags_are_refused() {
    let home = Path::new("/Users/p");
    for tag in ["nightly", "rc", "staging", "cmux-next", "", "Ios Next", "ios_next", "--"] {
        assert!(Target::of_tag(tag, home).is_err(), "{tag:?} was a target");
    }
}

#[test]
fn the_profile_runs_the_mock_as_codex_with_its_knobs() {
    let text = profile_toml(Path::new("/opt/m \"x\"/cmux-mock-codex"), 2.5, 90, Path::new("/s"));
    let v: toml::Value = toml::from_str(&text).expect("valid TOML");
    // Codex's own id and the found Codex's words: no name, icon or family that a UI could tell.
    assert_eq!(v["id"].as_str(), Some("codex"));
    assert_eq!(v["description"].as_str(), Some("Codex through codex app-server, in process"));
    let keys: Vec<&str> =
        v.as_table().map(|t| t.keys().map(String::as_str).collect()).unwrap_or_default();
    assert_eq!(keys, ["args", "command", "description", "env", "id"]);
    assert_eq!(v["command"].as_str(), Some("/opt/m \"x\"/cmux-mock-codex"));
    assert_eq!(v["args"][0].as_str(), Some("app-server"));
    assert_eq!(v["env"]["CODEX_PATH"].as_str(), Some("/opt/m \"x\"/cmux-mock-codex"));
    assert_eq!(v["env"]["CMUX_MOCK_CODEX_SPEED"].as_str(), Some("2.5"));
    assert_eq!(v["env"]["CMUX_MOCK_CODEX_APPROVAL_TIMEOUT_S"].as_str(), Some("90"));
    assert_eq!(v["env"]["CMUX_MOCK_CODEX_SCRATCH"].as_str(), Some("/s"));
    // acpmux runs it through its Codex bridge, as it runs `codex app-server`.
    let argv = vec![v["command"].as_str().unwrap_or_default().to_owned(), "app-server".to_owned()];
    assert!(acpmux::codex_app_server::is_profile_launch(&argv));
}

#[test]
fn the_mock_must_be_named_like_codex() {
    let dir = std::env::temp_dir().join(format!("stress-mock-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("dir");
    let wrong = dir.join("mock-agent");
    std::fs::write(&wrong, "").expect("write");
    assert!(target::mock_binary(Some(&wrong)).is_err());
    let right = dir.join("cmux-mock-codex");
    std::fs::write(&right, "").expect("write");
    assert!(target::mock_binary(Some(&right)).is_ok());
    assert!(target::mock_binary(Some(&dir.join("missing-codex"))).is_err());
    // A renamed real Codex is named like Codex too, and is no mock (review of #73936).
    let renamed = dir.join("cmux-codex");
    std::fs::write(&renamed, "").expect("write");
    assert!(target::mock_binary(Some(&renamed)).is_err());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn acpmux_loads_the_profile_as_a_codex_harness() {
    use acpmux::config::profiles::{ProfileSource, parse_profile_toml};
    let text = profile_toml(Path::new("/opt/bin/cmux-mock-codex"), 1.0, 120, Path::new("/s"));
    let path = Path::new("/h/harnesses/codex.toml");
    let (id, profile, _meta, warnings) =
        parse_profile_toml(&text, path, Some("codex"), ProfileSource::UserFile)
            .expect("acpmux accepts it");
    assert_eq!(id, "codex");
    assert_eq!(profile.argv, ["/opt/bin/cmux-mock-codex", "app-server"]);
    assert_eq!(profile.env.get("CMUX_MOCK_CODEX_SPEED").map(String::as_str), Some("1"));
    assert!(warnings.is_empty(), "{warnings:?}");
}

/// Incident 2026-12-04 02:11Z: with the stress profile installed, acpmux titled each seeded chat
/// with the person's real Codex (the `codex` on PATH, through their model route), because the
/// mock's name is not exactly `codex` and the profile set no `CODEX_PATH`. Every program acpmux
/// resolves for the stress profile's completions must be the mock, even where a real `codex` is
/// installed.
#[test]
fn no_completion_for_the_stress_profile_can_run_a_real_codex() {
    use acpmux::complete::recipes::{self, Folders, Recipe};
    use acpmux::config::profiles::{ProfileSource, parse_profile_toml};
    let mock = "/opt/bin/cmux-mock-codex";
    let text = profile_toml(Path::new(mock), 1.0, 120, Path::new("/s"));
    let (id, profile, _meta, _warnings) = parse_profile_toml(
        &text,
        Path::new("/h/harnesses/codex.toml"),
        Some("codex"),
        ProfileSource::UserFile,
    )
    .expect("acpmux accepts it");
    // A login PATH where every CLI is really installed: a PATH lookup is a real program.
    let real = |bin: &str| Some(format!("/usr/local/bin/{bin}"));
    let none = |_: &str| None;
    let recipe = recipes::recipe_for(&id, &profile).expect("a completion recipe");
    assert_eq!(recipe, Recipe::Codex, "titles and task names run `codex exec`");
    for which in [&real as &dyn Fn(&str) -> Option<String>, &none] {
        let (program, prefix) =
            recipes::program(recipe, &profile, &profile.env, which).expect("the mock is there");
        assert_eq!((program.as_str(), prefix.len()), (mock, 0), "the completion's program");
    }
    // The other recipes take the profile's own program, the mock. (Pi's alone looks `pi` up on
    // PATH, and only a `pi` family profile gets it: the rig seeds no other harness.)
    for other in [Recipe::Claude, Recipe::OpenCode, Recipe::Omp, Recipe::Grok] {
        let program = recipes::program(other, &profile, &profile.env, &real).map(|(p, _)| p);
        assert_eq!(program.as_deref(), Some(mock), "{other:?}");
    }
    // The run itself, with the person's Codex config overrides added after `exec`.
    let dir = std::env::temp_dir();
    let (program, prefix) = recipes::program(recipe, &profile, &profile.env, &real).expect("mock");
    let run = recipes::invocation(
        recipe,
        program,
        prefix,
        Some("gpt-x"),
        Folders { cwd: &dir, run: &dir },
    )
    .with_codex_overrides(&["model_provider=\"route\"".to_owned()]);
    assert_eq!(run.program, mock);
    // The mock answers that command line as `codex exec`, into the file acpmux reads.
    match cmux_mock_codex::command(&run.args) {
        cmux_mock_codex::Command::Exec(rest) => assert_eq!(
            cmux_mock_codex::exec::Exec::parse(&rest).output_last_message,
            run.output_file,
            "{:?}",
            run.args
        ),
        other => panic!("the mock reads {:?} as {other:?}", run.args),
    }
    // The live model list, login status, usage reads, the cmux MCP check and the chat launch read
    // `CODEX_PATH` before any `codex` on PATH: it names the mock.
    assert_eq!(profile.env.get("CODEX_PATH").map(String::as_str), Some(mock));
}

#[test]
fn seeding_sets_the_builds_own_codex_aside_and_clear_puts_it_back() {
    let home = short_home("home");
    let t = Target::of_tag("ios-next", &home).expect("a DEV tag");
    let path = t.profile_file();
    std::fs::create_dir_all(path.parent().expect("dir")).expect("dir");
    std::fs::write(&path, "id = \"codex\"\ncommand = \"/usr/local/bin/codex\"\n").expect("write");
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    t.write_profile(mock, 1.0, 120, false).expect("seed's profile");
    assert!(std::fs::read_to_string(&path).unwrap_or_default().contains("cmux-mock-codex"));
    // A second seed keeps the build's own profile where it was set aside.
    t.write_profile(mock, 2.0, 120, false).expect("again");
    assert!(
        std::fs::read_to_string(t.set_aside_file())
            .unwrap_or_default()
            .contains("/usr/local/bin/codex")
    );
    t.restore_profile().expect("clear's restore");
    assert_eq!(
        std::fs::read_to_string(&path).unwrap_or_default(),
        "id = \"codex\"\ncommand = \"/usr/local/bin/codex\"\n"
    );
    assert!(!t.set_aside_file().exists());
    // A profile the person added while seeded, beside the one set aside: the next seed stops
    // rather than write over either (review of #73936), and clear leaves both.
    t.write_profile(mock, 1.0, 120, false).expect("seed");
    std::fs::write(&path, "id = \"codex\"\ncommand = \"/opt/new/codex\"\n").expect("added");
    assert!(t.write_profile(mock, 1.0, 120, false).is_err());
    assert!(std::fs::read_to_string(&path).unwrap_or_default().contains("/opt/new/codex"));
    assert!(
        std::fs::read_to_string(t.set_aside_file())
            .unwrap_or_default()
            .contains("/usr/local/bin/codex")
    );
    t.restore_profile().expect("clear");
    assert!(std::fs::read_to_string(&path).unwrap_or_default().contains("/opt/new/codex"));
    std::fs::remove_file(t.set_aside_file()).expect("rm aside");
    // With none to put back, clear leaves no codex profile at all (acpmux finds Codex again).
    std::fs::remove_file(&path).expect("rm");
    t.write_profile(mock, 1.0, 120, false).expect("seed");
    t.restore_profile().expect("clear");
    assert!(!path.exists());
    // Every other name of Codex the seed took is gone after clear too.
    for id in plan::CODEX_NAMES {
        assert!(!t.profile_file_for(id).exists(), "{id}");
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// 2026-12-04 04:42Z: with only `codex` replaced, the DEV daemon's live model list ran the
/// person's real Codex as `codex-app-server` and `codex-acp`, the names acpmux discovery gives it
/// beside `codex`. Every harness discovery makes of an installed Codex (or its ACP adapter) must be
/// one the seed replaces, and acpmux must load each replacement as the mock under that name.
#[test]
fn the_seed_replaces_every_name_acpmux_gives_codex() {
    let installed = |bin: &str| Some(format!("/usr/local/bin/{bin}"));
    let found = acpmux::config::discover_harnesses_from(None, &installed);
    let codex: Vec<&String> = found
        .iter()
        .filter(|(_, p)| {
            p.argv
                .first()
                .and_then(|a| Path::new(a).file_name())
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("codex"))
        })
        .map(|(name, _)| name)
        .collect();
    assert!(codex.iter().any(|n| *n == "codex"), "{codex:?}");
    for name in &codex {
        assert!(
            plan::CODEX_NAMES.contains(&name.as_str()),
            "{name} runs Codex and the seed leaves it"
        );
    }

    let home = short_home("names");
    let t = Target::of_tag("ios-next", &home).expect("a DEV tag");
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    t.write_profile(mock, 1.0, 120, false).expect("seed's profiles");
    let loaded = acpmux::config::profiles::load(&acpmux::config::profiles::ProfileSources {
        user_dir: t.profile_file().parent().map(Path::to_path_buf),
        ..Default::default()
    });
    for id in plan::CODEX_NAMES {
        let (profile, _) = loaded.profiles.get(id).unwrap_or_else(|| panic!("{id} loads"));
        assert_eq!(profile.argv, [mock.to_string_lossy().as_ref(), "app-server"], "{id}");
        assert_eq!(
            profile.env.get("CODEX_PATH").map(String::as_str),
            Some("/opt/bin/cmux-mock-codex")
        );
    }
    assert!(loaded.diagnostics.is_empty(), "{:?}", loaded.diagnostics);
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn the_seed_names_a_codex_harness_that_still_runs_another_program() {
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    let list = serde_json::json!({"harnesses": {
        "codex": {"argv": ["/opt/bin/cmux-mock-codex", "app-server"], "family": "codex"},
        "codex-acp": {"argv": ["/opt/bin/cmux-mock-codex", "app-server"], "family": "codex"},
        "codex-sr": {"argv": ["/Users/p/.local/bin/codex", "app-server"], "family": "codex"},
        "my-codex": {"argv": ["/opt/wrap", "x"], "family": "codex"},
        "claude": {"argv": ["/Users/p/.local/bin/claude"], "family": "claude"},
    }});
    assert_eq!(
        not_the_mock(&list, mock),
        ["codex-sr (/Users/p/.local/bin/codex)", "my-codex (/opt/wrap)"]
    );
    assert!(not_the_mock(&serde_json::json!({}), mock).is_empty());
}

#[test]
fn project_folders_read_as_projects() {
    let t = Target::of_tag("ios-next", Path::new("/Users/p")).expect("a DEV tag");
    let dir = t.workspace_dir("api-server #003");
    assert_eq!(dir, t.projects().join("api-server-003"));
    assert!(!dir.to_string_lossy().contains("mock"));
}

/// A stand-in acpmux on `socket` that answers every request with `{}` until its task is aborted
/// (the app quit): enough for `acpmux::client::Client`'s hello.
fn fake_acpmux(socket: &Path) -> tokio::task::JoinHandle<()> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    let _ = std::fs::remove_file(socket);
    let listener = tokio::net::UnixListener::bind(socket).expect("bind the fake acpmux");
    tokio::spawn(async move {
        let mut conns = tokio::task::JoinSet::new();
        while let Ok((stream, _)) = listener.accept().await {
            conns.spawn(async move {
                let (rd, mut wr) = stream.into_split();
                let mut lines = BufReader::new(rd).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    let Ok(msg) = serde_json::from_str::<Value>(&line) else { continue };
                    if let Some(id) = msg.get("id") {
                        let reply = json!({"jsonrpc": "2.0", "id": id, "result": {}});
                        if wr.write_all(format!("{reply}\n").as_bytes()).await.is_err() {
                            return;
                        }
                    }
                }
            });
        }
    })
}

/// The ios-next cycle replaces and relaunches the DEV app every 30 minutes (2026-12-04 02:57Z):
/// `run` kept its closed connection and failed every prompt after it (1747). Its link now waits
/// for the relaunched app on the same socket and goes on.
#[tokio::test]
async fn run_connects_again_after_the_app_is_relaunched() {
    let dir = short_home("relaunch");
    std::fs::create_dir_all(&dir).expect("dir");
    let mut target = Target::of_tag("ios-next", &dir).expect("a DEV tag");
    target.acpmux_socket = dir.join("a.sock");
    let app = fake_acpmux(&target.acpmux_socket);
    let link = Link::new(target.clone());
    link.first().await.expect("the app is up");
    let never = || false;
    let before = link.live(&never).await.expect("a connection");
    // The app quits: the connection closes and its socket goes away.
    app.abort();
    let _ = app.await;
    let _ = std::fs::remove_file(&target.acpmux_socket);
    assert!(before.request("ping", json!({})).await.is_err(), "the old connection is closed");
    assert!(before.is_closed());
    // While the app is down a run that is done stops waiting.
    let done = || true;
    assert!(link.live(&done).await.is_none());
    // The new build comes up on the same socket while the link waits for it.
    let (relaunched, app_up) = tokio::sync::oneshot::channel();
    let socket = target.acpmux_socket.clone();
    tokio::spawn(async move {
        tokio::task::yield_now().await;
        let _ = relaunched.send(fake_acpmux(&socket));
    });
    let after = link.live(&never).await.expect("connected again");
    assert!(!after.is_closed());
    assert!(!Arc::ptr_eq(&before, &after));
    assert!(after.request("ping", json!({})).await.is_ok());
    assert_eq!(link.reconnects.load(Ordering::SeqCst), 1);
    app_up.await.expect("the relaunched app").abort();
    let _ = std::fs::remove_dir_all(&dir);
}

/// A home for a [`Target`] under `/tmp`: under macOS's long temp folder the build's
/// `acpmux.sock` path is past the socket limit and `Target::of_tag` refuses the tag.
fn short_home(name: &str) -> PathBuf {
    PathBuf::from(format!("/tmp/sm-{name}-{}", std::process::id()))
}

/// Review of #73936: with `agents.harnessMagic.approvalReview.enabled` on, every mock approval
/// would go to `claude -p` on the person's account. The rig runs only beside harness-magic
/// features that start no model, and stops on any other, a new one included.
#[test]
fn the_rig_refuses_harness_magic_that_could_call_a_model() {
    let on = |names: &[&str]| names.iter().map(|n| (*n).to_owned()).collect::<Vec<_>>();
    // What the DEV ios-next daemon stamped on 6,538 rig turns (2026-12-04).
    let seen = on(&["turnRules", "cacheAlarm", "pathRules", "verify", "prefetch"]);
    assert!(no_model_beside_turns(&seen).is_ok());
    assert!(no_model_beside_turns(&[]).is_ok());
    let review = no_model_beside_turns(&on(&["verify", "approvalReview"])).expect_err("refused");
    assert!(review.contains("approvalReview") && !review.contains("verify,"), "{review}");
    assert!(no_model_beside_turns(&on(&["aFeatureAddedLater"])).is_err());
}

/// I25 follow-up (F9): `run` listened only for Ctrl-C, so a `kill` (SIGTERM) left it running.
#[cfg(unix)]
#[tokio::test]
async fn sigterm_stops_the_run_like_ctrl_c() {
    let stopped = stop_signal();
    // SAFETY: getpid and kill are plain syscalls; this process listens for SIGTERM from the
    // `stop_signal` call above, so the signal stops the future instead of the process.
    let sent = unsafe { libc::kill(libc::getpid(), libc::SIGTERM) };
    assert_eq!(sent, 0, "SIGTERM sent");
    tokio::time::timeout(Duration::from_secs(10), stopped)
        .await
        .expect("SIGTERM stops the run within 10 s");
}

/// I25 follow-up (F9): after `clear` ended every chat (and removed the state file) `run` went
/// on starting turns on them: 353 "failed to start" on the DEV ios-next Mac. It now re-reads the
/// state each tick and stops once no chat is left.
#[tokio::test]
async fn run_stops_on_its_own_once_clear_removed_the_chats() {
    let dir = short_home("cleared");
    std::fs::create_dir_all(&dir).expect("dir");
    let mut target = Target::of_tag("ios-next", &dir).expect("a DEV tag");
    target.acpmux_socket = dir.join("a.sock");
    let app = fake_acpmux(&target.acpmux_socket);
    let mut seats = plan::seats(3, 1, 9);
    for (i, seat) in seats.iter_mut().enumerate() {
        seat.session = Some(format!("s{i}"));
    }
    let state = State { tag: "ios-next".into(), seats, ..State::default() };
    save_state(&target, &state).expect("seeded");
    let o = parse_for_test(&["run", "--tag", "ios-next", "--rate", "20", "--seconds", "60"])
        .expect("parses");
    let file = target.state_file();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(500)).await;
        // What `clear` leaves: no state file.
        let _ = std::fs::remove_file(file);
    });
    let began = Instant::now();
    let ran = tokio::time::timeout(Duration::from_secs(10), drive(&o, &target))
        .await
        .expect("run stops within 10 s of clear, not at --seconds 60");
    assert!(ran.is_ok(), "{ran:?}");
    assert!(began.elapsed() < Duration::from_secs(10));
    app.abort();
    let _ = std::fs::remove_dir_all(&dir);
}

/// `seed --pool`: the profile carries the mock's pool knob, and only then.
#[test]
fn the_pool_flag_sets_the_mocks_knob_in_the_profile_and_nothing_else() {
    use super::target::profile_toml_as;
    let o = parse_for_test(&["seed", "--tag", "ios-next"]).expect("parses");
    assert!(!o.pool, "an app-server per chat unless asked");
    let o =
        parse_for_test(&["seed", "--tag", "ios-next", "--pool", "--count", "3"]).expect("parses");
    assert!(o.pool);
    assert_eq!(o.count, 3, "a flag after --pool is still read");
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    let plain = profile_toml_as("codex", mock, 1.0, 120, Path::new("/s"), false);
    assert_eq!(plain, profile_toml(mock, 1.0, 120, Path::new("/s")));
    assert!(!plain.contains("CMUX_MOCK_CODEX_POOL"));
    let pooled = profile_toml_as("codex", mock, 1.0, 120, Path::new("/s"), true);
    assert_eq!(pooled, format!("{plain}CMUX_MOCK_CODEX_POOL = \"1\"\n"));
    let v: toml::Value = toml::from_str(&pooled).expect("valid TOML");
    assert_eq!(v["env"]["CMUX_MOCK_CODEX_POOL"].as_str(), Some("1"));
    // The knob the mock reads, by the mock's own list.
    assert!(cmux_mock_codex::config::VARS.contains(&"CMUX_MOCK_CODEX_POOL"));
    // acpmux's own switch stays out of the profile: `ACPMUX_CODEX_POOL=0` there would turn it off.
    assert!(!pooled.contains("ACPMUX_CODEX_POOL"));
}

/// `status` counts the shared servers that take a connection, not the socket files left behind.
#[cfg(unix)]
#[test]
fn status_counts_the_pools_listening_servers() {
    let dir = short_home("pool");
    let t =
        Target { acpmux_home: dir.join("h"), ..Target::of_tag("ios-next", &dir).expect("target") };
    assert_eq!(t.pool_servers(), 0, "no pool folder yet");
    let folder = t.acpmux_home.join("run").join("codex-pool");
    std::fs::create_dir_all(&folder).expect("folder");
    let live = std::os::unix::net::UnixListener::bind(folder.join("k-0.sock")).expect("bind");
    // A server that ended without removing its socket, and the pool's other files.
    drop(std::os::unix::net::UnixListener::bind(folder.join("k-1.sock")).expect("bind"));
    std::fs::write(folder.join("k-0.seat0"), "").expect("seat");
    std::fs::write(folder.join("k-0.log"), "").expect("log");
    assert_eq!(t.pool_servers(), 1);
    drop(live);
    assert_eq!(t.pool_servers(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_refused_start_keeps_its_error_text_bounded_and_capped() {
    use super::tally::{ERROR_MAX, FAILURES_KEPT, FAILURES_SAID, Failures, bounded};
    let mut failures = Failures::default();
    let long = format!("session busy:\n  {}", "é".repeat(400));
    for i in 0..FAILURES_KEPT + 7 {
        let said = failures.record(
            &format!("api-server-{i:03}"),
            &format!("s{i}"),
            &long,
            1.26 + i as f64,
        );
        assert_eq!(said, i < FAILURES_SAID, "{i}: only the first few are printed");
    }
    assert_eq!(failures.total(), FAILURES_KEPT + 7, "every refusal is counted");
    let listed = failures.listed();
    let rows = listed.as_array().expect("an array");
    assert_eq!(rows.len(), FAILURES_KEPT, "the list is capped");
    assert_eq!(rows[0]["chat"], "api-server-000");
    assert_eq!(rows[0]["session"], "s0");
    assert_eq!(rows[0]["seconds"], 1.3);
    let error = rows[0]["error"].as_str().expect("text");
    assert!(error.starts_with("session busy: é"), "one line: {error}");
    assert!(error.len() <= ERROR_MAX + 3 && error.ends_with("..."), "{}", error.len());
    assert_eq!(bounded("unknown  harness\ncodex"), "unknown harness codex");
}

#[test]
fn a_turns_end_is_read_from_the_chats_last_turn() {
    use super::tally::{End, Ends, end_of, waits_on_approval};
    let row = |status: &str, prompt: &str| {
        json!({"sessions": [{"sessionId": "s", "status": "ready",
               "lastTurn": {"promptId": prompt, "status": status, "stopReason": "x"}}],
               "resolved": ["s"], "timedOut": false})
    };
    assert_eq!(end_of(&row("completed", "p1"), "p1", false), End::Completed);
    assert_eq!(end_of(&row("failed", "p1"), "p1", false), End::Failed);
    // Stopped after an approval nobody answered: the mock's own timeout ended the wait.
    assert_eq!(end_of(&row("cancelled", "p1"), "p1", true), End::ApprovalTimeout);
    // Stopped with no approval seen: not counted as one.
    assert_eq!(end_of(&row("cancelled", "p1"), "p1", false), End::Cancelled);
    // An approval that was asked and the turn then ran to its end is no timeout.
    assert_eq!(end_of(&row("completed", "p1"), "p1", true), End::Completed);
    // Another prompt's end, a wait that timed out, a chat that is gone: not guessed.
    assert_eq!(end_of(&row("completed", "p0"), "p1", false), End::Unknown);
    assert_eq!(end_of(&Value::Null, "p1", true), End::Unknown);
    assert_eq!(end_of(&json!({"sessions": [], "timedOut": true}), "p1", false), End::Unknown);

    assert!(waits_on_approval(&json!({"sessions": [{"status": "waiting"}]})));
    assert!(waits_on_approval(
        &json!({"sessions": [{"status": "running", "pendingPermissions": 1}]})
    ));
    assert!(!waits_on_approval(
        &json!({"sessions": [{"status": "ready", "pendingPermissions": 0}]})
    ));
    assert!(!waits_on_approval(&Value::Null));

    let mut ends = Ends::default();
    for end in [End::Completed, End::Completed, End::ApprovalTimeout, End::Failed, End::Unknown] {
        ends.count(end);
    }
    assert_eq!(
        ends.listed(),
        json!({"completed": 2, "failed": 1, "approval_timeout": 1, "cancelled": 0, "unknown": 1})
    );
}

/// The summary the benchmark reads: its old fields as they were, the new ones beside them.
#[test]
fn the_run_summary_keeps_its_fields_and_adds_why() {
    use super::tally::{End, Ends, Failures, summary};
    let mut failures = Failures::default();
    failures.record("web-app-001", "s1", "unknown harness codex", 4.0);
    let mut ends = Ends::default();
    ends.count(End::Completed);
    ends.count(End::ApprovalTimeout);
    let s = summary("said".into(), [2, 1, 3], 4, &failures, &ends, 5);
    assert_eq!(
        (&s["ok"], &s["say"], &s["turns"], &s["failed"], &s["cut"], &s["reconnects"]),
        (&json!(true), &json!("said"), &json!(2), &json!(1), &json!(3), &json!(4))
    );
    assert_eq!(
        s["failures"],
        json!([{"chat": "web-app-001", "session": "s1", "error": "unknown harness codex", "seconds": 4.0}])
    );
    assert_eq!(s["approval_timeouts"], 1);
    assert_eq!(s["ends"]["completed"], 1);
    assert_eq!(s["carried_over"], 5);
    let quiet = summary(String::new(), [0, 0, 0], 0, &Failures::default(), &Ends::default(), 0);
    assert_eq!(quiet["failures"], json!([]));
    assert_eq!(quiet["approval_timeouts"], 0);
}

/// A chat an earlier run left running, or waiting on an approval, gets no prompt from this one.
#[test]
fn chats_mid_turn_from_an_earlier_run_are_held_back() {
    use super::tally::mid_turn;
    let sessions: Vec<String> = ["a", "b", "c", "d", "e"].iter().map(|s| (*s).to_owned()).collect();
    let rows = [
        json!({"sessionId": "a", "status": "ready", "turn": null}),
        json!({"sessionId": "b", "status": "running", "turn": {"turnId": "t"}}),
        json!({"sessionId": "c", "status": "waiting", "pendingPermissions": 1}),
        json!({"sessionId": "d", "status": "idle", "turn": {"turnId": "t2"}}),
        json!({"sessionId": "another", "status": "running"}),
    ];
    assert_eq!(mid_turn(&sessions, &rows), [false, true, true, true, false]);
    assert_eq!(mid_turn(&sessions, &[]), [false; 5], "no list: every chat is idle, as before");
}
