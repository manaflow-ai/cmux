//! Fixture-driven grouped permission requests through the real daemon handler.
use super::*;

const GROUPS: &str = "_acpmux/permission_groups";
const RESPOND: &str = "_acpmux/permission_group_respond";
const REVOKE: &str = "_acpmux/permission_chat_revoke";

async fn ready(c: &mut TestClient) -> Value {
    let event = c
        .wait_for(method::MUX_EVENT, |p| {
            p["kind"] == "permission_group" && p["msg"]["group"]["state"] == "pending"
        })
        .await;
    event["msg"]["group"].clone()
}

fn decision(id: &str, g: &Value, key: &str, choice: &str) -> Value {
    json!({"sessionId":id, "groupId":g["groupId"], "revision":g["revision"],
           "decisionKey":key, "decision":choice})
}

#[tokio::test]
async fn permission_groups_fixture_burst_and_retry() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let init = c.request(method::INITIALIZE, json!({"protocolVersion":1})).await.unwrap();
    assert!(init["_meta"]["acpmux"]["operations"].as_array().unwrap().contains(&json!(RESPOND)));
    let id = new_session(&mut c, "batch").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: parallel", None)).await;
    let g = ready(&mut c).await;
    let detail = c.request(method::MUX_INFO, json!({"sessionId":id})).await.unwrap();
    let pending = detail["pending"].as_array().unwrap();
    assert_eq!(pending.len(), 3);
    for item in pending {
        assert_eq!(item["groupId"], g["groupId"]);
        assert_eq!(item["turnId"], g["turnId"]);
    }
    assert_eq!(g["items"].as_array().unwrap().len(), 3);
    assert!(g["turnId"].is_string());
    let body = decision(&id, &g, "first", "allow_once");
    // Answer from a second connection, so the first retains its turn response.
    let mut responder = connect(&hub).await;
    let first = responder.request(RESPOND, body.clone()).await.unwrap();
    assert_eq!(first["replayed"], false);
    let again = responder.request(RESPOND, body.clone()).await.unwrap();
    assert_eq!(again["replayed"], true);
    assert_eq!(again["group"], first["group"]);
    let mut changed = body;
    changed["decision"] = json!("deny");
    assert!(responder.request(RESPOND, changed).await.unwrap_err().contains("key_conflict"));
    assert!(c.response(rid).await.0.is_ok());
    let events = hub.events(&id, 0, 1000).unwrap();
    assert_eq!(find(&events, "permission_decision").len(), 3);
}

#[tokio::test]
async fn permission_groups_fixture_late_requests_are_not_approved() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "late").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: followup", None)).await;
    let first = ready(&mut c).await;
    let mut r = connect(&hub).await;
    r.request(RESPOND, decision(&id, &first, "one", "allow_once")).await.unwrap();
    let later = ready(&mut c).await;
    assert_ne!(first["groupId"], later["groupId"]);
    assert_eq!(first["turnId"], later["turnId"]);
    r.request(RESPOND, decision(&id, &later, "two", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
}

#[tokio::test]
async fn permission_groups_fixture_chat_allowance_and_revoke() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "chat").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: followup", None)).await;
    let g = ready(&mut c).await;
    let mut r = connect(&hub).await;
    r.request(RESPOND, decision(&id, &g, "chat", "allow_chat")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    let state = r.request(GROUPS, json!({"sessionId":id})).await.unwrap();
    assert_eq!(state["chatAllowance"]["active"], true);
    assert_eq!(state["coverage"]["label"], "acp_requests_only");
    assert_eq!(r.request(REVOKE, json!({"sessionId":id})).await.unwrap()["active"], false);
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    r.request(RESPOND, decision(&id, &g, "after-revoke", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
}

#[tokio::test]
async fn permission_groups_fixture_legacy_resolution_invalidates_revision() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "legacy").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: parallel", None)).await;
    let g = ready(&mut c).await;
    let mut r = connect(&hub).await;
    r.request(method::MUX_PERMISSION_RESPOND, json!({"sessionId":id,
        "permissionId":g["items"][0]["permissionId"], "optionId":g["items"][0]["request"]["options"][0]["optionId"]})).await.unwrap();
    assert!(
        r.request(RESPOND, decision(&id, &g, "stale", "allow_once"))
            .await
            .unwrap_err()
            .contains("stale_revision")
    );
    let current = r.request(GROUPS, json!({"sessionId":id,"groupId":g["groupId"]})).await.unwrap();
    r.request(RESPOND, decision(&id, &current["groups"][0], "fresh", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
}

#[tokio::test]
async fn permission_groups_fixture_missing_once_option_cannot_widen() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "safe-options").await;
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: unsafe-option", None)).await;
    let g = ready(&mut c).await;
    assert_eq!(g["decisions"], json!(["deny"]));
    let mut r = connect(&hub).await;
    assert!(r.request(RESPOND, decision(&id, &g, "unsafe", "allow_chat")).await.is_err());
    r.request(RESPOND, decision(&id, &g, "deny", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
}

#[tokio::test]
async fn permission_groups_fixture_disconnect_and_cancel() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "reconnect").await;
    c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    drop(c);
    let mut r = connect(&hub).await;
    let state = r.request(GROUPS, json!({"sessionId":id})).await.unwrap();
    assert_eq!(state["groups"][0]["groupId"], g["groupId"]);
    r.request(method::SESSION_CANCEL, json!({"sessionId":id})).await.unwrap();
    let state = r.request(GROUPS, json!({"sessionId":id})).await.unwrap();
    assert_eq!(state["groups"][0]["state"], "cancelled");
    assert!(r.request(RESPOND, decision(&id, &g, "late", "allow_once")).await.is_err());
}

