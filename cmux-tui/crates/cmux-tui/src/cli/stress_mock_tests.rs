use super::target::{Target, legacy_profile_toml, profile_toml};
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
    assert_eq!(o.churn, 0, "no churn unless asked");
    let o = parse_for_test(&["run", "--tag", "ios-next", "--churn", "8"]).expect("parses");
    assert_eq!(o.churn, 8);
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
        vec!["run", "--tag", "x", "--churn", "-1"],
        vec!["run", "--tag", "x", "--churn", "soon"],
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

/// 2026-12-05 00:42Z: with the mock in Codex's own ids, a Codex chat Aziz started on his phone
/// mid-rig was the mock's and sat on "Starting agent". The mock now has an id of its own, and says
/// what it is.
#[test]
fn the_profile_runs_the_mock_under_its_own_id_with_its_knobs() {
    let text = profile_toml(Path::new("/opt/m \"x\"/cmux-mock-codex"), 2.5, 90, Path::new("/s"));
    let v: toml::Value = toml::from_str(&text).expect("valid TOML");
    assert_eq!(v["id"].as_str(), Some("codex-stress-mock"));
    assert_ne!(v["id"].as_str(), Some("codex"), "never Codex's own id");
    assert_eq!(v["name"].as_str(), Some("Codex stress mock"));
    assert_eq!(v["family"].as_str(), Some("codex"));
    assert_eq!(v["no_model"].as_bool(), Some(true), "its chats spend nothing");
    let keys: Vec<&str> =
        v.as_table().map(|t| t.keys().map(String::as_str).collect()).unwrap_or_default();
    assert_eq!(keys, ["args", "command", "description", "env", "family", "id", "name", "no_model"]);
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
    let path = Path::new("/h/harnesses/codex-stress-mock.toml");
    let (id, profile, meta, warnings) =
        parse_profile_toml(&text, path, Some("codex-stress-mock"), ProfileSource::UserFile)
            .expect("acpmux accepts it");
    assert_eq!(id, "codex-stress-mock");
    assert_eq!(profile.argv, ["/opt/bin/cmux-mock-codex", "app-server"]);
    assert_eq!(profile.family.as_deref(), Some("codex"));
    assert_eq!(profile.env.get("CMUX_MOCK_CODEX_SPEED").map(String::as_str), Some("1"));
    assert!(meta.no_model, "acpmux reads no Codex transcript for the mock's usage");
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
        Path::new("/h/harnesses/codex-stress-mock.toml"),
        Some("codex-stress-mock"),
        ProfileSource::UserFile,
    )
    .expect("acpmux accepts it");
    // A login PATH where every CLI is really installed: a PATH lookup is a real program.
    let real = |bin: &str| Some(format!("/usr/local/bin/{bin}"));
    let none = |_: &str| None;
    let recipe = recipes::recipe_for(&id, &profile).expect("a completion recipe");
    assert_eq!(recipe, Recipe::Codex, "titles and the prompt coach run `codex exec`");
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

/// The seed writes only the mock's own profile: the build's Codex profiles are never written,
/// moved or set aside, so a real Codex chat started mid-rig is the real Codex.
#[test]
fn seeding_never_touches_the_builds_codex_profiles() {
    let home = short_home("home");
    let t = Target::of_tag("ios-next", &home).expect("a DEV tag");
    let codex = t.profile_file_for("codex");
    std::fs::create_dir_all(codex.parent().expect("dir")).expect("dir");
    let own = "id = \"codex\"\ncommand = \"/usr/local/bin/codex\"\n";
    std::fs::write(&codex, own).expect("write");
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    let (path, changed) = t.write_profile(mock, 1.0, 120).expect("seed's profile");
    assert_eq!(path, t.profile_file_for("codex-stress-mock"));
    assert!(changed);
    assert!(std::fs::read_to_string(&path).unwrap_or_default().contains("cmux-mock-codex"));
    assert_eq!(std::fs::read_to_string(&codex).unwrap_or_default(), own, "Codex's own, untouched");
    for id in plan::LEGACY_CODEX_NAMES {
        assert!(!t.set_aside_file_for(id).exists(), "{id} set aside");
        if id != "codex" {
            assert!(!t.profile_file_for(id).exists(), "{id} written");
        }
    }
    assert!(!t.codex_taken_by_mock());
    // The same profile again is no change, so a re-seed reloads no config; new knobs are one.
    assert!(!t.write_profile(mock, 1.0, 120).expect("again").1);
    assert!(t.write_profile(mock, 2.0, 120).expect("faster").1);
    // clear takes the mock's profile off and leaves Codex's.
    t.restore_profile().expect("clear's restore");
    assert!(!path.exists());
    assert_eq!(std::fs::read_to_string(&codex).unwrap_or_default(), own);
    // A `codex-stress-mock` profile the person wrote is never written over.
    std::fs::write(&path, "id = \"codex-stress-mock\"\ncommand = \"/opt/theirs\"\n")
        .expect("theirs");
    assert!(t.write_profile(mock, 1.0, 120).is_err());
    t.restore_profile().expect("clear");
    assert!(std::fs::read_to_string(&path).unwrap_or_default().contains("/opt/theirs"));
    let _ = std::fs::remove_dir_all(&home);
}

