//! A Claude classic 0.65.2.2 saved as stopped (`wasAgentRunning: false`,
//! binding `autoResume: false`) because it ran under a launcher resumes on
//! its own only when classic's hook store shows it live on that panel at
//! quit and classic's auto-resume setting is on. The fixture mirrors a real
//! classic save and hook store, without paths or environment.

use std::path::Path;

use serde_json::{Value, json};

use super::{AUTO_RESUME_KEY, ClaudeLiveness, HOOK_STORE, auto_resume_consent, defaults_path};
use crate::decode;
use crate::model::Agent;
use crate::read;
use crate::source::Finder;

const PANEL: &str = "D9572FE1-52E5-4C01-9448-BC7D97378F7A";
const SESSION: &str = "e1d5db88-aee2-4bd4-bd53-496152785a85";
const OTHER: &str = "0f2f8c1e-1111-4222-8333-444455556666";
const BUNDLE: &str = "com.cmuxterm.app";
/// The save's `createdAt`, just after the hook store's last update.
const SAVED_AT: f64 = 1_797_291_900.0;

/// The Claude terminal panel as classic 0.65.2.2 saved it.
fn claude_terminal() -> Value {
    json!({
        "agent": {"hadActivePromptTurn": false, "kind": "claude",
                  "launchCommand": {"launcher": "claude", "source": "environment"},
                  "permissionMode": "bypassPermissions", "sessionId": SESSION},
        "hasReceivedExplicitInput": true,
        "isRemoteTerminal": false,
        "resumeBinding": {"approvalPolicy": "auto", "autoResume": false, "checkpointId": SESSION,
                          "kind": "claude", "launchFlavor": {"kind": "local"},
                          "name": "Claude Code", "source": "agent-hook"},
        "wasAgentRunning": false,
    })
}

fn session_with(terminal: Value) -> Vec<u8> {
    let panel =
        json!({"id": PANEL, "type": "terminal", "title": "Claude Code", "terminal": terminal});
    serde_json::to_vec(&json!({"version": 1, "createdAt": SAVED_AT,
        "windows": [{"tabManager": {"workspaces": [{"panels": [panel]}]}}]}))
    .unwrap()
}

/// Classic's hook store after a turn's `Stop`, the session still the panel's active one.
fn hook_store() -> Value {
    json!({
        "version": 1,
        "activeSessionsBySurface": {PANEL: {"allowsNewSessionReplacement": true,
                                            "sessionId": SESSION, "updatedAt": 1_797_291_837.3}},
        "activeSessionsByWorkspace": {},
        "sessions": {SESSION: {"agentLifecycle": "idle", "hookEventName": "Stop",
                               "isRestorable": true, "sessionId": SESSION, "surfaceId": PANEL,
                               "turnSettled": true, "updatedAt": 1_797_291_837.3,
                               "workspaceId": "A0E58610-4B22-4E02-B49B-5A5204CD4655"}},
    })
}

fn liveness(store: &Value, consent: bool) -> ClaudeLiveness {
    ClaudeLiveness::from_parts(Some(&serde_json::to_vec(store).unwrap()), consent)
}

fn agent(terminal: Value, live: &ClaudeLiveness) -> Agent {
    let snapshot = decode::decode_with(&session_with(terminal), None, "/h", live).unwrap();
    snapshot.windows[0].workspaces[0].layout.tabs()[0].agent.clone().unwrap()
}

fn resumes(terminal: Value, live: &ClaudeLiveness) -> bool {
    agent(terminal, live).auto_resume
}

#[test]
fn a_claude_running_under_a_launcher_resumes_when_the_hook_store_holds_it_live() {
    let live = liveness(&hook_store(), true);
    let resumed = agent(claude_terminal(), &live);
    assert!(resumed.auto_resume);
    assert_eq!((resumed.harness.as_str(), resumed.session_id.as_str()), ("claude", SESSION));
    // A binding without the agent record takes the same evidence.
    let mut bound = claude_terminal();
    bound["agent"] = Value::Null;
    assert!(resumes(bound, &live));
    // Surface ids compare as UUIDs, whatever their case.
    let mut lower = hook_store();
    let slot = lower["activeSessionsBySurface"][PANEL].take();
    lower["activeSessionsBySurface"] = json!({PANEL.to_lowercase(): slot});
    assert!(resumes(claude_terminal(), &liveness(&lower, true)));
}