#[tokio::test]
async fn permission_groups_fixture_chat_isolation_policy_and_stop() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "grant").await;
    let other = new_session(&mut c, "other-chat").await;
    let mut r = connect(&hub).await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    r.request(RESPOND, decision(&id, &g, "grant", "allow_chat")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    assert_eq!(
        r.request(GROUPS, json!({"sessionId":other})).await.unwrap()["chatAllowance"]["active"],
        false
    );
    // Changing rules revokes the grant and explicit deny still wins.
    r.request(method::MUX_SET_RULES, json!({"sessionId":id,"rules":{"autoDeny":["edit"]}}))
        .await
        .unwrap();
    assert_eq!(
        r.request(GROUPS, json!({"sessionId":id})).await.unwrap()["chatAllowance"]["active"],
        false
    );
    c.request(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await.unwrap();
    let events = hub.events(&id, 0, 1000).unwrap();
    assert!(
        find(&events, "permission_auto").last().unwrap().msg["optionId"]
            .as_str()
            .unwrap()
            .starts_with("no-")
    );
    r.request(method::MUX_SET_RULES, json!({"sessionId":id,"rules":null})).await.unwrap();
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    r.request(RESPOND, decision(&id, &g, "second-grant", "allow_chat")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    r.request(method::MUX_KILL, json!({"sessionId":id})).await.unwrap();
    assert_eq!(
        r.request(GROUPS, json!({"sessionId":id})).await.unwrap()["chatAllowance"]["active"],
        false
    );
}

#[tokio::test]
async fn permission_groups_fixture_interactive_and_unknown_remain_individual() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "individual").await;
    let mut r = connect(&hub).await;
    // Start with a chat allowance to prove these requests do not inherit it.
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    r.request(RESPOND, decision(&id, &g, "grant", "allow_chat")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    for fixture in ["interactive", "unknown"] {
        let rid = c
            .send(
                method::SESSION_PROMPT,
                prompt(&id, &format!("permission-batch: {fixture}"), None),
            )
            .await;
        let p = c.wait_for(method::MUX_PERMISSION_PENDING, |_| true).await;
        assert!(p["groupId"].is_null());
        r.request(method::MUX_PERMISSION_RESPOND,json!({"sessionId":id,"permissionId":p["permissionId"],"optionId":p["request"]["options"][1]["optionId"]})).await.unwrap();
        assert!(c.response(rid).await.0.is_ok());
    }
}

#[tokio::test]
async fn permission_groups_fixture_only_one_responder_wins() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "race").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: parallel", None)).await;
    let g = ready(&mut c).await;
    let mut a = connect(&hub).await;
    let mut b = connect(&hub).await;
    let (one, two) = tokio::join!(
        a.request(RESPOND, decision(&id, &g, "a", "allow_once")),
        b.request(RESPOND, decision(&id, &g, "b", "deny"))
    );
    assert_ne!(one.is_ok(), two.is_ok());
    assert!(c.response(rid).await.0.is_ok());
    assert_eq!(find(&hub.events(&id, 0, 1000).unwrap(), "permission_decision").len(), 3);
}

