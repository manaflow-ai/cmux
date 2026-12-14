use super::*;
// Scripts are written by a child `sh`: a write descriptor held here would
// leak into a sibling test's fork and fail its exec with ETXTBSY.
#[cfg(unix)]
use crate::ssh_control::tests::write_executable;
use url::Url;

#[cfg(unix)]
#[tokio::test]
async fn close_lets_the_remote_command_observe_eof_before_reaping_ssh() {
    let directory = tempfile::tempdir().unwrap();
    let outcome = directory.path().join("outcome");
    let mut command = Command::new("/bin/sh");
    command
        .args(["-c", "cat >/dev/null; printf graceful > \"$CMUX_TEST_OUTCOME\""])
        .env("CMUX_TEST_OUTCOME", &outcome)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let mut child = command.spawn().unwrap();
    let stdin = child.stdin.take().unwrap();
    let stdout = child.stdout.take().unwrap();
    let link = SshProcessLink {
        inner: LengthDelimitedLink::new("ssh://test", 1024, stdout, stdin),
        child: Mutex::new(Some(child)),
        stderr: None,
        forwarding: None,
        proof: None,
        login: StdMutex::new(None),
        framed: AtomicBool::new(false),
        answered: Arc::new(AtomicBool::new(false)),
    };

    link.close().await.unwrap();

    assert_eq!(std::fs::read_to_string(outcome).unwrap(), "graceful");
}

/// A fake `ssh` that appends its arguments, one run per line, to
/// `args`, says `stderr` on its stderr and exits.
#[cfg(unix)]
fn fake_ssh(directory: &std::path::Path, stderr: &str) -> (String, std::path::PathBuf) {
    let args = directory.join("args");
    let script = directory.join("ssh");
    write_executable(
        &script,
        format!(
            "#!/bin/sh\necho \"$*\" >> '{}'\nprintf '%s\\n' '{stderr}' >&2\nexit 255\n",
            args.display()
        )
        .as_bytes(),
    );
    (script.to_str().unwrap().to_owned(), args)
}

#[cfg(unix)]
async fn group_with(ssh_binary: String, extra_args: &[&str]) -> Arc<dyn LinkGroup> {
    group_capturing(ssh_binary, extra_args, false).await
}

#[cfg(unix)]
async fn group_capturing(
    ssh_binary: String,
    extra_args: &[&str],
    capture_stderr: bool,
) -> Arc<dyn LinkGroup> {
    let provider = SshProvider::new(SshProviderConfig {
        ssh_binary,
        capture_stderr,
        extra_args: extra_args.iter().map(|argument| (*argument).to_owned()).collect(),
        ..SshProviderConfig::default()
    })
    .unwrap();
    provider
        .connect(ConnectRequest::for_test(Url::parse("ssh://host.example").unwrap()))
        .await
        .unwrap()
}

/// Opens one link of `generation` and waits for its ssh run to end.
#[cfg(unix)]
async fn open_and_end(group: &Arc<dyn LinkGroup>, generation: u64) {
    let link = group
        .open(LinkRequest { lane: cmux_remote_protocol::Lane::Interactive, generation })
        .await
        .unwrap();
    assert!(matches!(link.receive().await, Ok(None) | Err(_)));
    link.close().await.unwrap();
}

/// Each run's ConnectTimeout as ssh reads it: the first one given.
#[cfg(unix)]
fn connect_timeouts(args: &std::path::Path) -> Vec<String> {
    std::fs::read_to_string(args)
        .unwrap()
        .lines()
        .map(|run| {
            let words: Vec<&str> = run.split_whitespace().collect();
            words
                .windows(2)
                .find_map(|pair| {
                    (pair[0] == "-o" && pair[1].starts_with("ConnectTimeout="))
                        .then(|| pair[1].to_owned())
                })
                .or_else(|| {
                    words.iter().find_map(|word| {
                        word.strip_prefix("-o")
                            .filter(|option| option.starts_with("ConnectTimeout="))
                            .map(str::to_owned)
                    })
                })
                .unwrap_or_default()
        })
        .collect()
}