#[test]
fn a_claude_the_person_ended_never_starts_again() {
    // SessionEnd consumes the record and drops the surface's active slot.
    let mut consumed = hook_store();
    consumed["sessions"] = json!({});
    consumed["activeSessionsBySurface"] = json!({});
    assert!(!resumes(claude_terminal(), &liveness(&consumed, true)));
    // The record alone, with no active slot naming it, is no evidence.
    let mut no_slot = hook_store();
    no_slot["activeSessionsBySurface"] = json!({});
    assert!(!resumes(claude_terminal(), &liveness(&no_slot, true)));
    // A slot whose record is gone is none either.
    let mut no_record = hook_store();
    no_record["sessions"] = json!({});
    assert!(!resumes(claude_terminal(), &liveness(&no_record, true)));
    // A last hook of SessionEnd, however it stayed, is an end.
    let mut ended = hook_store();
    ended["sessions"][SESSION]["hookEventName"] = json!("SessionEnd");
    assert!(!resumes(claude_terminal(), &liveness(&ended, true)));
    // A /clear or restart superseded it: the panel's slot names another session.
    let mut superseded = hook_store();
    superseded["activeSessionsBySurface"][PANEL]["sessionId"] = json!(OTHER);
    superseded["sessions"][OTHER] = superseded["sessions"][SESSION].clone();
    superseded["sessions"][OTHER]["sessionId"] = json!(OTHER);
    assert!(!resumes(claude_terminal(), &liveness(&superseded, true)));
    // The record lives on another panel, or never had a prompt turn.
    let mut moved = hook_store();
    moved["sessions"][SESSION]["surfaceId"] = json!("11111111-2222-4333-8444-555555555555");
    assert!(!resumes(claude_terminal(), &liveness(&moved, true)));
    let mut fresh = hook_store();
    fresh["sessions"][SESSION]["isRestorable"] = json!(false);
    assert!(!resumes(claude_terminal(), &liveness(&fresh, true)));
    // SessionEnd also clears the panel's binding: without it nothing starts.
    let mut unbound = claude_terminal();
    unbound.as_object_mut().unwrap().remove("resumeBinding");
    assert!(!resumes(unbound, &liveness(&hook_store(), true)));
    // Older than classic's own seven-day cutoff before the save.
    let mut stale = hook_store();
    stale["sessions"][SESSION]["updatedAt"] = json!(SAVED_AT - 8.0 * 24.0 * 3600.0);
    assert!(!resumes(claude_terminal(), &liveness(&stale, true)));
}

#[test]
fn remote_terminals_other_launches_and_other_agents_keep_todays_rules() {
    let live = liveness(&hook_store(), true);
    let mut remote = claude_terminal();
    remote["isRemoteTerminal"] = json!(true);
    assert!(!resumes(remote, &live));
    let mut ssh = claude_terminal();
    ssh["resumeBinding"]["launchFlavor"] = json!({"kind": "ssh"});
    assert!(!resumes(ssh, &live));
    let mut cli = claude_terminal();
    cli["resumeBinding"]["source"] = json!("cli");
    assert!(!resumes(cli, &live));
    // Codex passes its own process identities; its save is right as it is.
    let mut codex = claude_terminal();
    codex["agent"]["kind"] = json!("codex");
    codex["resumeBinding"]["kind"] = json!("codex");
    assert!(!resumes(codex, &live));
    // A save without wasAgentRunning: false is decoded as before.
    let mut running = claude_terminal();
    running["wasAgentRunning"] = json!(true);
    assert!(resumes(running, &ClaudeLiveness::default()));
}