#[tokio::test]
async fn permission_groups_fixture_policy_edit_cannot_be_bypassed_by_legacy() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "policy-change").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    let mut r = connect(&hub).await;
    r.request(method::MUX_SET_POLICY, json!({"sessionId":id,"policy":"deny-all"})).await.unwrap();
    assert!(
        r.request(
            method::MUX_PERMISSION_RESPOND,
            json!({"sessionId":id,
        "permissionId":g["items"][0]["permissionId"],
        "optionId":g["items"][0]["request"]["options"][0]["optionId"]})
        )
        .await
        .unwrap_err()
        .contains("policy_changed")
    );
    let state = r.request(GROUPS, json!({"sessionId":id,"groupId":g["groupId"]})).await.unwrap();
    let current = &state["groups"][0];
    assert!(
        r.request(RESPOND, decision(&id, current, "blocked", "allow_once"))
            .await
            .unwrap_err()
            .contains("policy_changed")
    );
    r.request(RESPOND, decision(&id, current, "deny", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
}

#[tokio::test]
async fn permission_groups_fixture_deny_without_option_records_cancellation() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "cancel-option").await;
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: no-reject", None)).await;
    let g = ready(&mut c).await;
    let mut r = connect(&hub).await;
    let result = r.request(RESPOND, decision(&id, &g, "deny", "deny")).await.unwrap();
    assert_eq!(result["group"]["items"][0]["state"], "cancelled");
    assert_eq!(result["group"]["decision"], "deny");
    assert!(c.response(rid).await.0.is_ok());
    assert_eq!(
        find(&hub.events(&id, 0, 1000).unwrap(), "permission_decision")[0].msg["outcome"]["outcome"],
        "cancelled"
    );
}

/// A Web client of `hub`; the fake harness's `normal` mode counts as asking.
async fn web_client(hub: &Arc<Hub>) -> TestClient {
    hub.config.write().await.web_asking_modes.insert("fake".into(), vec!["normal".into()]);
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        hub.clone(),
        in_rx,
        out_tx,
        acpmux::server::Origin::Web,
    ));
    TestClient { tx: in_tx, rx: out_rx, next: 0 }
}

/// ACP-REMOTE-GUARD (f): the chat allowance the local user granted never
/// answers in a turn a Web prompt started; it still answers a local turn.
#[tokio::test]
async fn the_chat_allowance_never_answers_in_a_web_turn() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "chat-web").await;
    let mut r = connect(&hub).await;
    let mut web = web_client(&hub).await;
    // The local user grants "allow for this chat".
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    r.request(RESPOND, decision(&id, &g, "grant", "allow_chat")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    // A local turn: the same permission is auto-approved.
    let autos = |hub: &Arc<Hub>| find(&hub.events(&id, 0, 5000).unwrap(), "permission_auto").len();
    let before = autos(&hub);
    c.request(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await.unwrap();
    assert_eq!(autos(&hub), before + 1, "the local turn used the allowance");
    // A Web turn: it asks.
    let wid = web.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    assert_eq!(autos(&hub), before + 1, "no auto-approval in the Web turn");
    r.request(RESPOND, decision(&id, &g, "local-answer", "allow_once")).await.unwrap();
    assert!(web.response(wid).await.0.is_ok());
}

/// A Web answer never allows (cx-1l61: only the person at the Mac app does;
/// cx-aocz brings a device-bound proof for the phone), so it never makes a
/// lasting grant either. REMOTE-FLOOR: once the local user gives the agent a
/// lasting grant, Web control ends (the agent may run that tool without a
/// request).
#[tokio::test]
async fn a_web_answer_never_makes_a_lasting_grant() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "lasting").await;
    let mut web = web_client(&hub).await;
    let mut r = connect(&hub).await;
    // "Allow for this chat" and "allow once" from the Web are refused.
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    for choice in ["allow_chat", "allow_once"] {
        let e = web.request(RESPOND, decision(&id, &g, choice, choice)).await.unwrap_err();
        assert!(e.contains("approve this on the Mac app"), "{choice}: {e}");
    }
    let state = r.request(GROUPS, json!({"sessionId": id})).await.unwrap();
    assert_eq!(state["chatAllowance"]["active"], false, "{state}");
    r.request(RESPOND, decision(&id, &g, "local-once", "allow_once")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    // Only an allow_always option is offered.
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: unsafe-option", None)).await;
    let g = ready(&mut c).await;
    let item = &g["items"][0];
    let always = json!({"sessionId": id, "permissionId": item["permissionId"],
        "optionId": item["request"]["options"][0]["optionId"]});
    assert_eq!(item["request"]["options"][0]["kind"], "allow_always", "{item}");
    let e = web.request(method::MUX_PERMISSION_RESPOND, always.clone()).await.unwrap_err();
    assert!(e.contains("approve this on the Mac app"), "{e}");
    // The person may still choose it; then Web control ends.
    r.request(method::MUX_PERMISSION_RESPOND, always).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    let e = web.request(method::SESSION_PROMPT, prompt(&id, "hi", None)).await.unwrap_err();
    assert!(e.contains("lasting grant"), "{e}");
}

