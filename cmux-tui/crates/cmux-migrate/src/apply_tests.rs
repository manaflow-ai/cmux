use std::collections::BTreeMap;

use super::*;
use crate::plan::{Agent, Carry, CarryKind, ChatRef, Project, Repo, Source, SourceKind};

#[derive(Default)]
struct FakeCloud {
    calls: Vec<String>,
    files: BTreeMap<String, String>,
    fail_create: bool,
    missing: Vec<String>,
    made: usize,
    /// An exec whose command contains this fails.
    fail_exec: Option<String>,
    headless: bool,
    /// What `open_first_chat` answers; when set, the create times no reply of its own.
    first_chat: Option<Result<(), String>>,
}

impl Cloud for FakeCloud {
    fn create_machine(
        &mut self,
        name: &str,
        repo: Option<&str>,
        toml: &str,
    ) -> Result<Created, String> {
        self.calls.push(format!("create {name} {} {}", repo.unwrap_or("-"), toml.lines().count()));
        if self.fail_create {
            return Err("no room".into());
        }
        self.made += 1;
        Ok(Created {
            machine_id: format!("m{}", self.made),
            checkout: None,
            first_chat_ms: self.first_chat.is_none().then_some(42_000),
        })
    }
    fn deliver_secrets(&mut self, machine: &str, names: &[String]) -> Result<Vec<String>, String> {
        self.calls.push(format!("secrets {machine} {}", names.join(",")));
        Ok(self.missing.clone())
    }
    fn write_file(&mut self, machine: &str, path: &str, text: &str) -> Result<(), String> {
        self.calls.push(format!("write {machine} {path}"));
        self.files.insert(format!("{machine}:{path}"), text.to_owned());
        Ok(())
    }
    fn exec(&mut self, machine: &str, command: &str) -> Result<String, String> {
        self.calls.push(format!("exec {machine} {command}"));
        if self.fail_exec.as_deref().is_some_and(|f| command.contains(f)) {
            return Err("exit 1: patch does not apply".into());
        }
        Ok(String::new())
    }
    fn carries_files(&self) -> bool {
        !self.headless
    }
    fn delete_machine(&mut self, machine: &str) -> Result<(), String> {
        self.calls.push(format!("delete {machine}"));
        Ok(())
    }
    fn open_first_chat(&mut self, machine: &str, checkout: &str) -> Option<Result<(), String>> {
        let answer = self.first_chat.clone()?;
        self.calls.push(format!("first-chat {machine} {checkout}"));
        Some(answer)
    }
}

struct FakeLocal {
    files: BTreeMap<String, String>,
    patch: LocalWork,
    /// Each `now_ms` is this much later than the one before (0: the clock stands still).
    tick_ms: i64,
    reads: std::cell::Cell<i64>,
}

impl Local for FakeLocal {
    fn read_text(&self, path: &str, max: u64) -> Option<String> {
        self.files.get(path).filter(|t| t.len() as u64 <= max).cloned()
    }
    fn files(&self, path: &str) -> Vec<(String, u64)> {
        self.files
            .iter()
            .filter(|(p, _)| *p == path || p.starts_with(&format!("{path}/")))
            .map(|(p, t)| (p.clone(), t.len() as u64))
            .collect()
    }
    fn work_patch(&self, _: &Source, _: &str, _checkout: &str) -> Result<LocalWork, String> {
        Ok(self.patch.clone())
    }
    fn now_ms(&self) -> i64 {
        let reads = self.reads.get();
        self.reads.set(reads + 1);
        1_000 + reads * self.tick_ms
    }
}

fn plan() -> Plan {
    let mut plan = Plan::new(Source {
        kind: SourceKind::Laptop,
        label: "mac".into(),
        id: "laptop:mac".into(),
    });
    let mut machine = crate::plan::MachineConfig::default();
    machine.secret_names.insert("STRIPE_KEY".into());
    machine.setup.push("bun install".into());
    plan.projects.push(Project {
        key: "~/code/app".into(),
        name: "app".into(),
        repo: Some(Repo {
            url: Some("git@github.com:acme/app.git".into()),
            path: Some("~/code/app".into()),
            dirty_files: 2,
            ..Repo::default()
        }),
        machine,
        chats: vec![ChatRef {
            agent: Agent::Claude,
            path: "~/.claude/projects/-Users-me-code-app/abc.jsonl".into(),
        }],
        checked: true,
        ..Project::default()
    });
    plan.projects.push(Project {
        key: "~/code/off".into(),
        name: "off".into(),
        checked: false,
        ..Project::default()
    });
    for (kind, path) in [
        (CarryKind::Shell, "~/.zshrc"),
        (CarryKind::AgentSettings, "~/.claude"),
        (CarryKind::AgentLogin, "~/.claude/.credentials.json"),
    ] {
        plan.carry.push(Carry { kind, path: path.into(), bytes: 0, agent: None, checked: true });
    }
    plan
}