#[test]
fn a_missing_or_unreadable_hook_store_leaves_the_save_as_it_was() {
    assert!(!resumes(claude_terminal(), &ClaudeLiveness::default()));
    assert_eq!(ClaudeLiveness::from_parts(None, true), ClaudeLiveness::default());
    assert_eq!(ClaudeLiveness::from_parts(Some(b"{not json"), true), ClaudeLiveness::default());
    assert_eq!(ClaudeLiveness::from_parts(Some(b"[1, 2]"), true), ClaudeLiveness::default());
    let odd = json!({"activeSessionsBySurface": [], "sessions": {SESSION: 3}});
    assert!(!resumes(claude_terminal(), &liveness(&odd, true)));

    // Through a run: no hook store under classic's home, or a damaged one.
    let root = tempfile::tempdir().unwrap();
    let home = root.path();
    let support = home.join("Library/Application Support");
    std::fs::create_dir_all(support.join("cmux")).unwrap();
    std::fs::write(
        support.join(format!("cmux/session-{BUNDLE}.json")),
        session_with(claude_terminal()),
    )
    .unwrap();
    let finder = Finder::new(&support, Some(BUNDLE)).with_classic_home(home);
    assert!(!read_agent(&finder, home).auto_resume);
    std::fs::create_dir_all(home.join(".cmuxterm")).unwrap();
    std::fs::write(home.join(HOOK_STORE), b"{\"sessions\": ").unwrap();
    assert!(!read_agent(&finder, home).auto_resume);
    // A finder without a classic home never reads it.
    std::fs::write(home.join(HOOK_STORE), serde_json::to_vec(&hook_store()).unwrap()).unwrap();
    assert!(!read_agent(&Finder::new(&support, Some(BUNDLE)), home).auto_resume);
    // With it, and no defaults file (classic's setting is on by default), it resumes.
    assert!(read_agent(&finder, home).auto_resume);
}

fn read_agent(finder: &Finder, home: &Path) -> Agent {
    let save = read::read(finder, None, home).unwrap().unwrap();
    save.snapshot.windows[0].workspaces[0].layout.tabs()[0].agent.clone().unwrap()
}

fn write_defaults(home: &Path, value: Option<plist::Value>) {
    let mut dictionary = plist::Dictionary::new();
    dictionary.insert("unrelated".into(), plist::Value::Boolean(false));
    if let Some(value) = value {
        dictionary.insert(AUTO_RESUME_KEY.into(), value);
    }
    let path = defaults_path(home, BUNDLE);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    plist::Value::Dictionary(dictionary).to_file_binary(&path).unwrap();
}

#[test]
fn classic_auto_resume_off_keeps_the_command_waiting() {
    assert!(!resumes(claude_terminal(), &liveness(&hook_store(), false)));

    let root = tempfile::tempdir().unwrap();
    let home = root.path();
    let support = home.join("Library/Application Support");
    std::fs::create_dir_all(support.join("cmux")).unwrap();
    std::fs::create_dir_all(home.join(".cmuxterm")).unwrap();
    std::fs::write(
        support.join(format!("cmux/session-{BUNDLE}.json")),
        session_with(claude_terminal()),
    )
    .unwrap();
    std::fs::write(home.join(HOOK_STORE), serde_json::to_vec(&hook_store()).unwrap()).unwrap();
    let finder = Finder::new(&support, Some(BUNDLE)).with_classic_home(home);

    write_defaults(home, Some(plist::Value::Boolean(false)));
    assert!(!read_agent(&finder, home).auto_resume);
    write_defaults(home, Some(plist::Value::Integer(0.into())));
    assert!(!read_agent(&finder, home).auto_resume);
    write_defaults(home, Some(plist::Value::String("NO".into())));
    assert!(!read_agent(&finder, home).auto_resume);
    // A defaults file that is there but does not read is no consent.
    std::fs::write(defaults_path(home, BUNDLE), b"not a plist").unwrap();
    assert!(!read_agent(&finder, home).auto_resume);

    write_defaults(home, Some(plist::Value::Boolean(true)));
    assert!(read_agent(&finder, home).auto_resume);
    write_defaults(home, None);
    assert!(read_agent(&finder, home).auto_resume);
    write_defaults(home, Some(plist::Value::String("YES".into())));
    assert!(auto_resume_consent(&defaults_path(home, BUNDLE)));
}