/// The probe's 10 s drops: a redial with the caller's 15 s ConnectTimeout
/// sat in TCP's SYN backoff when the network came back. A redial gets 3 s;
/// the first connect keeps the caller's.
#[cfg(unix)]
#[tokio::test]
async fn a_redial_gives_up_on_a_dead_network_within_three_seconds() {
    let directory = tempfile::tempdir().unwrap();
    let (ssh, args) = fake_ssh(directory.path(), "ssh: connect to host: Operation timed out");
    let group = group_with(ssh, &["-oBatchMode=yes", "-oConnectTimeout=15"]).await;

    open_and_end(&group, 0).await;
    open_and_end(&group, 1).await;
    open_and_end(&group, 2).await;

    assert_eq!(
        connect_timeouts(&args),
        ["ConnectTimeout=15", "ConnectTimeout=3", "ConnectTimeout=3"]
    );
}

/// reconnect-production run 46272711310: a link reconnect after a drop failed
/// with `opening lane interactive on ssh://walk-remote did not finish within
/// 15 s`. With connection sharing on, the open first starts the shared
/// master, and that master dialed with the caller's 15 s ConnectTimeout while
/// the link's own ssh got the redial's 3 s. A redial's master gets the 3 s too.
#[cfg(unix)]
#[tokio::test]
async fn a_redial_that_opens_the_shared_master_gives_it_the_redial_timeout() {
    let directory = tempfile::tempdir().unwrap();
    let (ssh, args) = fake_ssh(directory.path(), "ssh: connect to host: Operation timed out");
    let provider = SshProvider::new(SshProviderConfig {
        ssh_binary: ssh,
        extra_args: vec!["-oBatchMode=yes".into(), "-oConnectTimeout=15".into()],
        connection_share: SshConnectionShare::new(),
        ..SshProviderConfig::default()
    })
    .unwrap();
    let group = provider
        .connect(ConnectRequest::for_test(Url::parse("ssh://host.example").unwrap()))
        .await
        .unwrap();
    let open = |generation| {
        group.open(LinkRequest { lane: cmux_remote_protocol::Lane::Interactive, generation })
    };

    // The fake ssh exits at once, so each master fails to start and the open says so.
    assert!(open(0).await.is_err());
    assert!(open(1).await.is_err());

    let runs = std::fs::read_to_string(&args).unwrap();
    assert!(runs.lines().all(|run| run.contains("ControlMaster=yes")), "{runs}");
    assert_eq!(connect_timeouts(&args), ["ConnectTimeout=15", "ConnectTimeout=3"]);
}

/// A host slow to send its banner is not a dead network: once ssh says
/// so, redials keep the caller's timeout, as acpmux's peer does.
#[cfg(unix)]
#[tokio::test]
async fn a_banner_timeout_gives_later_redials_the_callers_timeout() {
    let directory = tempfile::tempdir().unwrap();
    let (ssh, args) = fake_ssh(directory.path(), "Connection timed out during banner exchange");
    let group = group_with(ssh, &["-oConnectTimeout=15"]).await;

    open_and_end(&group, 1).await;
    open_and_end(&group, 2).await;
    open_and_end(&group, 3).await;

    assert_eq!(
        connect_timeouts(&args),
        ["ConnectTimeout=3", "ConnectTimeout=15", "ConnectTimeout=15"]
    );
}

/// Lanes of one generation open while the first lane's ssh still runs:
/// its stderr stays open, and a later lane must not wait for it.
#[cfg(unix)]
#[tokio::test]
async fn another_lane_of_the_same_redial_does_not_wait_for_a_live_stderr() {
    let directory = tempfile::tempdir().unwrap();
    let script = directory.path().join("ssh");
    write_executable(&script, b"#!/bin/sh\nexec sleep 30\n");
    let group = group_with(script.to_str().unwrap().to_owned(), &[]).await;
    let request = || LinkRequest { lane: cmux_remote_protocol::Lane::Interactive, generation: 1 };

    let first = group.open(request()).await.unwrap();
    let started = std::time::Instant::now();
    let second = group.open(request()).await.unwrap();

    assert!(started.elapsed() < STDERR_SETTLE, "waited {:?}", started.elapsed());
    first.close().await.unwrap();
    second.close().await.unwrap();
}