fn local() -> FakeLocal {
    let mut files = BTreeMap::new();
    files.insert("~/.zshrc".into(), "alias g=git\n".into());
    files.insert("~/.claude/settings.json".into(), "{}".into());
    files.insert("~/.claude/.credentials.json".into(), "TOKEN-VALUE".into());
    files.insert("~/.claude/projects/-Users-me-code-app/abc.jsonl".into(), "{\"m\":1}\n".into());
    FakeLocal {
        files,
        patch: LocalWork {
            bundle: "YnVuZGxl".into(),
            work: Some("feedface".into()),
            files: 2,
            ..LocalWork::default()
        },
        tick_ms: 0,
        reads: std::cell::Cell::new(0),
    }
}

#[test]
fn applies_every_checked_step_and_never_sends_a_login() {
    let (mut ledger, mut cloud, local) = (Ledger::new(), FakeCloud::default(), local());
    let mut events = Vec::new();
    let out = apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |e| events.push(e.clone()));
    assert_eq!(out.failed, 0, "{events:?}");
    assert!(
        cloud.calls[0].starts_with("create app https://github.com/acme/app "),
        "{:?}",
        cloud.calls
    );
    assert!(!cloud.calls.iter().any(|c| c.contains("create off")));
    assert!(
        cloud
            .calls
            .iter()
            .any(|c| c.contains("git bundle verify") && c.contains("/home/cmux/work/app"))
    );
    assert!(cloud.calls.contains(&"secrets m1 STRIPE_KEY".to_owned()));
    assert!(
        cloud.files.contains_key("m1:/home/cmux/.claude/projects/-home-cmux-work-app/abc.jsonl")
    );
    assert!(cloud.files.contains_key("m1:/home/cmux/.zshrc"));
    assert!(cloud.files.contains_key("m1:/home/cmux/.claude/settings.json"));
    assert!(!cloud.files.values().any(|t| t.contains("TOKEN-VALUE")));
    let entry = ledger.entry("laptop:mac", "~/code/app").unwrap();
    assert_eq!(entry.machine_id.as_deref(), Some("m1"));
    assert_eq!(entry.first_chat_ms, Some(43_000));
    assert_eq!(
        entry.done,
        ["create-machine", "carry-worktree", "deliver-secrets", "move-chats", "carry-files"]
    );
    // Machine-wide carry is recorded on each machine's project, never as an entry that counts.
    assert!(ledger.entry("laptop:mac", MACHINE_WIDE).is_none());
    assert_eq!(ledger.stats().attempted, 1);
}

/// Each step reports one event, so the app's progress (events over `step_count`) ends at 1, on a
/// first run, a rerun and a run limited by `--only`.
#[test]
fn every_counted_step_reports_one_event() {
    let (mut ledger, local) = (Ledger::new(), local());
    for only in [vec![], vec!["~/code/off".to_owned()], vec![]] {
        let mut events = 0;
        apply(&plan(), &only, &mut ledger, &mut FakeCloud::default(), &local, &mut |_| events += 1);
        assert_eq!(events, step_count(&plan(), &only), "only {only:?}");
    }
    assert!(step_count(&plan(), &[]) > step_count(&plan(), &["~/code/off".to_owned()]));
}

#[test]
fn a_rerun_makes_nothing_twice() {
    let (mut ledger, mut cloud, local) = (Ledger::new(), FakeCloud::default(), local());
    apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |_| {});
    let mut again = FakeCloud::default();
    let out = apply(&plan(), &[], &mut ledger, &mut again, &local, &mut |_| {});
    assert!(again.calls.is_empty(), "{:?}", again.calls);
    assert_eq!(out.done, 0);
}