/// An older seed wrote the mock under every Codex id and set the build's own `codex.toml` aside:
/// `clear` (and a seed with none of its chats left) takes all of it off and puts Codex back.
#[test]
fn clear_takes_an_older_seeds_mock_off_codex() {
    let home = short_home("legacy");
    let t = Target::of_tag("ios-next", &home).expect("a DEV tag");
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    std::fs::create_dir_all(t.profile_file().parent().expect("dir")).expect("dir");
    let own = "id = \"codex\"\ncommand = \"/usr/local/bin/codex\"\n";
    std::fs::write(t.set_aside_file_for("codex"), own).expect("set aside");
    for id in plan::LEGACY_CODEX_NAMES {
        std::fs::write(t.profile_file_for(id), legacy_profile_toml(id, mock)).expect("legacy");
    }
    assert!(t.codex_taken_by_mock());
    t.restore_profile().expect("clear");
    assert!(!t.codex_taken_by_mock());
    assert_eq!(std::fs::read_to_string(t.profile_file_for("codex")).unwrap_or_default(), own);
    assert!(!t.set_aside_file_for("codex").exists());
    for id in ["codex-app-server", "codex-acp"] {
        assert!(!t.profile_file_for(id).exists(), "{id}");
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// acpmux discovery gives an installed Codex several ids: every one is an id the legacy cleanup
/// knows, and after a seed acpmux loads the mock from the build's folder under its own id only.
#[test]
fn acpmux_loads_the_mock_beside_every_codex_id() {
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
        assert!(plan::LEGACY_CODEX_NAMES.contains(&name.as_str()), "{name}");
        assert_ne!(name.as_str(), plan::PROFILE, "discovery never makes the mock's id");
    }

    let home = short_home("names");
    let t = Target::of_tag("ios-next", &home).expect("a DEV tag");
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    t.write_profile(mock, 1.0, 120).expect("seed's profile");
    let loaded = acpmux::config::profiles::load(&acpmux::config::profiles::ProfileSources {
        user_dir: t.profile_file().parent().map(Path::to_path_buf),
        ..Default::default()
    });
    let ids: Vec<&String> = loaded.profiles.keys().collect();
    assert_eq!(ids, ["codex-stress-mock"], "the build's folder holds the mock only");
    let (profile, _) = loaded.profiles.get(plan::PROFILE).expect("the mock loads");
    assert_eq!(profile.argv, [mock.to_string_lossy().as_ref(), "app-server"]);
    assert_eq!(profile.env.get("CODEX_PATH").map(String::as_str), Some("/opt/bin/cmux-mock-codex"));
    assert!(loaded.diagnostics.is_empty(), "{:?}", loaded.diagnostics);
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn the_seed_checks_the_mock_is_its_own_harness_and_only_that() {
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    let good = serde_json::json!({"harnesses": {
        "codex": {"argv": ["/Users/p/.local/bin/codex", "app-server"], "family": "codex"},
        "codex-stress-mock": {"argv": ["/opt/bin/cmux-mock-codex", "app-server"], "family": "codex"},
        "claude": {"argv": ["/Users/p/.local/bin/claude"], "family": "claude"},
    }});
    assert!(mock_harness_problems(&good, mock).is_empty());
    // An older seed's mock still in Codex's place: a real Codex chat would get the mock.
    let taken = serde_json::json!({"harnesses": {
        "codex": {"argv": ["/opt/bin/cmux-mock-codex", "app-server"], "family": "codex"},
        "codex-stress-mock": {"argv": ["/opt/bin/cmux-mock-codex", "app-server"], "family": "codex"},
    }});
    assert_eq!(
        mock_harness_problems(&taken, mock),
        ["codex runs the mock, so a codex chat would get it"]
    );
    let missing = serde_json::json!({"harnesses": {
        "codex": {"argv": ["/Users/p/.local/bin/codex"], "family": "codex"},
    }});
    assert_eq!(mock_harness_problems(&missing, mock), ["acpmux has no codex-stress-mock harness"]);
    let other = serde_json::json!({"harnesses": {"codex-stress-mock": {"argv": ["/opt/x"]}}});
    assert_eq!(
        mock_harness_problems(&other, mock),
        ["codex-stress-mock runs /opt/x, not the mock"]
    );
    assert_eq!(mock_harness_problems(&serde_json::json!({}), mock).len(), 1);
}

/// 2026-12-05 00:59Z: `clear` ended 88 of 500 chats and said ok; 412 stayed live on the build's
/// `codex` harness. It now also ends every chat acpmux lists on the mock's harness or in the rig's
/// project folders, and never a person's chat beside them.
#[test]
fn clear_finds_the_rigs_chats_by_harness_and_project_folder() {
    let t = Target::of_tag("ios-next", Path::new("/Users/p")).expect("a DEV tag");
    let projects = t.projects();
    let in_projects = projects.join("api-server-003").to_string_lossy().into_owned();
    let beside = projects.with_file_name("projects-old").to_string_lossy().into_owned();
    let reply = serde_json::json!({"sessions": [
        {"sessionId": "mock-1", "harness": "codex-stress-mock", "cwd": in_projects},
        {"sessionId": "mock-2", "harness": "codex-stress-mock", "cwd": "/elsewhere"},
        {"sessionId": "legacy", "harness": "codex", "cwd": in_projects},
        {"sessionId": "person", "harness": "codex", "cwd": "/Users/p/Development/app"},
        {"sessionId": "beside", "harness": "codex", "cwd": beside},
        {"sessionId": "claude", "harness": "claude", "cwd": "/Users/p"},
        // 2026-12-05 chat-bench put its own fake Codex beside the real one as `codex-mock`.
        {"sessionId": "bench", "harness": "codex-mock", "cwd": "/Users/p/scratch/chat-bench-fake"},
    ]});
    assert_eq!(lifecycle::rig_rows(&reply, &projects), ["mock-1", "mock-2", "legacy"]);
    assert!(lifecycle::rig_rows(&serde_json::json!({}), &projects).is_empty());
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