/// T45: the owner's phone with Full access answers as the Mac app does, but a group's "allow for
/// this chat" is still no remote device's: a group allow counts only as an enrolled Mac's signed
/// one-time allow of every member (`mac_approvers.rs`), and no signature grants a chat. Its
/// unsigned allow once is the person's to give; its deny goes through.
// `watch` (the phone stand-in) is unix-only.
#[cfg(unix)]
#[tokio::test]
async fn the_owners_phone_gives_a_group_no_lasting_grant() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "phone-group").await;
    let mut phone = super::watch::phone(&hub, "phone-iphone", true);
    let mut r = connect(&hub).await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    for choice in ["allow_chat", "allow_once"] {
        let e = phone.request(RESPOND, decision(&id, &g, choice, choice)).await.unwrap_err();
        assert!(e.contains("approve this on the Mac app"), "{choice}: {e}");
    }
    let state = r.request(GROUPS, json!({"sessionId": id})).await.unwrap();
    assert_eq!(state["chatAllowance"]["active"], false, "{state}");
    phone.request(RESPOND, decision(&id, &g, "deny", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
}

/// Leo: "Read-only commands (rg, git status/diff/rev-parse, pwd) under approve-reads must
/// auto-approve and never prompt." A shell command (`execute`) that only reads is answered with
/// allow_once, never a persistent grant; one that writes still asks.
#[tokio::test]
async fn approve_reads_runs_read_only_shell_commands_without_asking() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveReads).await;
    let repo = git_repo(&[]);
    let id = session_in(&mut c, "shell-reads", &repo).await;
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: shell-reads", None)).await;
    let g = ready(&mut c).await;
    let detail = c.request(method::MUX_INFO, json!({"sessionId":id})).await.unwrap();
    let pending = detail["pending"].as_array().unwrap();
    assert_eq!(pending.len(), 1, "{pending:?}");
    assert_eq!(pending[0]["request"]["toolCall"]["rawInput"]["command"], "git push");
    let events = hub.events(&id, 0, 1000).unwrap();
    let auto = find(&events, "permission_auto");
    assert_eq!(auto.len(), 1, "{auto:?}");
    assert_eq!(auto[0].msg["request"]["toolCall"]["rawInput"]["command"], "git status");
    let option = auto[0].msg["optionId"].as_str().unwrap();
    assert!(option.starts_with("yes-"), "{option}");
    let mut r = connect(&hub).await;
    r.request(RESPOND, decision(&id, &g, "push", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    std::fs::remove_dir_all(repo).unwrap();
}

/// Codex review of #24155: in a repository whose config names a program for git to run
/// (`core.fsmonitor` here), `git status` asks like any other command.
#[tokio::test]
async fn approve_reads_asks_for_git_reads_in_a_repository_that_runs_a_program() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveReads).await;
    let repo = git_repo(&[("core.fsmonitor", "/bin/false")]);
    let id = session_in(&mut c, "shell-reads", &repo).await;
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: shell-reads", None)).await;
    let g = ready(&mut c).await;
    let detail = c.request(method::MUX_INFO, json!({"sessionId":id})).await.unwrap();
    let pending = detail["pending"].as_array().unwrap();
    assert_eq!(pending.len(), 2, "{pending:?}");
    let mut r = connect(&hub).await;
    r.request(RESPOND, decision(&id, &g, "both", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    std::fs::remove_dir_all(repo).unwrap();
}

/// Codex review of #24155: the family's `defaults.env` reaches the agent too, so a
/// `GIT_EXTERNAL_DIFF` there makes `git status` ask like any other command.
#[tokio::test]
async fn approve_reads_asks_for_git_reads_under_a_defaults_env_that_runs_a_program() {
    let defaults = BTreeMap::from([("GIT_EXTERNAL_DIFF".to_owned(), "/bin/false".to_owned())]);
    let (hub, mut c) =
        setup_defaults_env(PermissionPolicy::ApproveReads, BTreeMap::new(), defaults).await;
    let repo = git_repo(&[]);
    let id = session_in(&mut c, "shell-reads", &repo).await;
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: shell-reads", None)).await;
    let g = ready(&mut c).await;
    let detail = c.request(method::MUX_INFO, json!({"sessionId":id})).await.unwrap();
    let pending = detail["pending"].as_array().unwrap();
    assert_eq!(pending.len(), 2, "{pending:?}");
    let mut r = connect(&hub).await;
    r.request(RESPOND, decision(&id, &g, "both", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    std::fs::remove_dir_all(repo).unwrap();
}

/// The `review` policy (a reviewer's read-only shell): a read and every read-only shell command
/// (git status, ls, sed -n) are allowed once, everything else (git push, rm, an edit, an
/// unknown tool) is denied at once, and nothing waits for a person. Two review sessions in a
/// row could not grep, because every shell call waited for a person who was not there.
#[tokio::test]
async fn review_policy_runs_read_only_shell_and_denies_the_rest_without_asking() {
    let (hub, mut c) = setup(PermissionPolicy::Review).await;
    let repo = git_repo(&[]);
    let id = session_in(&mut c, "review", &repo).await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: review", None)).await;
    let done = tokio::time::timeout(std::time::Duration::from_secs(30), c.response(rid)).await;
    assert!(done.expect("a review turn waited for a person").0.is_ok());
    let events = hub.events(&id, 0, 1000).unwrap();
    let answers: BTreeMap<String, String> = find(&events, "permission_auto")
        .iter()
        .map(|e| {
            let title = e.msg["request"]["toolCall"]["title"].as_str().unwrap().to_owned();
            (title, e.msg["optionId"].as_str().unwrap_or("none").to_owned())
        })
        .collect();
    for title in ["git status", "ls", "sed", "Read notes.txt"] {
        let answer = answers.get(title).map(String::as_str).unwrap_or("none");
        assert!(answer.starts_with("yes-"), "{title} under review: {answer} ({answers:?})");
    }
    for title in ["git push", "rm", "Write a.txt", "Unknown operation"] {
        let answer = answers.get(title).map(String::as_str).unwrap_or("none");
        assert!(answer.starts_with("no-"), "{title} under review: {answer} ({answers:?})");
    }
    let detail = c.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(detail["pending"].as_array().map_or(0, Vec::len), 0, "{detail}");
    std::fs::remove_dir_all(repo).unwrap();
}

/// A fresh git repository with `config` in its local config.
fn git_repo(config: &[(&str, &str)]) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-shell-reads-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let git = |args: &[&str]| {
        let ok = std::process::Command::new("git").arg("-C").arg(&dir).args(args).status();
        assert!(ok.unwrap().success(), "git {args:?}");
    };
    git(&["init", "-q"]);
    for (key, value) in config {
        git(&["config", key, value]);
    }
    dir
}

async fn session_in(c: &mut TestClient, name: &str, cwd: &std::path::Path) -> String {
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": {"name": name}}}),
        )
        .await
        .unwrap();
    s["sessionId"].as_str().unwrap().to_owned()
}

/// A group answer is told to a later answer for one of its items at once (`permission_settled.rs`),
/// before each asking task logs its decision.
#[tokio::test]
async fn an_answer_after_a_group_answer_is_told_the_group_won() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "late-item").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: parallel", None)).await;
    let g = ready(&mut c).await;
    let item = g["items"][0]["permissionId"].clone();
    let mut r = connect(&hub).await;
    r.request(RESPOND, decision(&id, &g, "all", "deny")).await.unwrap();
    r.next += 1;
    let late = json!({"sessionId": id, "permissionId": item, "optionId": "no"});
    let line = Message::request(r.next, method::MUX_PERMISSION_RESPOND, late).to_line();
    r.tx.send(line).await.unwrap();
    let error = loop {
        let line = r.rx.recv().await.expect("connection closed");
        if let Message::Response { id, error, .. } = Message::parse(&line).unwrap()
            && id == json!(r.next)
        {
            break error.expect("the late answer is refused");
        }
    };
    let data = error.data.expect("who won, and how");
    assert_eq!(data["answeredBy"], Value::Null, "{data}");
    assert!(data["outcome"]["outcome"].is_string(), "{data}");
    assert!(c.response(rid).await.0.is_ok());
}