#[test]
fn a_failed_create_skips_its_project_and_resumes_next_time() {
    let (mut ledger, local) = (Ledger::new(), local());
    let mut cloud = FakeCloud { fail_create: true, ..FakeCloud::default() };
    let out = apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |_| {});
    assert_eq!(out.failed, 2, "create, and carry-files with no machine");
    assert_eq!(cloud.calls.len(), 1);
    assert_eq!(ledger.entry("laptop:mac", "~/code/app").unwrap().stage, Stage::Failed);
    let mut cloud = FakeCloud::default();
    let out = apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |_| {});
    assert_eq!(out.failed, 0);
    assert_eq!(ledger.entry("laptop:mac", "~/code/app").unwrap().stage, Stage::Done);
}

#[test]
fn missing_secrets_are_named_not_failed() {
    let (mut ledger, local) = (Ledger::new(), local());
    let mut cloud = FakeCloud { missing: vec!["STRIPE_KEY".into()], ..FakeCloud::default() };
    let mut said = String::new();
    apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |e| {
        if let Event::Done { step, detail, .. } = e
            && step == "deliver-secrets"
        {
            said = detail.clone();
        }
    });
    assert!(said.contains("cmux cloud secret set NAME): STRIPE_KEY"), "{said}");
}

#[test]
fn undo_deletes_what_was_made() {
    let (mut ledger, mut cloud, local) = (Ledger::new(), FakeCloud::default(), local());
    apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |_| {});
    let out = undo("laptop:mac", &mut ledger, &mut cloud, &mut |_| {});
    assert_eq!(out.done, 1);
    assert!(cloud.calls.contains(&"delete m1".to_owned()));
    assert_eq!(ledger.entry("laptop:mac", "~/code/app").unwrap().stage, Stage::Undone);
}

#[test]
fn urls_paths_and_secret_files() {
    assert_eq!(https_clone_url("git@github.com:acme/app.git"), "https://github.com/acme/app");
    assert_eq!(https_clone_url("ssh://git@gitlab.com/a/b.git"), "https://gitlab.com/a/b");
    assert_eq!(https_clone_url("https://x:tok@github.com/a/b"), "https://github.com/a/b");
    assert_eq!(
        chat_destination("~/.codex/sessions/2026/a.jsonl", "/home/cmux/work/app"),
        "/home/cmux/.codex/sessions/2026/a.jsonl"
    );
    for secret in
        ["~/.ssh/id_ed25519", "~/.codex/auth.json", "~/.aws/credentials", "~/x/server.pem"]
    {
        assert!(is_secret_file(secret), "{secret}");
    }
    assert!(!is_secret_file("~/.ssh/config"));
}

#[test]
fn a_stale_machine_wide_entry_is_not_a_project() {
    let mut ledger = Ledger::new();
    ledger.entry_mut("laptop:mac", MACHINE_WIDE);
    ledger.entry_mut("laptop:mac", "~/code/app").stage = Stage::Done;
    let stats = ledger.stats();
    assert_eq!((stats.attempted, stats.done), (1, 1));
}

#[test]
fn files_reach_a_machine_a_later_run_makes() {
    let (mut ledger, local) = (Ledger::new(), local());
    let mut two = plan();
    two.projects[1].checked = true;
    two.projects[1].name = "off".into();
    let only_app = ["~/code/app".to_owned()];
    let mut cloud = FakeCloud::default();
    apply(&two, &only_app, &mut ledger, &mut cloud, &local, &mut |_| {});
    assert!(cloud.files.contains_key("m1:/home/cmux/.zshrc"));
    // The next run makes the second machine: the files go to it, and only to it.
    let mut cloud = FakeCloud { made: 1, ..FakeCloud::default() };
    apply(&two, &[], &mut ledger, &mut cloud, &local, &mut |_| {});
    assert!(cloud.files.contains_key("m2:/home/cmux/.zshrc"), "{:?}", cloud.calls);
    assert!(!cloud.files.keys().any(|k| k.starts_with("m1:")), "{:?}", cloud.calls);
    // And a third run writes nothing.
    let mut cloud = FakeCloud { made: 2, ..FakeCloud::default() };
    apply(&two, &[], &mut ledger, &mut cloud, &local, &mut |_| {});
    assert!(cloud.calls.is_empty(), "{:?}", cloud.calls);
}

