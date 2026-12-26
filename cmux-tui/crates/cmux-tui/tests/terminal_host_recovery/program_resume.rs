//! Program Resume Protocol (OSC 7577, revision 0.5, docs/program-resume.md):
//! a real daemon, real panes and the pane's own `OSC7577_TOKEN`. Reports are
//! built inside the pane by `osc7577-report`, a POSIX sh helper with the
//! construction of the specification's `resume-wrap`; the first test checks
//! that it reproduces the specification's published macs, so every case
//! below rests on the specification's own vectors.

use super::*;

use super::pty_custody::send_line;

const SPEC_TOKEN: &str = "dummy-token-replace-me";

/// `osc7577-report MODE BODY`: writes `ESC ] 7577 ; ... ESC \` to the tty.
/// MODE `ok` appends the right mac, `badmac` a wrong one, `nomac` none,
/// `macfirst` puts the right mac first; `print` prints the mac only.
const REPORT_HELPER: &str = r#"#!/bin/sh
mode=$1
body=$2
mac=$(printf '%s:%s' "$body" "$OSC7577_TOKEN" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64)
case $mode in
  ok) out="$body:mac=$mac" ;;
  badmac) out="$body:mac=0000000000000000000000000000000000000000000000000000000000000000" ;;
  nomac) out="$body" ;;
  macfirst) out="mac=$mac:$body" ;;
  print) printf '%s\n' "$mac"; exit 0 ;;
  *) exit 2 ;;
esac
printf '\033]7577;%s\033\\' "$out" > /dev/tty
"#;

/// A program that reports its own resume command (all its arguments, its
/// directory) and then waits; resumed, it prints its arguments again.
/// `RESUMABLE_EXIT=N` exits N seconds after the report instead of waiting
/// (an owner must live when its report is read: a gone pid the pane never
/// had is rejected).
const RESUMABLE: &str = r#"#!/bin/sh
printf 'resumed-7577:'
for a in "$@"; do printf '[%s]' "$a"; done
printf ' cwd=%s\n' "$(pwd -P)"
if [ -n "$OSC7577_TOKEN" ]; then
  args=$(for a in resumable "$@"; do printf '%s' "$a" | base64 | tr -d '\n'; echo; done | paste -s -d, -)
  cwd=$(printf '%s' "$(pwd -P)" | base64 | tr -d '\n')
  osc7577-report ok "pid=$$:time=$(date +%s):argv=$args:cwd=$cwd"
fi
[ -n "$RESUMABLE_EXIT" ] && { sleep "$RESUMABLE_EXIT"; exit 0; }
exec sleep 600
"#;

fn b64(text: &str) -> String {
    base64::engine::general_purpose::STANDARD.encode(text)
}

fn write_tool(dir: &Path, name: &str, text: &str) {
    use std::os::unix::fs::PermissionsExt as _;
    let path = dir.join(name);
    fs::write(&path, text).expect("write tool");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("chmod tool");
}

/// A daemon whose panes find `osc7577-report` and `resumable` on PATH.
fn resume_harness(name: &str, settings: Option<&str>, own_token: Option<&str>) -> RecoveryHarness {
    let mut harness = RecoveryHarness::start_unstarted(name);
    harness.stderr_path = Some(harness.dir.join("daemon.stderr"));
    let bin_dir = harness.dir.join("resume-bin");
    fs::create_dir_all(&bin_dir).expect("bin dir");
    write_tool(&bin_dir, "osc7577-report", REPORT_HELPER);
    write_tool(&bin_dir, "resumable", RESUMABLE);
    let config = harness.dir.join("cmux-next.json");
    fs::write(&config, settings.unwrap_or("{}")).expect("write settings");
    write_tool(&bin_dir, "fake-agent-cli", FAKE_AGENT_CLI);
    let path = std::env::var("PATH").unwrap_or_default();
    harness.extra_env.extend([
        ("XDG_STATE_HOME".to_string(), harness.dir.join("xdg-state").display().to_string()),
        ("XDG_CONFIG_HOME".to_string(), harness.dir.join("xdg-config").display().to_string()),
        ("CMUX_SESSIONS_DIR".to_string(), harness.dir.join("ledger").display().to_string()),
        ("CMUX_NEXT_CONFIG_FILE".to_string(), config.display().to_string()),
        ("PATH".to_string(), format!("{}:{path}", bin_dir.display())),
    ]);
    if let Some(token) = own_token {
        harness.extra_env.push(("OSC7577_TOKEN".to_string(), token.to_string()));
    }
    harness.restart();
    harness
}

struct Pane {
    terminal_id: String,
    incarnation: String,
    surface: u64,
}

fn new_pane(harness: &RecoveryHarness, name: &str) -> Pane {
    let created =
        request(&harness.socket, serde_json::json!({"id":1,"cmd":"new-workspace","name":name}));
    let surface = created["surface"].as_u64().expect("new-workspace returned no surface");
    let tree = request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"}));
    let tab = tree["workspaces"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|workspace| workspace["name"] == name)
        .and_then(first_tab)
        .cloned()
        .unwrap_or_else(|| panic!("workspace {name} has no tab: {tree}"));
    let terminal_id = tab["terminal_id"].as_str().expect("tab has no terminal id").to_string();
    let resolved = request(
        &harness.socket,
        serde_json::json!({"cmd":"resolve-terminal","terminal_id":terminal_id}),
    );
    let incarnation = resolved["terminal_incarnation"].as_str().unwrap_or_default().to_string();
    // The shell is up and its integration marked a prompt.
    wait_for_screen(&harness.socket, surface, "");
    Pane { terminal_id, incarnation, surface }
}

/// The pane's screen through whatever surface it has now. Killing a pane's
/// shell and then its host respawns it twice (the shell's exit, then the
/// host's loss), each time with a new surface, so a surface read after the
/// first respawn can be gone by the next read.
fn pane_screen(harness: &RecoveryHarness, terminal_id: &str) -> String {
    let surface = new_surface_of(harness, terminal_id);
    let response = request_response(
        &harness.socket,
        serde_json::json!({"cmd":"read-screen","surface":surface}),
    );
    response["data"]["text"].as_str().unwrap_or_default().to_string()
}