#[test]
fn a_callers_shorter_connect_timeout_stays() {
    assert_eq!(caller_connect_timeout(&["-oConnectTimeout=2".into()]), Some(2));
    assert_eq!(caller_connect_timeout(&["-o".into(), "connecttimeout=7".into()]), Some(7));
    assert_eq!(caller_connect_timeout(&["-oBatchMode=yes".into()]), None);
    assert_eq!(caller_connect_timeout(&["--".into(), "-oConnectTimeout=2".into()]), None);
}

/// A fake `ssh` that says nothing and exits `code`.
#[cfg(unix)]
fn quiet_ssh(directory: &std::path::Path, code: u8) -> String {
    let script = directory.join(format!("ssh-{code}"));
    write_executable(&script, format!("#!/bin/sh\nexit {code}\n").as_bytes());
    script.to_str().unwrap().to_owned()
}

#[cfg(unix)]
async fn first_receive(ssh: String, capture: bool) -> Result<Option<Bytes>, LinkError> {
    let group = group_capturing(ssh, &[], capture).await;
    let link = group
        .open(LinkRequest { lane: cmux_remote_protocol::Lane::Interactive, generation: 0 })
        .await
        .unwrap();
    let received = link.receive().await;
    link.close().await.unwrap();
    received
}

/// The Nightly's `ssh_link_closed`: a quiet ssh run that failed said
/// nothing of why. Its exit now names it (255: ssh itself; else the
/// remote command), and a clean exit 0 stays a plain end.
#[cfg(unix)]
#[tokio::test]
async fn a_quiet_ssh_run_that_failed_names_its_exit() {
    let directory = tempfile::tempdir().unwrap();
    for (code, capture) in [(255_u8, true), (1, true), (255, false)] {
        match first_receive(quiet_ssh(directory.path(), code), capture).await {
            Err(LinkError::Transport(detail)) => {
                assert_eq!(detail, format!("the ssh link ended (ssh exit {code})"));
            }
            other => panic!("exit {code}: {other:?}"),
        }
    }
    assert!(matches!(first_receive(quiet_ssh(directory.path(), 0), true).await, Ok(None)));
}

/// ssh's stderr keeps its quoted field, now after the run's exit.
#[cfg(unix)]
#[tokio::test]
async fn a_said_ssh_failure_carries_its_exit_before_its_stderr() {
    let directory = tempfile::tempdir().unwrap();
    let (ssh, _) = fake_ssh(directory.path(), "kex_exchange_identification: read: reset");
    match first_receive(ssh, true).await {
        Err(LinkError::Transport(detail)) => {
            assert_eq!(
                detail,
                "the ssh link ended (ssh exit 255); ssh stderr: \"kex_exchange_identification: read: reset\""
            );
            assert_eq!(ssh_stderr_of(&detail), Some("kex_exchange_identification: read: reset"));
        }
        other => panic!("{other:?}"),
    }
}

/// A fake `ssh` for a relink's folded probe: it records its arguments, prints `probe` as the
/// probe line, then echoes its stdin back as `remote-link` would carry frames.
#[cfg(unix)]
fn probing_ssh(directory: &std::path::Path, probe: &RemoteProbe) -> (String, std::path::PathBuf) {
    let args = directory.join("args");
    let line = directory.join("probe.json");
    std::fs::write(&line, format!("{}\n", serde_json::to_string(probe).unwrap())).unwrap();
    let script = directory.join("ssh");
    write_executable(
        &script,
        format!(
            "#!/bin/sh\necho \"$*\" >> '{}'\ncat '{}'\nexec cat\n",
            args.display(),
            line.display()
        )
        .as_bytes(),
    );
    (script.to_str().unwrap().to_owned(), args)
}

#[cfg(unix)]
fn probe_with(capabilities: &[&str]) -> RemoteProbe {
    RemoteProbe {
        app: "cmux-tui".into(),
        version: "0.0.0".into(),
        distribution_version: None,
        npm_bootstrap_version: None,
        build_identity: None,
        remote_protocol: cmux_remote_protocol::REMOTE_PROTOCOL_VERSION,
        remote_protocol_min: None,
        os: "linux".into(),
        arch: "x86_64".into(),
        capabilities: capabilities.iter().map(|capability| (*capability).to_owned()).collect(),
    }
}