#[test]
fn a_chat_folder_moves_as_its_transcripts() {
    let (mut ledger, mut cloud, mut local) = (Ledger::new(), FakeCloud::default(), local());
    local.files.clear();
    local
        .files
        .insert("~/.claude/projects/-Users-me-code-app/s1.jsonl".into(), "{\"m\":1}\n".into());
    local.files.insert(
        "~/.claude/projects/-Users-me-code-app/s1/subagents/a.jsonl".into(),
        "{\"m\":2}\n".into(),
    );
    local.files.insert("~/.claude/projects/-Users-me-code-app/notes.txt".into(), "x".into());
    let mut plan = plan();
    plan.carry.clear();
    plan.projects[0].chats = vec![ChatRef {
        agent: Agent::Claude,
        path: "~/.claude/projects/-Users-me-code-app".into(),
    }];
    let mut said = String::new();
    let out = apply(&plan, &[], &mut ledger, &mut cloud, &local, &mut |e| {
        if let Event::Done { step, detail, .. } = e
            && step == "move-chats"
        {
            said = detail.clone();
        }
    });
    assert_eq!(out.failed, 0);
    let to = "m1:/home/cmux/.claude/projects/-home-cmux-work-app";
    assert!(cloud.files.contains_key(&format!("{to}/s1.jsonl")), "{:?}", cloud.files.keys());
    assert!(cloud.files.contains_key(&format!("{to}/s1/subagents/a.jsonl")));
    assert!(!cloud.files.keys().any(|k| k.ends_with("notes.txt")));
    assert!(said.starts_with("2 chat histories"), "{said}");
}

#[test]
fn a_cursor_folder_without_transcripts_is_left_and_said() {
    let mut local = local();
    local.files.insert("~/Library/Cursor/ws1/state.vscdb".into(), "bin".into());
    assert_eq!(chat_files(&local, "~/Library/Cursor/ws1"), ["~/Library/Cursor/ws1"]);
    assert_eq!(chat_files(&local, "~/.zshrc"), ["~/.zshrc"]);
}

#[test]
fn local_work_goes_as_a_bundle_and_a_rerun_resumes_where_it_failed() {
    let (mut ledger, mut local) = (Ledger::new(), local());
    local.patch = LocalWork {
        bundle: "YnVuZGxl".into(),
        head: Some("0123abcd".into()),
        work: Some("feedface".into()),
        base: Some("00aa".into()),
        branch: Some("feature/x".into()),
        commits: 1,
        files: 2,
    };
    let mut cloud = FakeCloud { fail_exec: Some("read-tree".into()), ..FakeCloud::default() };
    let out = apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |_| {});
    assert_eq!(out.failed, 1, "{:?}", cloud.calls);
    assert_eq!(
        cloud.files.get("m1:/home/cmux/.cmux/migrate/worktree.bundle.b64").map(String::as_str),
        Some("YnVuZGxl")
    );
    let execs: Vec<&String> = cloud.calls.iter().filter(|c| c.starts_with("exec ")).collect();
    assert!(execs[0].contains("base64 -d") && execs[0].contains("git fetch -q"), "{execs:?}");
    assert!(execs[0].contains("'+refs/cmux-migrate/*:refs/cmux-migrate/*'"), "{execs:?}");
    assert!(execs[1].contains("git checkout -q -B 'feature/x' '0123abcd'"), "{execs:?}");
    assert!(execs[1].contains("git fetch -q origin '0123abcd'"), "{execs:?}");
    let entry = ledger.entry("laptop:mac", "~/code/app").unwrap();
    for part in ["carry-worktree:bundle", "carry-worktree:head"] {
        assert!(entry.done.contains(&part.to_owned()), "{:?}", entry.done);
    }
    // The rerun neither sends the bundle again nor checks out again: only the work.
    let mut cloud = FakeCloud::default();
    let out = apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |_| {});
    assert_eq!(out.failed, 0, "{:?}", cloud.calls);
    let execs: Vec<&String> = cloud.calls.iter().filter(|c| c.starts_with("exec ")).collect();
    assert_eq!(execs.len(), 1, "{execs:?}");
    assert!(execs[0].contains("git read-tree -u -m HEAD 'feedface' && git reset -q"));
    assert!(!cloud.calls.iter().any(|c| c.starts_with("write ") && c.contains("bundle")));
    let entry = ledger.entry("laptop:mac", "~/code/app").unwrap();
    assert!(entry.done.contains(&"carry-worktree".to_owned()));
    assert!(!entry.done.iter().any(|d| d.starts_with("carry-worktree:")), "{:?}", entry.done);
}