fn screen(harness: &RecoveryHarness, surface: u64) -> String {
    request(&harness.socket, serde_json::json!({"cmd":"read-screen","surface":surface}))["text"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

/// What the shell prints between `<tag>-` and `-end` for `echo <tag>-<expr>-end`.
fn shell_value(harness: &RecoveryHarness, surface: u64, tag: &str, expr: &str) -> String {
    send_line(&harness.socket, surface, &format!("echo {tag}-{expr}-end"));
    let needle = format!("{tag}-");
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    loop {
        let text = screen(harness, surface);
        let value = text.match_indices(&needle).find_map(|(at, _)| {
            let line = text[at + needle.len()..].lines().next()?;
            let (value, _) = line.split_once("-end")?;
            (!value.contains(expr) && !value.contains('$') && !value.is_empty())
                .then(|| value.to_string())
        });
        if let Some(value) = value {
            return value;
        }
        assert!(Instant::now() < deadline, "the shell printed no {needle}: {text}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// The OSC 7577 records the daemon holds for `terminal_id`.
fn records(harness: &RecoveryHarness, terminal_id: &str) -> Vec<serde_json::Value> {
    let reply = request(&harness.socket, serde_json::json!({"cmd":"program-resume-records"}));
    assert!(reply["records"].is_array(), "program-resume-records: {reply}");
    reply["records"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|record| record["terminal_id"] == terminal_id)
        .cloned()
        .collect()
}

fn argv_of(record: &serde_json::Value) -> Vec<String> {
    record["argv"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|arg| arg.as_str().unwrap_or_default().to_string())
        .collect()
}

/// Wait until `pred` holds for the records of `terminal_id`.
fn wait_records(
    harness: &RecoveryHarness,
    terminal_id: &str,
    what: &str,
    pred: impl Fn(&[serde_json::Value]) -> bool,
) -> Vec<serde_json::Value> {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    loop {
        let held = records(harness, terminal_id);
        if pred(&held) {
            return held;
        }
        assert!(Instant::now() < deadline, "{what}: {held:?}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Send a report built in the pane with body `body` (shell words allowed:
/// `$$`, `$(date +%s)`), then a marker line, and wait for the marker: the
/// daemon read the report's bytes before the marker's.
fn report(harness: &RecoveryHarness, pane: &Pane, mode: &str, body: &str) {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let tag = NEXT.fetch_add(1, Ordering::Relaxed);
    send_line(
        &harness.socket,
        pane.surface,
        &format!("osc7577-report {mode} \"{body}\"; echo sent-{tag}-done"),
    );
    wait_for_screen(&harness.socket, pane.surface, &format!("sent-{tag}-done\n"));
}

fn now_body(argv: &[&str]) -> String {
    let argv = argv.iter().map(|arg| b64(arg)).collect::<Vec<_>>().join(",");
    format!("pid=$$:time=$(date +%s):argv={argv}")
}

/// 0. The pane helper computes the specification's published macs.
#[test]
fn the_report_helper_reproduces_the_specification_vectors() {
    let dir = std::env::temp_dir().join(format!("osc7577-vectors-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    write_tool(&dir, "osc7577-report", REPORT_HELPER);
    let vectors = [
        (
            "pid=74877:time=1795543200:argv=bnZpbQ==,LVM=,L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt",
            "9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b",
        ),
        (
            "pid=74877:time=1795543200:clear=1",
            "c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93",
        ),
        (
            "pid=74877:time=1795543200:argv=bGF6eWdpdA==:cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==",
            "35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1",
        ),
        (
            "pid=90412:time=1795543200:argv=cmVzdW1lLXdyYXA=,c3No,ZGV2Ym94",
            "e76149d0ba54a83570ffab0583867dacdfa23928ba9d18604f0badea88b62b65",
        ),
    ];
    for (body, mac) in vectors {
        let out = Command::new("/bin/sh")
            .arg(dir.join("osc7577-report"))
            .args(["print", body])
            .env("OSC7577_TOKEN", SPEC_TOKEN)
            .output()
            .expect("run the report helper");
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), mac, "mac of {body}");
    }
    let _ = fs::remove_dir_all(&dir);
}

/// 1. Each pane gets its own token from the protocol's alphabet, never the
///    daemon's inherited one, and the token is in no socket reply and no state
///    file other than the registry.
#[test]
fn each_pane_gets_its_own_private_token() {
    let _exclusive = exclusive_process_test();
    let inherited = "inherited-token-from-an-outer-terminal-0000";
    let harness = resume_harness("osc7577-token", None, Some(inherited));
    let first = new_pane(&harness, "first");
    let second = new_pane(&harness, "second");
    let token = shell_value(&harness, first.surface, "tok", "$OSC7577_TOKEN");
    let other = shell_value(&harness, second.surface, "tok", "$OSC7577_TOKEN");
    assert!((22..=64).contains(&token.len()), "token length {}", token.len());
    assert!(
        token.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-'),
        "token alphabet"
    );
    assert_ne!(token, other, "two panes share a token");
    assert_ne!(token, inherited, "the daemon passed its own token on");
    for reply in [
        request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"})),
        request(&harness.socket, serde_json::json!({"cmd":"program-resume-records"})),
        request(
            &harness.socket,
            serde_json::json!({"cmd":"resolve-terminal","terminal_id":first.terminal_id}),
        ),
    ] {
        assert!(!reply.to_string().contains(&token), "a socket reply holds the token");
    }
    let mut stack = vec![harness.state.clone()];
    while let Some(dir) = stack.pop() {
        for entry in fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            let name = path.file_name().and_then(|n| n.to_str()).unwrap_or_default().to_string();
            if path.is_dir() {
                stack.push(path);
            } else if !name.starts_with("workspace-registry.sqlite3") && !name.ends_with(".sock") {
                let bytes = fs::read(&path).unwrap_or_default();
                assert!(
                    !bytes.windows(token.len()).any(|w| w == token.as_bytes()),
                    "{} holds the token",
                    path.display()
                );
            }
        }
    }
}

/// 2. The specification's valid reports become records; `clear` removes one.
#[test]
fn valid_reports_become_records_and_clear_removes_them() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-valid", None, None);
    let pane = new_pane(&harness, "valid");
    let nvim_path = "/home/user/.local/state/nvim/sessions/8f2c1d.vim";
    report(&harness, &pane, "ok", &now_body(&["nvim", "-S", nvim_path]));
    let held = wait_records(&harness, &pane.terminal_id, "the nvim report was not kept", |held| {
        held.len() == 1
    });
    assert_eq!(argv_of(&held[0]), ["nvim", "-S", nvim_path]);
    let pid = held[0]["owner_pid"].as_u64().expect("owner pid");
    assert_eq!(held[0]["state"], "active");

    // lazygit, with a cwd: the same owner, so it replaces the record.
    let cwd = harness.dir.display().to_string();
    report(&harness, &pane, "ok", &format!("{}:cwd={}", now_body(&["lazygit"]), b64(&cwd)));
    let held = wait_records(&harness, &pane.terminal_id, "lazygit did not replace", |held| {
        held.len() == 1 && argv_of(&held[0]) == ["lazygit"]
    });
    assert_eq!(held[0]["cwd"].as_str(), Some(cwd.as_str()));
    assert_eq!(held[0]["owner_pid"].as_u64(), Some(pid));

    // resume-wrap ssh devbox.
    report(&harness, &pane, "ok", &now_body(&["resume-wrap", "ssh", "devbox"]));
    wait_records(&harness, &pane.terminal_id, "resume-wrap was not kept", |held| {
        held.len() == 1 && argv_of(&held[0]) == ["resume-wrap", "ssh", "devbox"]
    });

    report(&harness, &pane, "ok", "pid=$$:time=$(date +%s):clear=1");
    wait_records(&harness, &pane.terminal_id, "clear did not remove", <[_]>::is_empty);
}

/// 3. Ignored reports (bad or missing mac, mac not last, stale or missing
///    time, a time earlier than the last accepted one) leave the record alone;
///    rejected ones (relative argv[0], argv with clear, relative cwd, an unknown
///    `need`) remove the owner's record.
#[test]
fn ignored_reports_change_nothing_and_rejected_ones_remove_the_owner_record() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-invalid", None, None);
    let pane = new_pane(&harness, "invalid");
    let keep = || {
        report(&harness, &pane, "ok", &now_body(&["nvim"]));
        wait_records(&harness, &pane.terminal_id, "the base record was not kept", |held| {
            held.len() == 1 && argv_of(&held[0]) == ["nvim"]
        });
    };
    keep();
    let other = now_body(&["other"]);
    for (mode, body) in [
        ("badmac", other.clone()),
        ("nomac", other.clone()),
        ("macfirst", other),
        ("ok", format!("pid=$$:time=1000000000:argv={}", b64("other"))),
        ("ok", format!("pid=$$:argv={}", b64("other"))),
        ("ok", format!("pid=$$:time=$(($(date +%s) - 5)):argv={}", b64("other"))),
        ("nomac", "?".to_string()),
    ] {
        // The daemon applies reports on the pane's reader, in output order:
        // once the marker after this report is on the screen, the report
        // was applied (or ignored).
        report(&harness, &pane, mode, &body);
        let held = records(&harness, &pane.terminal_id);
        assert_eq!(held.len(), 1, "{mode} {body} changed the records: {held:?}");
        assert_eq!(argv_of(&held[0]), ["nvim"], "{mode} {body} changed the record");
    }
    for body in [
        format!("pid=$$:time=$(date +%s):argv={}", b64("./run.sh")),
        format!("pid=$$:time=$(date +%s):argv={}:clear=1", b64("nvim")),
        format!("pid=$$:time=$(date +%s):argv={}:cwd={}", b64("nvim"), b64("project")),
        format!("pid=$$:time=$(date +%s):argv={}:need=later", b64("nvim")),
        format!("pid=$$:time=$(date +%s):argv={}:argv={}", b64("nvim"), b64("vim")),
        format!("pid=$$:time=$(date +%s):argv={}", b64("-rf")),
        "pid=$$:time=$(date +%s):argv=bnZpbQ=".to_string(),
    ] {
        keep();
        report(&harness, &pane, "ok", &body);
        wait_records(
            &harness,
            &pane.terminal_id,
            &format!("{body} was not rejected"),
            <[_]>::is_empty,
        );
    }
    // Unpadded base64 is valid; an unknown key is ignored.
    report(&harness, &pane, "ok", "pid=$$:time=$(date +%s):argv=bnZpbQ:later=1");
    wait_records(&harness, &pane.terminal_id, "unpadded argv was not kept", |held| {
        held.len() == 1 && argv_of(&held[0]) == ["nvim"]
    });
}

/// 4. A report for a process outside the pane (not its first process or a
///    descendant) is rejected.
#[test]
fn a_report_for_a_process_outside_the_pane_is_rejected() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-owner", None, None);
    let pane = new_pane(&harness, "owner");
    report(&harness, &pane, "ok", &format!("pid=1:time=$(date +%s):argv={}", b64("nvim")));
    report(&harness, &pane, "ok", &now_body(&["marker"]));
    let held =
        wait_records(&harness, &pane.terminal_id, "the marker report was not kept", |held| {
            !held.is_empty()
        });
    assert!(held.iter().all(|record| record["owner_pid"] != 1), "pid 1 was accepted: {held:?}");
}

/// 4b. A program in one tab cannot make a record for another tab: a report
///     naming another tab's process is rejected (not in this pane), and a
///     report signed with another tab's token is ignored (its mac does not
///     match this pane's token), so neither tab holds a record from it.
#[test]
fn another_tabs_process_or_token_cannot_make_a_record() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-cross-tab", None, None);
    let a = new_pane(&harness, "tab-a");
    let b = new_pane(&harness, "tab-b");
    let b_pid: u64 =
        shell_value(&harness, b.surface, "pid", "$$").parse().expect("tab B's shell pid");
    let b_token = shell_value(&harness, b.surface, "tok", "$OSC7577_TOKEN");
    let evil = b64("evil");
    report(&harness, &a, "ok", &format!("pid={b_pid}:time=$(date +%s):argv={evil}"));
    send_line(
        &harness.socket,
        a.surface,
        &format!(
            "OSC7577_TOKEN={b_token} osc7577-report ok \"pid=$$:time=$(date +%s):argv={evil}\"; echo stolen-token-done"
        ),
    );
    wait_for_screen(&harness.socket, a.surface, "stolen-token-done\n");
    // Reports apply in output order: once this one is kept, both earlier
    // ones were judged.
    report(&harness, &a, "ok", &now_body(&["marker"]));
    let held = wait_records(&harness, &a.terminal_id, "the marker was not kept", |held| {
        held.iter().any(|record| argv_of(record) == ["marker"])
    });
    assert!(held.iter().all(|record| argv_of(record) != ["evil"]), "tab A took it: {held:?}");
    assert!(
        held.iter().all(|record| record["owner_pid"].as_u64() != Some(b_pid)),
        "tab B's process owns a record of tab A: {held:?}"
    );
    assert!(records(&harness, &b.terminal_id).is_empty(), "tab B got a record from tab A");
}

/// 4c. A stale pid (a process that is gone and never owned a record of the
///     pane) cannot own a record: the report is rejected, and the pane's
///     other records stay.
#[test]
fn a_report_for_a_gone_process_the_pane_never_had_is_rejected() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-stale-pid", None, None);
    let pane = new_pane(&harness, "stale");
    report(&harness, &pane, "ok", &now_body(&["nvim"]));
    wait_records(&harness, &pane.terminal_id, "the shell's report was not kept", |held| {
        held.len() == 1
    });
    let gone = shell_value(&harness, pane.surface, "gone", "$(sh -c 'echo $$')");
    report(&harness, &pane, "ok", &format!("pid={gone}:time=$(date +%s):argv={}", b64("stale")));
    report(&harness, &pane, "ok", &now_body(&["after"]));
    let held = wait_records(&harness, &pane.terminal_id, "the later report was not kept", |held| {
        held.iter().any(|record| argv_of(record) == ["after"])
    });
    assert_eq!(held.len(), 1, "a stale pid owns a record: {held:?}");
    assert!(
        daemon_stderr(&harness).contains("program resume report rejected (owner is gone)"),
        "{}",
        daemon_stderr(&harness)
    );
}

/// 5. Records survive a daemon kill; the restarted daemon still verifies the
///    living pane's reports.
#[test]
fn records_survive_a_daemon_kill_and_the_pane_keeps_reporting() {
    let _exclusive = exclusive_process_test();
    let mut harness = resume_harness("osc7577-daemon-kill", None, None);
    let pane = new_pane(&harness, "kill");
    report(&harness, &pane, "ok", &now_body(&["nvim"]));
    wait_records(&harness, &pane.terminal_id, "not kept", |held| held.len() == 1);
    harness.sigkill();
    harness.restart();
    wait_records(&harness, &pane.terminal_id, "lost at the daemon kill", |held| {
        held.len() == 1 && argv_of(&held[0]) == ["nvim"]
    });
    let surface = new_surface_of(&harness, &pane.terminal_id);
    let pane = Pane { surface, ..pane };
    report(&harness, &pane, "ok", &now_body(&["lazygit"]));
    wait_records(
        &harness,
        &pane.terminal_id,
        "a report after the restart was not verified",
        |held| held.len() == 1 && argv_of(&held[0]) == ["lazygit"],
    );
}

fn new_surface_of(harness: &RecoveryHarness, terminal_id: &str) -> u64 {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    loop {
        let tree = request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"}));
        let surface = tree["workspaces"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(first_tab)
            .find(|tab| tab["terminal_id"] == terminal_id)
            .and_then(|tab| tab["surface"].as_u64());
        if let Some(surface) = surface {
            return surface;
        }
        assert!(Instant::now() < deadline, "no surface for {terminal_id}: {tree}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn kill_pane_shell_and_host(harness: &RecoveryHarness, terminal_id: &str) {
    let (record_path, record) = load_terminal_host_records(&harness.host_root())
        .unwrap_or_default()
        .into_iter()
        .find(|(_, record)| record.terminal_id == terminal_id)
        .expect("the terminal has no host record");
    pty_custody::kill_shell_then_host(&record_path, &record);
}

/// The pane's current shell as argv and its integration variables, for a
/// failure message (Linux only; never its token).
fn shell_launch(harness: &RecoveryHarness, terminal_id: &str) -> String {
    let Some((_, record)) = load_terminal_host_records(&harness.host_root())
        .unwrap_or_default()
        .into_iter()
        .find(|(_, record)| record.terminal_id == terminal_id)
    else {
        return "no host record".into();
    };
    let host = record.host_pid;
    let children =
        fs::read_to_string(format!("/proc/{host}/task/{host}/children")).unwrap_or_default();
    children
        .split_whitespace()
        .map(|pid| {
            let argv = fs::read(format!("/proc/{pid}/cmdline")).unwrap_or_default();
            let env = fs::read(format!("/proc/{pid}/environ")).unwrap_or_default();
            let keep = |entry: &&[u8]| {
                let entry = String::from_utf8_lossy(entry);
                [
                    "ENV=",
                    "GHOSTTY",
                    "CMUX_TUI_SHELL",
                    "SHELL=",
                    "HOME=",
                    "BASH_ENV",
                    "PROMPT_COMMAND",
                ]
                .iter()
                .any(|key| entry.starts_with(key))
            };
            let env: Vec<String> = env
                .split(|b| *b == 0)
                .filter(keep)
                .map(|entry| String::from_utf8_lossy(entry).into_owned())
                .collect();
            format!(
                "pid {pid} argv {:?} env {env:?}",
                String::from_utf8_lossy(&argv).replace('\0', " ")
            )
        })
        .collect::<Vec<_>>()
        .join("; ")
}

fn wait_for_new_incarnation(harness: &RecoveryHarness, terminal_id: &str, old: &str) -> String {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    loop {
        let resolved = request(
            &harness.socket,
            serde_json::json!({"cmd":"resolve-terminal","terminal_id":terminal_id}),
        );
        let incarnation = resolved["terminal_incarnation"].as_str().unwrap_or_default();
        if resolved["lifecycle"] == "running" && !incarnation.is_empty() && incarnation != old {
            return incarnation.to_string();
        }
        assert!(Instant::now() < deadline, "{terminal_id} was not respawned: {resolved}");
        std::thread::sleep(Duration::from_millis(25));
    }
}

/// The daemon's stderr lines that name the program resume or a respawn.
fn daemon_stderr(harness: &RecoveryHarness) -> String {
    fs::read_to_string(harness.dir.join("daemon.stderr"))
        .unwrap_or_default()
        .lines()
        .filter(|line| {
            line.contains("resume") || line.contains("respawn") || line.contains("terminal")
        })
        .take(120)
        .collect::<Vec<_>>()
        .join("\n")
}

fn respawn_prefills(harness: &RecoveryHarness, terminal_id: &str) -> Vec<String> {
    let log = harness.host_root().parent().map(|dir| dir.join("terminal-losses.jsonl"));
    log.and_then(|log| fs::read_to_string(log).ok())
        .unwrap_or_default()
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .filter(|line| line["terminal_id"] == terminal_id && line["event"] == "terminal_respawned")
        .map(|line| line["prefilled"].as_str().unwrap_or_default().to_string())
        .collect()
}

/// 6. A program that reported resumes after its shell and host die: as the
///    new shell's foreground job, each argument unchanged (`$(reboot)` and
///    `a; b` stay text, an empty one stays), in its reported directory.
#[test]
fn a_reported_program_resumes_after_a_crash_with_its_arguments_intact() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-restore", None, None);
    let pane = new_pane(&harness, "restore");
    let work = harness.dir.join("work dir");
    fs::create_dir_all(&work).unwrap();
    let work = fs::canonicalize(&work).unwrap();
    send_line(
        &harness.socket,
        pane.surface,
        &format!("cd '{}' && resumable 'x y' '$(reboot)' 'a; b' '' && echo never", work.display()),
    );
    let held = wait_records(&harness, &pane.terminal_id, "resumable did not report", |held| {
        held.len() == 1
    });
    assert_eq!(argv_of(&held[0]), ["resumable", "x y", "$(reboot)", "a; b", ""]);
    kill_pane_shell_and_host(&harness, &pane.terminal_id);
    wait_for_new_incarnation(&harness, &pane.terminal_id, &pane.incarnation);
    let expected = format!("resumed-7577:[x y][$(reboot)][a; b][] cwd={}", work.display());
    let deadline = Instant::now() + test_timeout(Duration::from_secs(20));
    loop {
        let text = pane_screen(&harness, &pane.terminal_id);
        let after = text.rsplit_once("session restored").map(|(_, tail)| tail).unwrap_or_default();
        let compact = |s: &str| s.split_whitespace().collect::<String>();
        if compact(after).contains(&compact(&expected)) {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "the program did not resume (prefilled {:?}): {text}\nshell: {}\ndaemon: {}",
            respawn_prefills(&harness, &pane.terminal_id),
            shell_launch(&harness, &pane.terminal_id),
            daemon_stderr(&harness)
        );
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(
        respawn_prefills(&harness, &pane.terminal_id).last().map(String::as_str),
        Some("program")
    );
    // The resumed program reported again: its record is active again, owned
    // by the new process.
    wait_records(&harness, &pane.terminal_id, "the resumed program's report", |held| {
        held.len() == 1 && held[0]["state"] == "active"
    });
    // The session ledger says the resume was typed and, once the resumed
    // program ends (^C), how long it ran.
    wait_ledger(&harness, "resumable", "a typed resume line", |line| {
        line["event"] == "resume" && line["outcome"] == "typed" && line["kind"] == "program"
    });
    // A crash can respawn the pane twice (the shell's exit, then the host's
    // loss), each with a new surface: send to the one the pane has now.
    let surface = new_surface_of(&harness, &pane.terminal_id);
    request(&harness.socket, serde_json::json!({"cmd":"send","surface":surface,"text":"\u{3}"}));
    wait_ledger(&harness, "resumable", "a resume_exit line", |line| {
        line["event"] == "resume_exit" && line["ran_ms"].as_u64().is_some()
    });
}

/// Waits until a ledger line of `harness_name` matches `wanted`.
fn wait_ledger(
    harness: &RecoveryHarness,
    harness_name: &str,
    what: &str,
    wanted: impl Fn(&serde_json::Value) -> bool,
) {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    loop {
        let lines: Vec<serde_json::Value> = fs::read_dir(harness.dir.join("ledger"))
            .into_iter()
            .flatten()
            .flatten()
            .flat_map(|entry| {
                fs::read_to_string(entry.path())
                    .unwrap_or_default()
                    .lines()
                    .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
                    .collect::<Vec<_>>()
            })
            .filter(|line| line["harness"] == harness_name)
            .collect();
        if lines.iter().any(&wanted) {
            return;
        }
        assert!(Instant::now() < deadline, "no {what} in the ledger: {lines:?}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// 7. A record whose reported directory is gone is not resumed, and a resume
///    that failed is not tried at the next restart.
#[test]
fn a_gone_directory_is_not_resumed_and_a_failed_resume_is_not_retried() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-gone", None, None);
    let pane = new_pane(&harness, "gone");
    let gone = harness.dir.join("gone");
    fs::create_dir_all(&gone).unwrap();
    send_line(&harness.socket, pane.surface, &format!("cd '{}' && resumable once", gone.display()));
    wait_records(&harness, &pane.terminal_id, "resumable did not report", |held| held.len() == 1);
    fs::remove_dir_all(&gone).unwrap();
    kill_pane_shell_and_host(&harness, &pane.terminal_id);
    let second = wait_for_new_incarnation(&harness, &pane.terminal_id, &pane.incarnation);
    std::thread::sleep(Duration::from_secs(2));
    let text = pane_screen(&harness, &pane.terminal_id);
    let after = text.rsplit_once("session restored").map(|(_, tail)| tail).unwrap_or_default();
    assert!(!after.contains("resumed-7577:[once]"), "a gone directory resumed: {text}");
    kill_pane_shell_and_host(&harness, &pane.terminal_id);
    wait_for_new_incarnation(&harness, &pane.terminal_id, &second);
    std::thread::sleep(Duration::from_secs(2));
    let prefills = respawn_prefills(&harness, &pane.terminal_id);
    assert_eq!(prefills.last().map(String::as_str), Some("none"), "retried: {prefills:?}");
    wait_records(&harness, &pane.terminal_id, "the failed record was kept", <[_]>::is_empty);
}

/// 8. An owner that exits on its own, and a pane the person closes, leave no
///    record.
#[test]
fn an_owner_that_exits_and_a_closed_pane_leave_no_record() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-lifetime", None, None);
    let pane = new_pane(&harness, "lifetime");
    send_line(&harness.socket, pane.surface, "RESUMABLE_EXIT=2 resumable done");
    wait_records(&harness, &pane.terminal_id, "resumable did not report", |held| held.len() == 1);
    // The owner exits 2 s after its report; a prompt more than the 2 s exit
    // grace after that drops its record. A prompt each half second until
    // one does (a loaded runner reads a prompt late).
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    while !records(&harness, &pane.terminal_id).is_empty() {
        assert!(Instant::now() < deadline, "an exited owner kept its record");
        send_line(&harness.socket, pane.surface, "true");
        std::thread::sleep(Duration::from_millis(500));
    }

    report(&harness, &pane, "ok", &now_body(&["nvim"]));
    wait_records(&harness, &pane.terminal_id, "not kept", |held| held.len() == 1);
    let incarnation = request(
        &harness.socket,
        serde_json::json!({"cmd":"resolve-terminal","terminal_id":&pane.terminal_id}),
    )["terminal_incarnation"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    let closed = request(
        &harness.socket,
        serde_json::json!({
            "id": 2,
            "cmd": "close-terminal",
            "terminal_id": &pane.terminal_id,
            "terminal_incarnation": incarnation,
        }),
    );
    assert_eq!(closed["terminal_id"].as_str(), Some(pane.terminal_id.as_str()), "{closed}");
    wait_records(&harness, &pane.terminal_id, "a closed pane kept its record", <[_]>::is_empty);
}

/// 9. With `sessions.resumeAgents` off nothing runs; the marker line names
///    the command.
#[test]
fn with_program_resume_off_nothing_runs() {
    let _exclusive = exclusive_process_test();
    let harness =
        resume_harness("osc7577-off", Some(r#"{"sessions": {"resumeAgents": false}}"#), None);
    let pane = new_pane(&harness, "off");
    send_line(&harness.socket, pane.surface, "resumable off-case");
    wait_records(&harness, &pane.terminal_id, "resumable did not report", |held| held.len() == 1);
    kill_pane_shell_and_host(&harness, &pane.terminal_id);
    wait_for_new_incarnation(&harness, &pane.terminal_id, &pane.incarnation);
    // Through the pane's current surface on every read: the shell's exit and
    // the host's loss each respawn it with a new surface.
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    while !pane_screen(&harness, &pane.terminal_id).contains("resume with resumable off-case") {
        assert!(Instant::now() < deadline, "the restore did not say it skipped the resume");
        std::thread::sleep(Duration::from_millis(50));
    }
    std::thread::sleep(Duration::from_secs(1));
    let text = pane_screen(&harness, &pane.terminal_id);
    let after = text.rsplit_once("session restored").map(|(_, tail)| tail).unwrap_or_default();
    assert!(!after.contains("resumed-7577:[off-case]"), "it ran: {text}");
}

/// The public terminal id of `pane` (what the hooks name it by).
fn public_id_of(harness: &RecoveryHarness, pane: &Pane) -> String {
    let tree = request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"}));
    tree["workspaces"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(first_tab)
        .find(|tab| tab["terminal_id"] == pane.terminal_id)
        .and_then(|tab| tab["terminal_resource_id"].as_str())
        .map(str::to_string)
        .unwrap_or_else(|| panic!("no public id for {}: {tree}", pane.terminal_id))
}

/// 10. One resume per agent: when the agent's hooks resume it after a crash
///     (its relaunch record), the OSC 7577 record of the same pane (the agent
///     reporting through its hooks) is taken as resumed too, so a later
///     restart never runs it as a second resume of the same session.
#[test]
fn an_agent_resumed_by_its_hooks_is_not_resumed_again_by_its_report() {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness("osc7577-unify", None, None);
    write_tool(
        &harness.dir.join("resume-bin"),
        "claude",
        "#!/bin/sh\necho \"resumed:$*\"\nsleep 600\n",
    );
    let pane = new_pane(&harness, "unify");
    // The agent's start hook reports its resume over OSC 7577 ...
    report(&harness, &pane, "ok", &now_body(&["claude", "--resume", "abc-123"]));
    wait_records(&harness, &pane.terminal_id, "the agent's report was not kept", |held| {
        held.len() == 1
    });
    // ... and its journal event keeps the relaunch record.
    let public_id = public_id_of(&harness, &pane);
    let mut hook = Command::new(bin())
        .args(["__agent-hook", "claude", "SessionStart"])
        .env("CMUX_TUI_SOCKET", &harness.socket)
        .env("CMUX_TUI_TERMINAL_ID", &public_id)
        .env("CMUX_SESSIONS_DIR", harness.dir.join("ledger"))
        .env_remove("OSC7577_TOKEN")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn the agent hook");
    hook.stdin
        .take()
        .expect("hook stdin")
        .write_all(b"{\"session_id\":\"abc-123\"}\n")
        .expect("write the hook payload");
    assert!(hook.wait().expect("wait for the hook").success());
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    loop {
        let agents = request(&harness.socket, serde_json::json!({"cmd":"list-agents"}));
        let claimed = agents["agents"].as_array().into_iter().flatten().any(|agent| {
            agent["surface"].as_u64() == Some(pane.surface) && agent["agent"] == "claude"
        });
        if claimed {
            break;
        }
        assert!(Instant::now() < deadline, "the hook never reached the terminal: {agents}");
        std::thread::sleep(Duration::from_millis(50));
    }

    kill_pane_shell_and_host(&harness, &pane.terminal_id);
    let second = wait_for_new_incarnation(&harness, &pane.terminal_id, &pane.incarnation);
    let deadline = Instant::now() + test_timeout(Duration::from_secs(20));
    loop {
        let compact =
            pane_screen(&harness, &pane.terminal_id).split_whitespace().collect::<String>();
        if compact.rsplit_once("resumed:").is_some_and(|(_, args)| args.contains("--resumeabc-123"))
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "the agent did not resume: {}\nprefilled {:?}",
            pane_screen(&harness, &pane.terminal_id),
            respawn_prefills(&harness, &pane.terminal_id)
        );
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(
        respawn_prefills(&harness, &pane.terminal_id).last().map(String::as_str),
        Some("harness")
    );
    // The agent's own resume ran: its OSC 7577 record is the same resume,
    // marked as such and not left active for the next restart.
    wait_records(&harness, &pane.terminal_id, "the report stayed active", |held| {
        held.len() == 1 && held[0]["state"] == "resuming"
    });

    kill_pane_shell_and_host(&harness, &pane.terminal_id);
    wait_for_new_incarnation(&harness, &pane.terminal_id, &second);
    wait_records(&harness, &pane.terminal_id, "the superseded record was kept", <[_]>::is_empty);
    let prefills = respawn_prefills(&harness, &pane.terminal_id);
    assert!(!prefills.iter().any(|kind| kind == "program"), "resumed twice: {prefills:?}");
}

/// 10b. The real start hook, run the way Claude Code runs it: in a new
///      session, with no controlling terminal (`/dev/tty` cannot be opened).
///      The agent starts through cmux's `claude` wrapper, which names the
///      pane's terminal for its hooks; the report still reaches the pane and
///      becomes the agent's record.
#[test]
fn a_start_hook_without_a_terminal_still_reports_for_its_agent() {
    let _exclusive = exclusive_process_test();
    if !Command::new("python3").arg("--version").output().is_ok_and(|out| out.status.success()) {
        eprintln!("skipped: this test needs python3 on PATH (the stand-in agent)");
        return;
    }
    let harness = resume_harness("osc7577-detached-hook", None, None);
    let pane = new_pane(&harness, "detached");
    // The stand-in Claude (a process that is not a shell, as the hook's
    // agent lookup wants) starts its hook with setsid(2), then keeps running.
    let agent_bin = harness.dir.join("agent-bin");
    fs::create_dir_all(&agent_bin).unwrap();
    write_tool(
        &agent_bin,
        "claude",
        &format!(
            "#!/usr/bin/env python3\n\
             import subprocess, time\n\
             hook = subprocess.Popen([{hook:?}, '__agent-hook', 'claude', 'SessionStart'],\n\
             \x20   stdin=subprocess.PIPE, start_new_session=True)\n\
             hook.communicate(b'{{\"session_id\":\"detached-1\"}}\\n')\n\
             print('hook', 'exit', hook.returncode, flush=True)\n\
             time.sleep(600)\n",
            hook = bin(),
        ),
    );
    send_line(
        &harness.socket,
        pane.surface,
        &format!(
            "PATH='{}':\"$PATH\" CMUX_SESSIONS_DIR='{}' '{}' agent claude-wrapper",
            agent_bin.display(),
            harness.dir.join("ledger").display(),
            bin()
        ),
    );
    wait_for_screen(&harness.socket, pane.surface, "hook exit 0");
    let held = wait_records(
        &harness,
        &pane.terminal_id,
        "the detached hook's report was not kept",
        |held| held.len() == 1,
    );
    let argv = argv_of(&held[0]);
    assert_eq!(
        argv.iter().take(3).map(String::as_str).collect::<Vec<_>>(),
        ["claude", "--resume", "detached-1"],
        "{argv:?}"
    );
}

/// 11. Neovim, with cmux's plugin (found through the integrated shell's
///     `XDG_DATA_DIRS`): it reports `nvim -S <session>` for its own pid with
///     its directory, keeps the session current, comes back after a crash
///     with the same buffers and reports again, and clears its record when
///     the person quits.
#[test]
fn neovim_reports_resumes_after_a_crash_and_clears_on_quit() {
    let _exclusive = exclusive_process_test();
    // The Linux cmux-tui job installs Neovim; a host without it skips, loudly.
    if !Command::new("nvim").arg("--version").output().is_ok_and(|out| out.status.success()) {
        eprintln!("skipped: this test needs Neovim (0.9 or later) on PATH");
        return;
    }
    let mut harness = resume_harness("osc7577-nvim", None, None);
    let pane = new_pane(&harness, "nvim");
    let work = fs::canonicalize(&harness.dir).unwrap().join("project");
    fs::create_dir_all(&work).unwrap();
    fs::write(work.join("first.txt"), "first-buffer-marker\n").unwrap();
    fs::write(work.join("second.txt"), "second-buffer-marker\n").unwrap();
    fs::create_dir_all(harness.dir.join("xdg-config/nvim")).unwrap();
    fs::write(harness.dir.join("xdg-config/nvim/init.lua"), "vim.o.swapfile = false\n").unwrap();
    let shell_pid: u64 =
        shell_value(&harness, pane.surface, "pid", "$$").parse().expect("shell pid");
    send_line(&harness.socket, pane.surface, &format!("cd '{}' && nvim first.txt", work.display()));
    wait_for_screen(&harness.socket, pane.surface, "first-buffer-marker");
    let held =
        wait_records(&harness, &pane.terminal_id, "Neovim did not report", |held| held.len() == 1);
    let argv = argv_of(&held[0]);
    let state = fs::canonicalize(harness.dir.join("xdg-state")).unwrap();
    assert_eq!(argv.first().map(String::as_str), Some("nvim"), "{argv:?}");
    assert_eq!(argv.get(1).map(String::as_str), Some("-S"), "{argv:?}");
    let session = PathBuf::from(argv.get(2).expect("a session file"));
    assert!(
        session.starts_with(state.join("nvim/cmux-resume"))
            || session.starts_with(harness.dir.join("xdg-state/nvim/cmux-resume")),
        "the session is not in Neovim's state directory: {session:?}"
    );
    assert_eq!(held[0]["cwd"].as_str(), Some(work.display().to_string().as_str()));
    let nvim_pid = held[0]["owner_pid"].as_u64().expect("owner pid");
    assert_ne!(shell_pid, nvim_pid, "the record's owner is the shell, not Neovim");
    // A second buffer, in a split: the session follows.
    send_line(&harness.socket, pane.surface, "\u{1b}:vsplit second.txt");
    wait_for_screen(&harness.socket, pane.surface, "second-buffer-marker");
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    while !fs::read_to_string(&session).unwrap_or_default().contains("second.txt") {
        assert!(Instant::now() < deadline, "the session never named second.txt");
        std::thread::sleep(Duration::from_millis(50));
    }

    // The whole crash: the daemon and every host die, a new daemon restores.
    // One restore: killing only the pane's shell and host respawns it twice,
    // and a second respawn before the slow-starting Neovim reports takes its
    // resume as failed (dropped, never retried, as the specification asks).
    let hosts = load_terminal_host_records(&harness.host_root()).unwrap_or_default();
    harness.sigkill();
    for (_, record) in &hosts {
        // SAFETY: each record PID is a terminal host this harness started.
        unsafe { libc::kill(record.host_pid as libc::pid_t, libc::SIGKILL) };
    }
    harness.restart();
    wait_for_new_incarnation(&harness, &pane.terminal_id, &pane.incarnation);
    // The resumed Neovim reports again, for its own new pid and the same
    // session file.
    let held =
        wait_records(&harness, &pane.terminal_id, "the resumed Neovim did not report", |held| {
            held.len() == 1
                && held[0]["state"] == "active"
                && held[0]["owner_pid"].as_u64() != Some(nvim_pid)
        });
    assert_eq!(argv_of(&held[0]), argv, "the resumed Neovim changed its session file");
    assert_eq!(
        respawn_prefills(&harness, &pane.terminal_id).last().map(String::as_str),
        Some("program")
    );
    // Ask the resumed Neovim itself which files it has open. Its full-screen
    // UI covers the restore banner, and the restored screen still shows the
    // old Neovim's text, so the screen alone proves nothing.
    let surface = new_surface_of(&harness, &pane.terminal_id);
    send_line(
        &harness.socket,
        surface,
        "\u{1b}:echo 'open=' . join(sort(map(getbufinfo({'buflisted':1}), {_, b -> fnamemodify(b.name, ':t')})), ',') . ' windows=' . winnr('$')",
    );
    let deadline = Instant::now() + test_timeout(Duration::from_secs(20));
    loop {
        let text = pane_screen(&harness, &pane.terminal_id);
        if text.contains("open=first.txt,second.txt windows=2") {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "Neovim did not come back with both buffers in a split (prefilled {:?}): {text}\ndaemon: {}",
            respawn_prefills(&harness, &pane.terminal_id),
            daemon_stderr(&harness)
        );
        std::thread::sleep(Duration::from_millis(50));
    }

    // A quit the person asks for clears the record and removes the session.
    let surface = new_surface_of(&harness, &pane.terminal_id);
    send_line(&harness.socket, surface, "\u{1b}:qa!");
    wait_records(&harness, &pane.terminal_id, "the quit kept the record", <[_]>::is_empty);
    assert!(!session.exists(), "the quit kept the session file");
}

/// Every tab of every workspace, in order, with what identifies it: the
/// workspace, its pane index, the tab's id, name and terminal id.
fn layout(harness: &RecoveryHarness) -> Vec<serde_json::Value> {
    let tree = request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"}));
    let mut tabs = Vec::new();
    for workspace in tree["workspaces"].as_array().into_iter().flatten() {
        let panes = workspace["screens"]
            .as_array()
            .into_iter()
            .flatten()
            .flat_map(|screen| screen["panes"].as_array().into_iter().flatten());
        // Stable identity only: the runtime pane and terminal numbers change
        // with a daemon restart, and a plain shell of another workspace comes
        // back parked (lazy start) until it is shown.
        for (pane_index, pane) in panes.enumerate() {
            for (tab_index, tab) in pane["tabs"].as_array().into_iter().flatten().enumerate() {
                tabs.push(serde_json::json!({
                    "workspace": workspace["name"],
                    "workspace_id": workspace["id"],
                    "pane": pane_index,
                    "position": tab_index,
                    "tab": tab["tab_resource_id"],
                    "name": tab["name"],
                    "terminal": tab["terminal_resource_id"],
                }));
            }
        }
    }
    tabs
}

/// 10. Crash and reboot recovery resumes a session in its ORIGINAL tab: the
///     daemon and every host die (a crash, then a reboot), and after the next
///     start the same tab (id, name, pane, position) runs its own resume
///     command; no tab or workspace is added beside it.
#[test]
fn a_crash_resumes_the_program_in_its_original_tab_and_adds_no_tab() {
    let _exclusive = exclusive_process_test();
    let mut harness = resume_harness("osc7577-in-place", None, None);
    let _left = new_pane(&harness, "left");
    let pane = new_pane(&harness, "in-place");
    request(
        &harness.socket,
        serde_json::json!({"cmd":"rename-surface","surface":pane.surface,"name":"agent-tab"}),
    );
    send_line(&harness.socket, pane.surface, "resumable in-place");
    wait_records(&harness, &pane.terminal_id, "resumable did not report", |held| held.len() == 1);
    let before = layout(&harness);
    assert!(
        before.iter().any(|tab| tab["tab"].is_string() && tab["name"] == "agent-tab"),
        "{before:?}"
    );
    let hosts = load_terminal_host_records(&harness.host_root()).unwrap_or_default();
    harness.sigkill();
    for (_, record) in &hosts {
        // SAFETY: each record PID is a terminal host this harness started.
        unsafe { libc::kill(record.host_pid as libc::pid_t, libc::SIGKILL) };
    }
    harness.restart();
    wait_for_new_incarnation(&harness, &pane.terminal_id, &pane.incarnation);
    let deadline = Instant::now() + test_timeout(Duration::from_secs(20));
    loop {
        let text = pane_screen(&harness, &pane.terminal_id);
        let after = text.rsplit_once("session restored").map(|(_, tail)| tail).unwrap_or_default();
        if after.contains("resumed-7577:[in-place]") {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "the original tab did not resume (prefilled {:?}): {text}\ndaemon: {}",
            respawn_prefills(&harness, &pane.terminal_id),
            daemon_stderr(&harness)
        );
        std::thread::sleep(Duration::from_millis(50));
    }
    let after = layout(&harness);
    // A hidden plain shell comes back parked (lazy start): the same tab,
    // with no terminal until it is shown.
    let mut before = before;
    for (kept, now) in before.iter_mut().zip(&after) {
        if now["terminal"].is_null() && now["tab"] == kept["tab"] {
            kept["terminal"] = serde_json::Value::Null;
        }
    }
    assert_eq!(after, before, "recovery moved, renamed or added tabs");
}

/// A stand-in agent CLI: a python process (not a shell, so the hook helper
/// takes it as the CLI) that runs the pane's hook helper for a session start
/// the way the installed hook command does, waits for the file `go`, runs
/// the session end, then keeps running.
const FAKE_AGENT_CLI: &str = r#"#!/usr/bin/env python3
import os, subprocess, sys, time
hook = os.environ["CMUX_TUI_HOOK"]
# Words after the sixth are the flags the CLI was started with: unused.
source, start, end, start_payload, end_payload, go = sys.argv[1:7]
subprocess.run([hook, source, start], input=start_payload.encode(), stdout=subprocess.DEVNULL)
print("cli-started", flush=True)
while not os.path.exists(go):
    time.sleep(0.05)
subprocess.run([hook, source, end], input=end_payload.encode(), stdout=subprocess.DEVNULL)
print("cli-ended", flush=True)
time.sleep(600)
"#;

/// The ledger lines of `harness` for `session`.
fn ledger_lines(harness: &RecoveryHarness, session: &str) -> Vec<serde_json::Value> {
    let dir = harness.dir.join("ledger");
    fs::read_dir(&dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|entry| entry.path().extension().is_some_and(|ext| ext == "jsonl"))
        .flat_map(|entry| {
            fs::read_to_string(entry.path())
                .unwrap_or_default()
                .lines()
                .map(str::to_string)
                .collect::<Vec<_>>()
        })
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(&line).ok())
        .filter(|line| line["session"] == session)
        .collect()
}

/// One agent CLI's session in a pane: its start hook writes a ledger line
/// and reports the CLI's resume command over OSC 7577 for the CLI's own
/// process; its end hook, when the person ended it, writes the end and
/// clears the record.
fn agent_cli_session_is_recorded(
    cli: &str,
    (start, end): (&str, &str),
    id_key: &str,
    session: &str,
    resume: &[&str],
) {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness(&format!("ledger-{cli}"), None, None);
    let pane = new_pane(&harness, cli);
    let go = harness.dir.join(format!("go-{cli}"));
    let cwd = fs::canonicalize(&harness.dir).unwrap().display().to_string();
    let start_payload = serde_json::json!({id_key: session, "cwd": cwd, "source": "startup"});
    let end_payload =
        serde_json::json!({id_key: session, "cwd": cwd, "reason": "prompt_input_exit"});
    send_line(
        &harness.socket,
        pane.surface,
        &format!(
            "fake-agent-cli {cli} {start} {end} '{start_payload}' '{end_payload}' '{}'",
            go.display()
        ),
    );
    let held =
        wait_records(&harness, &pane.terminal_id, &format!("{cli} reported no resume"), |held| {
            held.len() == 1
        });
    assert_eq!(argv_of(&held[0]), resume, "{cli} resume argv");
    assert_eq!(held[0]["cwd"].as_str(), Some(cwd.as_str()));
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    let started = loop {
        let lines = ledger_lines(&harness, session);
        if let Some(line) = lines.iter().find(|line| line["event"] == "start") {
            break line.clone();
        }
        assert!(Instant::now() < deadline, "{cli}: no ledger start line");
        std::thread::sleep(Duration::from_millis(50));
    };
    let expected = serde_json::json!(resume);
    assert_eq!(started["resume"], expected, "{started}");
    assert_eq!(started["pid"], held[0]["owner_pid"], "{started}");
    assert_eq!(
        started["cmux"]["terminal"].as_str().map(|id| !id.is_empty()),
        Some(true),
        "{started}"
    );
    fs::write(&go, "").unwrap();
    wait_records(
        &harness,
        &pane.terminal_id,
        &format!("{cli}: the end kept the record"),
        <[_]>::is_empty,
    );
    assert!(
        ledger_lines(&harness, session)
            .iter()
            .any(|line| line["event"] == "end" && line["reason"] == "prompt_input_exit"),
        "{cli}: no ledger end line"
    );
}

/// 11. Claude Code: `claude --resume <id>`.
#[test]
fn a_claude_session_is_in_the_ledger_and_resumes_with_claude_resume() {
    agent_cli_session_is_recorded(
        "claude",
        ("SessionStart", "SessionEnd"),
        "session_id",
        "6b0f2a1c-5d3e-4f7a-9b8c-0d1e2f3a4b5c",
        &["claude", "--resume", "6b0f2a1c-5d3e-4f7a-9b8c-0d1e2f3a4b5c"],
    );
}

/// 12. Codex: `codex resume <id>`.
#[test]
fn a_codex_session_is_in_the_ledger_and_resumes_with_codex_resume() {
    agent_cli_session_is_recorded(
        "codex",
        ("SessionStart", "SessionEnd"),
        "session_id",
        "019ad3f0-1111-7222-8333-944455556666",
        &["codex", "resume", "019ad3f0-1111-7222-8333-944455556666"],
    );
}

/// 13. Gemini CLI: `gemini --resume <id>`.
#[test]
fn a_gemini_session_is_in_the_ledger_and_resumes_with_gemini_resume() {
    agent_cli_session_is_recorded(
        "gemini",
        ("SessionStart", "SessionEnd"),
        "session_id",
        "gem-2f3a4b5c",
        &["gemini", "--resume", "gem-2f3a4b5c"],
    );
}

/// 14. Antigravity (`agy`) with its hooks installed: `agy --conversation <id>`.
#[test]
fn an_antigravity_session_is_in_the_ledger_and_resumes_with_agy_conversation() {
    agent_cli_session_is_recorded(
        "antigravity",
        ("SessionStart", "SessionEnd"),
        "conversation_id",
        "a12907f0-4506-48bd-abec-f72c05ac2b51",
        &["agy", "--conversation", "a12907f0-4506-48bd-abec-f72c05ac2b51"],
    );
}

/// 15. Cursor Agent: `cursor-agent --resume <id>`.
#[test]
fn a_cursor_session_is_in_the_ledger_and_resumes_with_cursor_agent_resume() {
    agent_cli_session_is_recorded(
        "cursor",
        ("sessionStart", "sessionEnd"),
        "conversation_id",
        "cur-0d1e2f3a",
        &["cursor-agent", "--resume", "cur-0d1e2f3a"],
    );
}

#[path = "program_resume_model.rs"]
mod model;

/// A shell the daemon starts anew has that daemon's environment: nothing of the environment an
/// earlier daemon had comes back with the terminal.
#[test]
fn a_restored_shell_has_the_environment_of_the_daemon_that_restores_it() {
    const NAMES: [&str; 2] = ["CMUX_TOKEN", "FROM_THE_FIRST_DAEMON"];
    let mut harness = resume_harness("restored-env", None, None);
    harness.sigkill();
    harness.extra_env.extend(NAMES.map(|name| (name.to_string(), "first".to_string())));
    harness.restart();
    let pane = new_pane(&harness, "restored-env");
    let ask = "${CMUX_TOKEN:-none}-${FROM_THE_FIRST_DAEMON:-none}";
    assert_eq!(shell_value(&harness, pane.surface, "before", ask), "first-first");

    harness.sigkill();
    harness.extra_env.retain(|(name, _)| !NAMES.contains(&name.as_str()));
    harness.restart();
    // The shell itself goes on across the restart, with its own environment; a lost one is new.
    kill_pane_shell_and_host(&harness, &pane.terminal_id);
    wait_for_new_incarnation(&harness, &pane.terminal_id, &pane.incarnation);
    let surface = new_surface_of(&harness, &pane.terminal_id);
    wait_for_screen(&harness.socket, surface, "");
    assert_eq!(shell_value(&harness, surface, "after", ask), "none-none");
}
