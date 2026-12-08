//! Closing a subagent's workspace as the user (recorded in the action journal)
//! must prevent Chief and recovery paths (`control show|hide`, permission-prompt
//! auto-open, etc.) from reopening or recreating that workspace without an
//! explicit user ask.

mod common;

use std::collections::HashSet;
use std::path::Path;
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use common::*;
use optchat_chief::acpmux::AgentEvent;
use optchat_chief::brain::Input;
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::{ControlCall, Orchestrator};
use optchat_chief::workspaces::{WorkspaceRef, Workspaces};
use serde_json::json;

#[derive(Default)]
struct JournalAwareWorkspaces {
    opened: Mutex<Vec<String>>,
    live: Mutex<HashSet<String>>,
    user_closed: Mutex<HashSet<String>>,
}

impl JournalAwareWorkspaces {
    fn simulate_user_close(&self, key: &str) {
        self.live.lock().unwrap().remove(key);
        self.user_closed.lock().unwrap().insert(key.to_owned());
    }

    fn open_count(&self) -> usize {
        self.opened.lock().unwrap().len()
    }
}

impl Workspaces for JournalAwareWorkspaces {
    fn open(
        &self,
        key: &str,
        _session: &str,
        _name: &str,
        _group: &str,
        _cwd: &Path,
    ) -> Result<String, String> {
        self.opened.lock().unwrap().push(key.to_owned());
        self.live.lock().unwrap().insert(key.to_owned());
        Ok(key.to_owned())
    }

    fn rename(&self, _key: &str, _name: &str) -> Result<(), String> {
        Ok(())
    }

    fn move_to(&self, key: &str, _into_chief_group: bool) -> Result<(), String> {
        if self.live.lock().unwrap().contains(key) {
            Ok(())
        } else {
            Err("the session does not list the workspace".to_owned())
        }
    }

    fn place(&self) -> String {
        "the test".into()
    }

    fn locate(&self, key: &str) -> Option<WorkspaceRef> {
        if self.live.lock().unwrap().contains(key) {
            Some(WorkspaceRef {
                id: format!("ws_{key}"),
                session: "cmux-chief-test".into(),
            })
        } else {
            None
        }
    }

    fn was_closed_by_user(&self, key: Option<&str>, _ws_id: Option<&str>) -> bool {
        key.is_some_and(|k| self.user_closed.lock().unwrap().contains(k))
    }
}

fn drain(h: &mut Harness) {
    while let Ok(i) = h.rx.recv_timeout(Duration::from_millis(100)) {
        h.brain.step(i);
    }
}

fn spawn(h: &mut Harness, sp: &Arc<Spawner>, task: &str) -> String {
    let (a, task) = (sp.clone(), task.to_owned());
    let worker = std::thread::spawn(move || a.spawn(vec![task], None));
    while !worker.is_finished() {
        if let Ok(i) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(i);
        }
    }
    drain(h);
    worker.join().unwrap().unwrap()
}

fn control(h: &mut Harness, action: &str, id: &str) -> Result<String, String> {
    let (reply, answer) = channel();
    h.brain.step(Input::Control {
        request: ControlCall {
            action: action.into(),
            id: Some(id.into()),
            ..Default::default()
        },
        reply,
    });
    let until = Instant::now() + Duration::from_secs(10);
    loop {
        if let Ok(a) = answer.try_recv() {
            drain(h);
            return a;
        }
        assert!(
            Instant::now() < until,
            "control {action} {id} never answered"
        );
        if let Ok(i) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(i);
        }
    }
}

#[test]
fn user_closed_subagent_workspace_is_never_reopened_by_control_or_permission_recovery() {
    let ws = Arc::new(JournalAwareWorkspaces::default());
    let mut h = Harness::new(default_script());
    h.agents.hold(true);
    std::fs::create_dir_all(h.dir.path().join("subagent")).unwrap();
    let ws_dyn: Arc<dyn Workspaces> = ws.clone();
    h.brain.set_workspaces(Some(ws_dyn.clone()));
    let sp = Arc::new(
        Spawner::new(
            h.chat.clone(),
            h.agents.clone(),
            SubagentSettings {
                harness: "claude".into(),
                policy: "approve-all".into(),
                model: None,
                effort: None,
                preset: Some("optchat-sub-test".into()),
                cwd: h.dir.path().join("subagent"),
                prefix: "optchat-sub-test".into(),
                parent: optchat_chief::brain::PARENT.into(),
                claude_md: None,
            },
            h.tx.clone(),
            Arc::new(|_: &str| {}),
        )
        .with_workspaces(Some(ws_dyn))
        .with_user_settings(Some(h.dir.path().join("cmux-next.json"))),
    );

    // 1. Spawn a subagent; it opens one workspace.
    let answer = spawn(&mut h, &sp, "Title: Auth cleanup\nCheck auth tokens");
    assert_eq!(ws.open_count(), 1, "{answer}");
    let opened_key = ws.opened.lock().unwrap()[0].clone();
    let session_id = h
        .brain
        .state()
        .sub("a1")
        .and_then(|(_, s)| s.session_id.clone())
        .expect("subagent session should be recorded");

    // 2. The user closes the workspace (recorded in the action journal).
    ws.simulate_user_close(&opened_key);

    // 3. Chief calls control(action: "show", id: "a1") -> MUST REFUSE and NEVER reopen!
    let first = control(&mut h, "show", "a1").unwrap();
    assert!(
        first.contains("closed by the user"),
        "first control show should refuse citing user close, got: {first}"
    );
    assert_eq!(
        ws.open_count(),
        1,
        "first control show must not reopen workspace"
    );
    assert!(
        h.brain
            .state()
            .sub("a1")
            .is_some_and(|(_, s)| s.workspace_closed_by_user),
        "subagent record should remember user_closed_by_user"
    );

    // 4. A second control(action: "show") or control(action: "hide") must ALSO refuse!
    let second = control(&mut h, "show", "a1").unwrap();
    assert!(
        second.contains("closed by the user"),
        "second control show must still refuse, got: {second}"
    );
    let third = control(&mut h, "hide", "a1").unwrap();
    assert!(
        third.contains("closed by the user"),
        "control hide must also refuse, got: {third}"
    );
    assert_eq!(
        ws.open_count(),
        1,
        "control show/hide must never recreate a user-closed workspace"
    );

    // 5. Simulate an automatic permission prompt (which previously triggered show_for_permission).
    h.brain.step(Input::Agents(Box::new(AgentEvent::Permission {
        session_id,
        permission_id: "perm-1".into(),
        request: json!({
            "toolCall": { "title": "Run shell command" },
            "options": [{ "optionId": "allow", "name": "Allow" }]
        }),
    })));
    drain(&mut h);
    assert_eq!(
        ws.open_count(),
        1,
        "permission prompt recovery must not reopen a workspace the user closed"
    );
}