#[test]
fn the_headless_route_skips_carry_and_does_not_fail() {
    let (mut ledger, local) = (Ledger::new(), local());
    let mut cloud = FakeCloud { headless: true, ..FakeCloud::default() };
    let mut skipped = Vec::new();
    let out = apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |e| {
        if let Event::Skipped { step, .. } = e {
            skipped.push(step.clone());
        }
    });
    assert_eq!(out.failed, 0);
    for step in ["carry-worktree", "move-chats", "carry-files"] {
        assert!(skipped.iter().any(|s| s == step), "{step}: {skipped:?}");
    }
    assert!(!cloud.calls.iter().any(|c| c.starts_with("write ") || c.starts_with("exec ")));
    // Not recorded as done: a later run in the app carries it.
    assert!(!ledger.is_done("laptop:mac", "~/code/app", "carry-worktree"));
}

#[test]
fn remote_checkouts_are_read_on_the_source() {
    let ssh = Source { kind: SourceKind::SshHost, label: "box".into(), id: "ssh:me@box".into() };
    let PatchRoute::Remote { program, args } = patch_route(&ssh, "/srv/app") else {
        panic!("ssh reads remotely")
    };
    assert_eq!(program, "ssh");
    assert!(args.contains(&"me@box".to_owned()));
    let cs = Source { kind: SourceKind::Codespaces, label: "cs".into(), id: "codespaces".into() };
    let PatchRoute::Remote { args, .. } = patch_route(&cs, "fluffy-x") else { panic!() };
    assert_eq!(args[..4], ["codespace", "ssh", "-c", "fluffy-x"]);
    let coder = Source { kind: SourceKind::Coder, label: "Coder".into(), id: "coder".into() };
    assert!(matches!(patch_route(&coder, "a/b"), PatchRoute::Unsupported(_)));
    let mac = Source { kind: SourceKind::Laptop, label: "mac".into(), id: "laptop:mac".into() };
    assert_eq!(patch_route(&mac, "~/code/app"), PatchRoute::Local);
}

#[test]
fn an_unsupported_remote_skips_carry_worktree_with_a_note() {
    let (mut ledger, mut cloud, local) = (Ledger::new(), FakeCloud::default(), local());
    let mut plan = plan();
    plan.source =
        Source { kind: SourceKind::Daytona, label: "Daytona".into(), id: "daytona".into() };
    let mut why = String::new();
    let out = apply(&plan, &[], &mut ledger, &mut cloud, &local, &mut |e| {
        if let Event::Skipped { step, why: w, .. } = e
            && step == "carry-worktree"
        {
            why = w.clone();
        }
    });
    assert_eq!(out.failed, 0);
    assert!(why.contains("push it"), "{why}");
}

#[test]
fn an_unreadable_checkout_or_an_oversized_bundle_is_an_error() {
    assert!(parse_work("cd: no such dir\n").is_err());
    let huge = format!(
        "@@cmux-migrate:bundle@@\n{}\n@@cmux-migrate:end@@\n",
        "A".repeat(MAX_BUNDLE_BYTES / 3 * 4 + 8)
    );
    assert!(parse_work(&huge).unwrap_err().contains("push it"));
}

#[test]
fn the_ledger_is_handed_out_after_every_step_with_the_machine_id_first() {
    let (mut ledger, mut cloud, local) = (Ledger::new(), FakeCloud::default(), local());
    let mut seen: Vec<Ledger> = Vec::new();
    let out = apply_saving(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |_| {}, &mut |l| {
        seen.push(l.clone());
    });
    let steps = out.done.saturating_add(out.skipped).saturating_add(out.failed);
    assert_eq!(seen.len(), steps);
    // The first checkpoint follows create-machine: a crash after it still knows the machine.
    let first = seen.first().and_then(|l| l.entry("laptop:mac", "~/code/app")).unwrap();
    assert_eq!(first.machine_id.as_deref(), Some("m1"));
    assert_eq!(first.done, ["create-machine"]);
    assert_eq!(seen.last(), Some(&ledger));
}