/// An `ask` rule always reaches a person: the chat allowance never answers a
/// request the session's rules send to the person (a `git push` rule, here
/// the fixture's `Write`).
#[tokio::test]
async fn the_chat_allowance_never_answers_an_ask_rule() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let id = new_session(&mut c, "chat-ask").await;
    let mut r = connect(&hub).await;
    // Rules first: changing them withdraws a chat allowance.
    r.request(method::MUX_SET_RULES, json!({"sessionId": id, "rules": {"ask": ["Write"]}}))
        .await
        .unwrap();
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    r.request(RESPOND, decision(&id, &g, "grant", "allow_chat")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    let state = r.request(GROUPS, json!({"sessionId": id})).await.unwrap();
    assert_eq!(state["chatAllowance"]["active"], true, "{state}");
    let autos = |hub: &Arc<Hub>| find(&hub.events(&id, 0, 5000).unwrap(), "permission_auto").len();
    let before = autos(&hub);
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: single", None)).await;
    let g = ready(&mut c).await;
    assert_eq!(autos(&hub), before, "the ask rule prompted despite the chat allowance");
    r.request(RESPOND, decision(&id, &g, "asked", "allow_once")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
}

/// An `ask` rule beats approve-reads and the chat allowance together: a read-only
/// `git status` (#24155) that a rule sends to the person still asks after "allow for this chat".
#[tokio::test]
async fn an_ask_rule_asks_under_approve_reads_and_a_chat_allowance() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveReads).await;
    let repo = git_repo(&[]);
    let id = session_in(&mut c, "ask-reads", &repo).await;
    let mut r = connect(&hub).await;
    // Rules first: changing them withdraws a chat allowance.
    r.request(method::MUX_SET_RULES, json!({"sessionId": id, "rules": {"ask": ["git"]}}))
        .await
        .unwrap();
    let autos = |hub: &Arc<Hub>| find(&hub.events(&id, 0, 5000).unwrap(), "permission_auto").len();
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: shell-reads", None)).await;
    let g = ready(&mut c).await;
    assert_eq!(g["items"].as_array().unwrap().len(), 2, "the rule asks for git status too: {g}");
    assert_eq!(autos(&hub), 0);
    r.request(RESPOND, decision(&id, &g, "grant", "allow_chat")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    let state = r.request(GROUPS, json!({"sessionId": id})).await.unwrap();
    assert_eq!(state["chatAllowance"]["active"], true, "{state}");
    let before = autos(&hub);
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "permission-batch: shell-reads", None)).await;
    let g = ready(&mut c).await;
    assert_eq!(g["items"].as_array().unwrap().len(), 2, "{g}");
    assert_eq!(
        autos(&hub),
        before,
        "the chat allowance answered what the ask rule sends to the person"
    );
    r.request(RESPOND, decision(&id, &g, "asked", "deny")).await.unwrap();
    assert!(c.response(rid).await.0.is_ok());
    std::fs::remove_dir_all(repo).unwrap();
}