/// A relink's group (the connect carries [`ROUTING_SSH_PROBE_LINK`]) for a link that needs the
/// `--mux-socket` capability.
#[cfg(unix)]
async fn relink_group(ssh_binary: String) -> Arc<dyn LinkGroup> {
    let provider = SshProvider::new(SshProviderConfig {
        ssh_binary,
        remote_mux_socket: Some("/tmp/cmux-test.sock".into()),
        ..SshProviderConfig::default()
    })
    .unwrap();
    let mut request = ConnectRequest::for_test(Url::parse("ssh://host.example").unwrap());
    request.routing.insert(ROUTING_SSH_PROBE_LINK.into(), "1".into());
    provider.connect(request).await.unwrap()
}

/// Review finding: a relink skips the bootstrap (`forced_command`), so after a downgrade to a
/// binary without a capability this link needs, it linked anyway and the binary dropped the
/// flag. The relink now probes in the same remote exec as its link and refuses it, as the first
/// connect would.
#[cfg(unix)]
#[tokio::test]
async fn a_relink_refuses_a_binary_that_lost_a_needed_capability() {
    let directory = tempfile::tempdir().unwrap();
    let (ssh, args) = probing_ssh(directory.path(), &probe_with(&[]));
    let group = relink_group(ssh).await;

    let opened = group
        .open(LinkRequest { lane: cmux_remote_protocol::Lane::Interactive, generation: 0 })
        .await;

    let Err(ProviderError::Configuration(message)) = opened else {
        panic!("a binary without the mux-socket capability was linked");
    };
    assert!(message.contains(REMOTE_LINK_MUX_SOCKET_CAPABILITY), "{message}");
    let run = std::fs::read_to_string(args).unwrap();
    assert_eq!(run.lines().count(), 1, "the probe took a second ssh run: {run}");
}

/// The probe and the link share one remote exec: one ssh run, and every byte after the probe
/// line is the link's.
#[cfg(unix)]
#[tokio::test]
async fn a_relink_probes_and_links_in_one_ssh_run() {
    let directory = tempfile::tempdir().unwrap();
    let (ssh, args) =
        probing_ssh(directory.path(), &probe_with(&[REMOTE_LINK_MUX_SOCKET_CAPABILITY]));
    let group = relink_group(ssh).await;

    let link = group
        .open(LinkRequest { lane: cmux_remote_protocol::Lane::Interactive, generation: 0 })
        .await
        .unwrap();
    link.send(Bytes::from_static(b"frame after the probe")).await.unwrap();
    let echoed = link.receive().await.unwrap();
    link.close().await.unwrap();

    assert_eq!(echoed.as_deref(), Some(&b"frame after the probe"[..]));
    let run = std::fs::read_to_string(args).unwrap();
    assert_eq!(run.lines().count(), 1, "{run}");
    assert!(run.contains("remote-probe --json && exec"), "{run}");
    assert!(run.contains("remote-link --stdio"), "{run}");
}

/// ssh joins the remote command's words with spaces and the host's login
/// shell splits them again. A comma word is double-quoted for PowerShell
/// (which reads a bare `a,b` as an array); a POSIX shell must still hand
/// `remote-link` the one argument `claude,codex`, and still expand `~`.
#[cfg(unix)]
#[test]
fn the_remote_link_command_survives_a_posix_login_shell_with_quoted_hooks() {
    let config = SshProviderConfig {
        agent_hooks: vec!["claude".into(), "codex".into()],
        ..SshProviderConfig::default()
    };
    let words = remote_link_command(&config);
    assert_eq!(words.last().map(String::as_str), Some("\"claude,codex\""));
    let joined = words.join(" ");
    let output = std::process::Command::new("/bin/sh")
        .args(["-c", &format!("printf '%s\\n' {joined}")])
        .env("HOME", "/home/test")
        .output()
        .unwrap();
    let parsed: Vec<String> =
        String::from_utf8(output.stdout).unwrap().lines().map(str::to_owned).collect();
    assert_eq!(
        parsed,
        [
            "/home/test/.local/bin/cmux-tui",
            "remote-link",
            "--stdio",
            "--session",
            "main",
            "--agent-hooks",
            "claude,codex",
        ]
    );
}