#[test]
fn the_first_chat_is_timed_from_the_move_start_once_every_step_is_done() {
    let mut cloud = FakeCloud { first_chat: Some(Ok(())), ..FakeCloud::default() };
    let local = FakeLocal { tick_ms: 64_000, ..local() };
    let mut ledger = Ledger::new();
    let mut events = Vec::new();
    let out = apply(&plan(), &[], &mut ledger, &mut cloud, &local, &mut |e| events.push(e.clone()));
    assert_eq!(out.failed, 0, "{events:?}");
    // After every step, the machine-wide carry too, and in the project's checkout.
    assert_eq!(cloud.calls.last().unwrap(), "first-chat m1 /home/cmux/work/app");
    let entry = ledger.entry("laptop:mac", "~/code/app").unwrap();
    assert_eq!((entry.started_ms, entry.first_chat_ms), (Some(1_000), Some(65_000)));
    assert_eq!(ledger.stats().median_first_chat_ms, Some(64_000));
    assert!(events.iter().any(|e| matches!(e,
        Event::Done { step, detail, .. } if step == "first-chat" && detail == "ready 64.0 s after the move started")));
    // Timed once: a rerun opens no second chat.
    let mut again = FakeCloud { first_chat: Some(Ok(())), ..FakeCloud::default() };
    apply(&plan(), &[], &mut ledger, &mut again, &local, &mut |_| {});
    assert!(again.calls.is_empty(), "{:?}", again.calls);
}

#[test]
fn a_chat_that_does_not_open_is_said_and_left_unmeasured() {
    let mut cloud =
        FakeCloud { first_chat: Some(Err("the app is signed out".into())), ..FakeCloud::default() };
    let mut ledger = Ledger::new();
    let out = apply(&plan(), &[], &mut ledger, &mut cloud, &local(), &mut |_| {});
    assert_eq!(out.failed, 1);
    let entry = ledger.entry("laptop:mac", "~/code/app").unwrap();
    assert_eq!((entry.stage, entry.first_chat_ms), (Stage::Done, None));
    // The move itself stands: the next run only opens the chat.
    let mut again = FakeCloud { first_chat: Some(Ok(())), ..FakeCloud::default() };
    apply(&plan(), &[], &mut ledger, &mut again, &local(), &mut |_| {});
    assert_eq!(again.calls, ["first-chat m1 /home/cmux/work/app"]);
}

#[test]
fn a_failed_project_opens_no_chat() {
    let mut cloud =
        FakeCloud { first_chat: Some(Ok(())), fail_create: true, ..FakeCloud::default() };
    apply(&plan(), &[], &mut Ledger::new(), &mut cloud, &local(), &mut |_| {});
    assert!(!cloud.calls.iter().any(|c| c.starts_with("first-chat")), "{:?}", cloud.calls);
}

/// `--only` takes a key, its path written out or a unique machine name; anything else is refused
/// instead of quietly running only the machine-wide carry (RFD 0173, measured on a real host).
#[test]
fn resolve_only_takes_key_path_or_name_and_refuses_the_rest() {
    let plan = plan();
    let home = Some("/Users/me");
    let ok = |words: &[&str]| {
        let words: Vec<String> = words.iter().map(|w| (*w).to_owned()).collect();
        resolve_only(&plan, &words, home)
    };
    assert_eq!(ok(&[]), Ok(vec![]));
    assert_eq!(ok(&["~/code/app"]), Ok(vec!["~/code/app".to_owned()]));
    assert_eq!(ok(&["/Users/me/code/app/"]), Ok(vec!["~/code/app".to_owned()]));
    assert_eq!(ok(&["app", "~/code/app"]), Ok(vec!["~/code/app".to_owned()]));
    assert_eq!(ok(&["off"]), Ok(vec!["~/code/off".to_owned()]));
    let err = ok(&["nope"]).unwrap_err();
    assert!(err.contains("--only nope") && err.contains("~/code/app, ~/code/off"), "{err}");

    let mut twins = plan.clone();
    twins.projects[1].name = "app".into();
    let words = vec!["app".to_owned()];
    let err = resolve_only(&twins, &words, home).unwrap_err();
    assert!(err.contains("2 projects") && err.contains("~/code/off"), "{err}");
}

/// The dry run shows what the limited apply runs: that project's steps and the machine-wide carry.
#[test]
fn selected_steps_is_what_a_limited_apply_runs() {
    let mut plan = plan();
    plan.projects[1].checked = true;
    let all = plan.steps().len();
    let only = vec!["~/code/off".to_owned()];
    let picked = selected_steps(&plan, &only);
    assert!(picked.len() < all);
    assert_eq!(picked.len(), step_count(&plan, &only));
    assert!(picked.iter().all(|s| matches!(step_project(s), "~/code/off" | MACHINE_WIDE)));
    assert!(picked.iter().any(|s| step_project(s) == "~/code/off"));
}
