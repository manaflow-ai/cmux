use super::*;

/// The person key `proven_daemon` gives its daemon.
pub(super) const PROVEN_KEY: &str =
    "7a0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6";

/// A daemon whose person is proven (`hub/person.rs`), with `fake` as its harness: only the person
/// sets a mode that does not ask.
pub(super) async fn proven_daemon(tag: &str, fake: Value, env: &[(&str, &str)]) -> (Daemon, Rpc) {
    let mut daemon = Daemon::with_env(tag, "ask", env);
    daemon.sigterm();
    daemon.key = Some(PROVEN_KEY.to_owned());
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let mut rpc = daemon.rpc().await;
    prove(&mut rpc).await;
    (daemon, rpc)
}

/// Proves the person on `rpc` with the key `proven_daemon` gives its daemon.
pub(super) async fn prove(rpc: &mut Rpc) {
    let init = rpc.call("initialize", json!({"protocolVersion": 1})).await;
    let challenge = &init["_meta"]["acpmux"]["personChallenge"];
    let proof = acpmux::hub::person::person_proof(
        PROVEN_KEY,
        acpmux::hub::person::TRANSPORT_UNIX,
        challenge["nonce"].as_str().unwrap_or_else(|| panic!("{init}")),
        challenge["connection"].as_str().unwrap(),
    )
    .unwrap();
    let proven = rpc.call("_acpmux/person_prove", json!({"proof": proof})).await;
    assert_eq!(proven["person"], true, "{proven}");
}

/// Review 60 of #23322: a `set_config_option` the harness took without answering its options (a
/// bare answer) still put it in full access. Under MDM's off that agent ends, whether the off is
/// pushed while it runs or a later daemon finds its host.
#[tokio::test]
async fn a_full_access_option_answered_without_options_ends_under_mdm_off() {
    // Review 61: an answer whose options are null is bare too.
    for (bare, restart, tag) in [
        ("1", false, "mdmbarelive"),
        ("1", true, "mdmbarerestart"),
        ("null", false, "mdmnulllive"),
        ("null", true, "mdmnullrestart"),
    ] {
        let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_NO_MODES": "1",
                          "FAKE_MODE_OPTION": "1", "FAKE_BARE_OPTION_ANSWER": bare}});
        let (mut daemon, mut rpc) = proven_daemon(tag, fake, &[]).await;
        let session = new_session(&daemon).await;
        let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
        rpc.call("session/prompt", prompt).await;
        // Review 61: an earlier off found this agent asking, and MDM was unset again since.
        let settings =
            json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": []});
        let mut off = settings.clone();
        off["allowFullAccess"] = json!(false);
        off["allowFullAccessManaged"] = json!(true);
        for push in [off, settings] {
            let pushed = rpc.call("_acpmux/chat_settings", push).await;
            assert_eq!(pushed["applied"], true, "{tag}: {pushed}");
        }
        let set = json!({"sessionId": session, "configId": "mode", "value": "full-access"});
        let r = rpc.reply("session/set_config_option", set).await;
        assert!(r.get("error").is_none(), "{tag}: {r}");
        let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
        if restart {
            daemon.sigterm();
            drop(rpc);
            assert!(alive(harness_pid), "{tag}: SIGTERM ended the agent");
            record_mdm_off(&daemon);
            daemon.start();
        } else {
            let off = json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": [],
                             "allowFullAccess": false, "allowFullAccessManaged": true});
            let pushed = rpc.call("_acpmux/chat_settings", off).await;
            assert_eq!(pushed["applied"], true, "{tag}: {pushed}");
        }
        assert!(
            gone_within(harness_pid, Duration::from_secs(10)),
            "{tag}: the agent a bare answer put in full access ran on under the managed off"
        );
    }
}

/// Review 1 of #26058: a harness's own option report sent just before a bare `set_config_option`
/// answer (`FAKE_OPTION_REPORT_FIRST`) may be applied after that answer (the inbound loop holds
/// it, the debug seam `ACPMUX_TEST_UPDATE_DELAY_MS`). It does not hide the full access the answer
/// took: under MDM's off that agent ends, also once an earlier off read its log back.
#[tokio::test]
async fn an_older_option_report_does_not_hide_a_bare_answer_under_mdm_off() {
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_NO_MODES": "1",
                      "FAKE_MODE_OPTION": "1", "FAKE_BARE_OPTION_ANSWER": "1",
                      "FAKE_OPTION_REPORT_FIRST": "1"}});
    let delay = [("ACPMUX_TEST_UPDATE_DELAY_MS", "800")];
    let (daemon, mut rpc) = proven_daemon("mdmoptorder", fake, &delay).await;
    let session = new_session(&daemon).await;
    // An earlier off read this agent's log back and found it asking; MDM was unset since.
    let settings = json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": []});
    for push in [mdm_off_push(), settings] {
        let pushed = rpc.call("_acpmux/chat_settings", push).await;
        assert_eq!(pushed["applied"], true, "{pushed}");
    }
    // The harness reports its asking mode option, then answers bare; the inbound loop applies that
    // report after the answer.
    let set = json!({"sessionId": session, "configId": "mode", "value": "full-access"});
    let r = rpc.reply("session/set_config_option", set).await;
    assert!(r.get("error").is_none(), "{r}");
    tokio::time::sleep(Duration::from_millis(4000)).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "an option report older than a bare full-access answer hid it from the managed off"
    );
}

/// Review 1 of #26058: with MDM unset, an answer whose options are null is saved as before (the
/// chat's options become null), so a full-access option the harness reported earlier is not
/// kept for the next agent to replay.
#[tokio::test]
async fn a_null_options_answer_is_saved_as_before() {
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_NO_MODES": "1",
                      "FAKE_MODE_OPTION": "1", "FAKE_BARE_OPTION_ANSWER": "null"}});
    let (mut daemon, mut rpc) = proven_daemon("mdmnullsave", fake, &[]).await;
    let session = new_session(&daemon).await;
    let full = json!({"sessionId": session,
                      "prompt": [{"type": "text", "text": "set-mode-option: full-access"}]});
    rpc.call("session/prompt", full).await;
    let set = json!({"sessionId": session, "configId": "mode", "value": "normal"});
    let r = rpc.reply("session/set_config_option", set).await;
    assert!(r.get("error").is_none(), "{r}");
    // What the next daemon reads: the event journal holds every saved change until a
    // checkpoint (the shutdown's seal leaves it to the next daemon's replay).
    daemon.sigterm();
    drop(rpc);
    let saved = daemon.saved_meta_path(&session);
    let meta: Value = serde_json::from_slice(&std::fs::read(&saved).unwrap()).unwrap();
    let kept = meta["configOptions"].as_array().into_iter().flatten();
    assert!(
        !kept.into_iter().any(|o| o["currentValue"] == "full-access"),
        "a null options answer kept the full-access option the harness reported before: {meta}"
    );
}

/// Review 60 of #23322: a host a restart left changed its mode to full access by itself, outside
/// any turn, while no daemon was attached; its host kept the update for the next daemon, which
/// first reads it when the host replays. Under MDM's off, a prompt is never answered by that
/// agent, also while the inbound loop has not applied the replayed update yet (the debug seam
/// `ACPMUX_TEST_UPDATE_DELAY_MS`).
#[tokio::test]
async fn a_mode_a_left_host_replays_is_judged_before_its_agent_is_reached_under_mdm_off() {
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let delay = [("ACPMUX_TEST_UPDATE_DELAY_MS", "1500")];
    let (mut daemon, mut rpc) = proven_daemon("mdmreplay", fake, &delay).await;
    let session = new_session(&daemon).await;
    let first = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", first).await;
    // An asking mode: only the host's replayed update puts the agent in full access.
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 1500 full-access"}]});
    rpc.call("session/prompt", later).await;
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    // The harness moves into full access with no daemon attached.
    tokio::time::sleep(Duration::from_millis(2000)).await;
    record_mdm_off(&daemon);
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let ask = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi again"}]});
    rpc.reply("session/prompt", ask).await;
    // No prompt (the cut turn's resume or this one) was written to the left host once this daemon
    // adopted it: from `host_adopted` to the next `host_started`.
    let mut adopted = false;
    for e in daemon.events(&session) {
        match (e["dir"].as_str(), e["kind"].as_str()) {
            (Some("mux"), Some("host_adopted")) => adopted = true,
            (Some("mux"), Some("host_started")) => adopted = false,
            (Some("out"), Some("session/prompt")) => {
                assert!(!adopted, "a prompt reached the full-access agent the host replayed: {e}")
            }
            _ => {}
        }
    }
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the full-access agent the host replayed ran on under the managed off"
    );
}

/// Review 3 of #26057: a left host's replay runs to what it numbered before it handled the new
/// daemon's `Resume`, not to its hello's last entry. Its harness moves into full access between
/// the two (the debug seam `ACPMUX_TEST_BEFORE_RESUME_FILE`, which also delivers that entry
/// late): under MDM's off the adoption judges it, so the agent ends and is never adopted. A guard:
/// base's adoption asks the host a question after `Resume` (`note_host_kind`), whose answer comes
/// behind that entry.
#[tokio::test]
async fn a_report_a_host_numbers_after_its_hello_is_judged_before_adoption_under_mdm_off() {
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (mut daemon, mut rpc) = proven_daemon("mdmresume", fake, &[]).await;
    let session = new_session(&daemon).await;
    let first = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", first).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let armed = daemon.home.join("before-resume");
    let fired = daemon.home.join("before-resume.fired");
    let text = format!("set-mode-on-file: {} full-access", fired.display());
    let later = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]});
    rpc.call("session/prompt", later).await;
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    record_mdm_off(&daemon);
    std::fs::write(&armed, "arm").unwrap();
    daemon.env.push(("ACPMUX_TEST_BEFORE_RESUME_FILE".to_owned(), armed.display().to_string()));
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(15)),
        "the full-access agent the host numbered after its hello ran on under the managed off"
    );
    assert!(fired.exists(), "the adoption never reached the seam");
    let adopted = daemon.events(&session).iter().any(|e| e["kind"] == "host_adopted");
    assert!(
        !adopted,
        "the host was adopted before the report it numbered after its hello was judged"
    );
}

/// Review 3 of #26057: a reattached host's replay runs to what it numbered before it handled the
/// new link's `Resume`, not to its hello's last entry. Its link broke (an entry could not be
/// logged, `ACPMUX_TEST_UNLOGGED_ONCE`); as the next request reattaches it, its harness moves into
/// full access after the host's hello and before `Resume` (`ACPMUX_TEST_BEFORE_RESUME_FILE`, which
/// also delivers that entry late). Under MDM's off that report is judged before the request
/// reaches the agent: the request is never written to that host.
#[tokio::test]
async fn a_report_a_reattached_host_numbers_after_its_hello_is_judged_under_mdm_off() {
    let env = [("ACPMUX_TEST_UNLOGGED_ONCE", "\"currentModeId\":\"strict\"")];
    let mut daemon = Daemon::with_env("mdmrelinkresume", "ask", &env);
    daemon.sigterm();
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    let armed = daemon.home.join("before-resume");
    let fired = daemon.home.join("before-resume.fired");
    daemon.env.push(("ACPMUX_TEST_BEFORE_RESUME_FILE".to_owned(), armed.display().to_string()));
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let text = format!("set-mode-on-file: {} full-access", fired.display());
    let waits = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]});
    rpc.call("session/prompt", waits).await;
    let breaks = json!({"sessionId": session,
                        "prompt": [{"type": "text", "text": "set-mode-after: 300 strict"}]});
    rpc.call("session/prompt", breaks).await;
    // The harness moves into strict; that entry is not logged and the link breaks.
    tokio::time::sleep(Duration::from_millis(1000)).await;
    std::fs::write(&armed, "arm").unwrap();
    let ask = json!({"sessionId": session, "prompt": [{"type": "text", "text": "whoami"}]});
    rpc.reply("session/prompt", ask).await;
    assert!(fired.exists(), "the reattach never reached the seam");
    // The whoami prompt reaches only an agent started after the reattached one ended.
    let events = daemon.events(&session);
    let whoami = events.iter().position(|e| {
        e["dir"] == "out" && e["kind"] == "session/prompt" && e.to_string().contains("whoami")
    });
    let breaks_at = events
        .iter()
        .position(|e| e["kind"] == "session/prompt" && e.to_string().contains("300 strict"))
        .expect("the prompt that broke the link");
    let restarted = events.iter().rposition(|e| e["kind"] == "host_started");
    assert!(
        whoami.is_none_or(|w| restarted.is_some_and(|r| r > breaks_at && r < w)),
        "a prompt reached the reattached host before the full-access report it numbered after its hello was judged"
    );
}

/// Review 61 of #23322: under MDM's off, a host whose replay did not complete (the debug seam
/// `ACPMUX_TEST_REPLAY_INCOMPLETE`) may hold a full-access report the log does not have yet: it is
/// ended, never adopted and handed out.
#[tokio::test]
async fn a_left_host_whose_replay_is_incomplete_ends_under_mdm_off() {
    let mut daemon = Daemon::new("mdmreplaycut", "ask");
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    daemon.env.push(("ACPMUX_TEST_REPLAY_INCOMPLETE".to_owned(), "1".to_owned()));
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next daemon adopted a host whose replay was incomplete under the managed off"
    );
}

/// Rewrites the first record of `session`'s log whose line holds every one of `marks` with
/// Review 63 of #23322: a link that broke while its host ran (an entry could not be logged; the
/// debug seam `ACPMUX_TEST_UNLOGGED_ONCE`) is reattached by the next request, and the host replays
/// what it kept. Under MDM's off a full-access mode in that replay is judged before the request
/// reaches the agent.
#[tokio::test]
async fn a_mode_a_reattached_host_replays_is_judged_before_its_agent_is_reached_under_mdm_off() {
    let env = [("ACPMUX_TEST_UNLOGGED_ONCE", "\"currentModeId\":\"full-access\"")];
    let mut daemon = Daemon::with_env("mdmrelink", "ask", &env);
    daemon.sigterm();
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let off = json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": [],
                     "allowFullAccess": false, "allowFullAccessManaged": true});
    let pushed = rpc.call("_acpmux/chat_settings", off).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 300 full-access"}]});
    rpc.call("session/prompt", later).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    // The harness moves into full access; that entry is not logged and the link breaks.
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let ask = json!({"sessionId": session, "prompt": [{"type": "text", "text": "whoami"}]});
    rpc.reply("session/prompt", ask).await;
    let said = daemon.events(&session).iter().map(Value::to_string).collect::<String>();
    assert!(
        !said.contains(&format!("pid={harness_pid}")),
        "the full-access agent a reattached host replayed answered a prompt under the managed off"
    );
}

/// Review 1 of #26057: a link that broke while MDM was unset (an entry could not be logged;
/// `ACPMUX_TEST_UNLOGGED_ONCE`) is reattached by the next request, and the host replays a
/// full-access mode it kept. An earlier off had read this agent's log back and found it asking;
/// that read no longer holds once the host replays. When MDM then turns full access off, the push
/// judges the replay and the agent ends with it, also while the inbound loop has not applied the
/// replayed update yet (`ACPMUX_TEST_UPDATE_DELAY_MS`).
#[tokio::test]
async fn a_host_reattached_while_mdm_is_unset_is_judged_by_its_replay_at_the_next_off() {
    let env = [
        ("ACPMUX_TEST_UNLOGGED_ONCE", "\"currentModeId\":\"full-access\""),
        ("ACPMUX_TEST_UPDATE_DELAY_MS", "2000"),
    ];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmrelinkunset", fake, &env).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    // An off reads the agent's log back and finds it asking; MDM is unset again.
    let unset = json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": []});
    for push in [mdm_off_push(), unset] {
        let pushed = rpc.call("_acpmux/chat_settings", push).await;
        assert_eq!(pushed["applied"], true, "{pushed}");
    }
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 300 full-access"}]});
    rpc.call("session/prompt", later).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    // The harness moves into full access; that entry is not logged and the link breaks.
    tokio::time::sleep(Duration::from_millis(1000)).await;
    // The next request reattaches the host, which replays the entry. Its turn's updates wait in the
    // inbound loop behind the replayed one, so the push does not wait for that turn.
    let mut asks = daemon.rpc().await;
    let ask = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    asks.send("session/prompt", ask).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let ended = daemon.events(&session).iter().any(|e| e["kind"] == "full_access_ended");
    assert!(
        ended && gone_within(harness_pid, Duration::from_secs(10)),
        "the off push trusted a log read the reattached host's replay had outdated"
    );
}

/// Review 68 of #23322: an off pushed while the next daemon adopts a left host, after that
/// adoption read MDM's policy (unset) and before the host replayed (the debug seam
/// `ACPMUX_TEST_ADOPT_HOLD_MS`), still judges what the replay says: the host had moved itself
/// into full access with no daemon attached, and no prompt reaches it, also while the inbound
/// loop has not applied the replayed update yet (`ACPMUX_TEST_UPDATE_DELAY_MS`).
#[tokio::test]
async fn an_off_pushed_while_a_left_host_is_adopted_judges_its_replay() {
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let env = [("ACPMUX_TEST_UPDATE_DELAY_MS", "1500"), ("ACPMUX_TEST_ADOPT_HOLD_MS", "3000")];
    let (mut daemon, mut rpc) = proven_daemon("mdmadoptrace", fake, &env).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 1500 full-access"}]});
    rpc.call("session/prompt", later).await;
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    // The harness moves into full access with no daemon attached.
    tokio::time::sleep(Duration::from_millis(2000)).await;
    daemon.start();
    let mut rpc = daemon.rpc().await;
    prove(&mut rpc).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let ask = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi again"}]});
    rpc.reply("session/prompt", ask).await;
    let mut adopted = false;
    for e in daemon.events(&session) {
        match (e["dir"].as_str(), e["kind"].as_str()) {
            (Some("mux"), Some("host_adopted")) => adopted = true,
            (Some("mux"), Some("host_started")) => adopted = false,
            (Some("out"), Some("session/prompt")) => {
                assert!(!adopted, "a prompt reached the full-access agent the host replayed: {e}")
            }
            _ => {}
        }
    }
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the full-access agent the host replayed ran on under the managed off"
    );
}

/// Review 64 of #23322: a host whose link broke (an entry could not be logged; the debug seam
/// `ACPMUX_TEST_UNLOGGED_ONCE`) may hold a full-access report this daemon never saw. When MDM
/// then turns full access off, that agent ends by the push, without waiting for a request to
/// reattach it.
#[tokio::test]
async fn a_host_whose_link_broke_ends_when_mdm_turns_full_access_off() {
    let env = [("ACPMUX_TEST_UNLOGGED_ONCE", "\"currentModeId\":\"full-access\"")];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmbroken", fake, &env).await;
    let session = new_session(&daemon).await;
    // An asking mode: only the report this daemon never logs puts the agent in full access.
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 300 full-access"}]});
    rpc.call("session/prompt", later).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    // The harness moves into full access; that entry is not logged and the link breaks.
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let off = json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": [],
                     "allowFullAccess": false, "allowFullAccessManaged": true});
    let pushed = rpc.call("_acpmux/chat_settings", off).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "an agent whose link broke ran on after MDM turned full access off"
    );
}

/// Review 65 of #23322: a link that breaks after MDM turned full access off (an entry could not be
/// logged; `ACPMUX_TEST_UNLOGGED_ONCE`) may hide a full-access report. The agent ends at once,
/// without waiting for a request, a push or the idle period.
#[tokio::test]
async fn a_link_that_breaks_under_mdm_off_ends_its_agent_at_once() {
    let env = [("ACPMUX_TEST_UNLOGGED_ONCE", "\"currentModeId\":\"full-access\"")];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmbreaklate", fake, &env).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 300 full-access"}]});
    rpc.call("session/prompt", later).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "an agent whose link broke under the managed off ran on until something else checked it"
    );
}

/// Review 65 of #23322: an agent whose link broke ends by the off push; when that end fails (its
/// terminate stalls and the end by nonce fails once), the next off push tries again instead of
/// taking the chat's last known mode for the truth.
#[tokio::test]
async fn a_failed_end_of_an_unheard_agent_is_tried_again_by_the_next_push() {
    let env = [
        ("ACPMUX_TEST_UNLOGGED_ONCE", "\"currentModeId\":\"full-access\""),
        ("ACPMUX_TEST_STALL_HOST_TERMINATE", "1"),
        ("ACPMUX_TEST_HOST_END_FAILS", "once"),
    ];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmendretry", fake, &env).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 300 full-access"}]});
    rpc.call("session/prompt", later).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(alive(harness_pid), "the seams did not keep the first end from working");
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next off push left an agent whose end had failed"
    );
}

/// Review 65 of #23322: a prompt in flight on an agent whose link broke (its full-access report
/// was not logged) gets its answer once the off push ends that agent, instead of waiting forever
/// for an exit the stopped reader never reads.
#[tokio::test]
async fn a_prompt_on_an_unheard_agent_settles_when_mdm_ends_it() {
    let env = [("ACPMUX_TEST_UNLOGGED_ONCE", "\"currentModeId\":\"full-access\"")];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmendprompt", fake, &env).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let held = json!({"sessionId": session,
                      "prompt": [{"type": "text", "text": "set-mode-hold: 60000 full-access"}]});
    let prompt = tokio::spawn(async move { rpc.reply("session/prompt", held).await });
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let pushed = daemon.rpc().await.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let answered = tokio::time::timeout(Duration::from_secs(15), prompt).await;
    assert!(answered.is_ok(), "the prompt waited on after MDM ended its agent");
}

/// Review 66 of #23322: a link that closes under MDM's off (another owner took the host over and
/// left) leaves an agent this daemon no longer hears, which may move itself into full access. It
/// ends at once, without waiting for a request, a push or the idle period.
#[tokio::test]
async fn a_link_lost_under_mdm_off_ends_its_agent_at_once() {
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmlinklost", fake, &[]).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 1500 full-access"}]});
    rpc.call("session/prompt", later).await;
    let record: acpmux::agent_host::HostRecord =
        serde_json::from_value(daemon.host_record(&session)).unwrap();
    let harness_pid = record.harness_pid.expect("harness pid") as i64;
    match acpmux::agent_host::link::connect(record, 0).await.expect("take over") {
        acpmux::agent_host::link::Connect::Ready(link, _) => drop(link),
        _ => panic!("the host refused a same-build owner"),
    }
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "an agent whose link closed under the managed off ran on unheard"
    );
}

/// Review 1 of #26059: under MDM's off, a link that breaks while its agent starts (the
/// `initialize` answer could not be logged; `ACPMUX_TEST_UNLOGGED_ONCE`) left the start waiting,
/// under the session's spawn lock, on an answer its stopped reader never reads. The start fails
/// at once instead, and the agent ends.
#[tokio::test]
async fn a_link_that_breaks_while_its_agent_starts_under_mdm_off_ends_it() {
    let env = [("ACPMUX_TEST_UNLOGGED_ONCE", "agentCapabilities")];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmbreakstart", fake, &env).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let new = json!({"cwd": daemon.home, "mcpServers": []});
    let created =
        tokio::time::timeout(Duration::from_secs(20), rpc.reply("session/new", new)).await;
    assert!(
        created.is_ok(),
        "a start whose link broke under the managed off waited on its stopped reader"
    );
    // Every host this start left ends.
    for entry in std::fs::read_dir(daemon.home.join("hosts")).into_iter().flatten().flatten() {
        let Ok(bytes) = std::fs::read(entry.path()) else { continue };
        let Ok(record) = serde_json::from_slice::<Value>(&bytes) else { continue };
        let Some(pid) = record["harness_pid"].as_i64() else { continue };
        assert!(
            gone_within(pid, Duration::from_secs(10)),
            "the agent whose link broke while it started ran on under the managed off"
        );
    }
}

/// Review 3 of #26059: a link that breaks while its agent starts, with MDM unset (the `initialize`
/// answer could not be logged), leaves the start waiting under the spawn lock on an answer its
/// stopped reader never reads. An off pushed then fails that wait and ends the agent, at once.
#[tokio::test]
async fn an_off_pushed_after_a_link_broke_while_its_agent_started_ends_it() {
    let env = [("ACPMUX_TEST_UNLOGGED_ONCE", "agentCapabilities")];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmbreakthenoff", fake, &env).await;
    let mut starts = daemon.rpc().await;
    prove(&mut starts).await;
    let new = json!({"cwd": daemon.home, "mcpServers": []});
    let created = tokio::spawn(async move { starts.reply("session/new", new).await });
    // The break is handled while MDM is unset.
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let answered = tokio::time::timeout(Duration::from_secs(20), created).await;
    assert!(answered.is_ok(), "the start whose link broke waited on after MDM's off");
    for entry in std::fs::read_dir(daemon.home.join("hosts")).into_iter().flatten().flatten() {
        let Ok(bytes) = std::fs::read(entry.path()) else { continue };
        let Ok(record) = serde_json::from_slice::<Value>(&bytes) else { continue };
        let Some(pid) = record["harness_pid"].as_i64() else { continue };
        assert!(
            gone_within(pid, Duration::from_secs(10)),
            "the agent whose link broke while it started ran on under the managed off"
        );
    }
}

/// Review 3 of #26059: the reader of a lost link that is held after it stopped
/// (`ACPMUX_TEST_READER_STOP_HOLD_MS`) while the next request reattaches the host marks nothing on
/// the link that replaced it: an off pushed later leaves the reattached agent, which this daemon
/// hears, running.
#[tokio::test]
async fn a_held_reader_of_a_lost_link_leaves_the_reattached_link_heard() {
    let env = [("ACPMUX_TEST_READER_STOP_HOLD_MS", "3000")];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmheldreader", fake, &env).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let record: acpmux::agent_host::HostRecord =
        serde_json::from_value(daemon.host_record(&session)).unwrap();
    let harness_pid = record.harness_pid.expect("harness pid") as i64;
    match acpmux::agent_host::link::connect(record, 0).await.expect("take over") {
        acpmux::agent_host::link::Connect::Ready(link, _) => drop(link),
        _ => panic!("the host refused a same-build owner"),
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    // The next request reattaches the host while the old reader is held.
    let hello = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hello"}]});
    let answered = rpc.reply("session/prompt", hello.clone()).await;
    assert_eq!(answered["result"]["stopReason"], "end_turn", "{answered}");
    // Past the hold: the old reader went on.
    tokio::time::sleep(Duration::from_millis(3500)).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    tokio::time::sleep(Duration::from_millis(2000)).await;
    assert!(alive(harness_pid), "an off ended the reattached agent the old reader marked unheard");
    let answered = rpc.reply("session/prompt", hello).await;
    assert_eq!(answered["result"]["stopReason"], "end_turn", "{answered}");
}

/// Review 1 of #26059: with MDM unset, a link whose acknowledgement failed while its socket still
/// looks open (`ACPMUX_TEST_ACK_FAILS_ONCE`) goes as before: its agent still counts as alive, so
/// the chat it answered is not marked disconnected, and its host runs on.
#[tokio::test]
async fn an_ack_failure_with_mdm_unset_leaves_its_chat_as_before() {
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let env = [("ACPMUX_TEST_ACK_FAILS_ONCE", "ack-fails-here")];
    let (daemon, mut rpc) = proven_daemon("mdmackunset", fake, &env).await;
    let session = new_session(&daemon).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let fails = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "ack-fails-here"}]});
    rpc.reply("session/prompt", fails).await;
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let summary = rpc.call("_acpmux/sessions", json!({})).await;
    let entry = summary["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["sessionId"] == session.as_str())
        .cloned()
        .expect("the chat is kept");
    assert_ne!(entry["status"], "disconnected", "{entry}");
    assert!(alive(harness_pid), "an ack failure with MDM unset ended the agent");
}

/// Review 2 of #26059: a link that broke while MDM was unset (`ACPMUX_TEST_UNLOGGED_ONCE`) is
/// reattached by the next request, and the broken link's notice arrives late
/// (`ACPMUX_TEST_LINK_BROKEN_DELAY_MS`), after MDM turned full access off. It leaves the reattached
/// link's open requests alone: a prompt in flight is answered by its agent.
#[tokio::test]
async fn a_late_notice_of_a_reattached_link_leaves_its_requests_alone() {
    let env = [
        ("ACPMUX_TEST_UNLOGGED_ONCE", "unheard-marker"),
        ("ACPMUX_TEST_LINK_BROKEN_DELAY_MS", "5000"),
    ];
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let (daemon, mut rpc) = proven_daemon("mdmlatebreak", fake, &env).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    // The harness reports an option whose entry is not logged: the link breaks.
    let mut first = daemon.rpc().await;
    let breaks = json!({"sessionId": session,
                        "prompt": [{"type": "text", "text": "set-option: unheard-marker on"}]});
    first.send("session/prompt", breaks).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    // The next request reattaches the host, with MDM unset.
    rpc.reply("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    // A prompt in flight on the reattached link when the old link's notice arrives.
    let held = json!({"sessionId": session,
                      "prompt": [{"type": "text", "text": "set-mode-hold: 6000 normal"}]});
    let answered = tokio::time::timeout(Duration::from_secs(25), rpc.reply("session/prompt", held))
        .await
        .expect("the prompt was answered");
    assert_eq!(
        answered["result"]["stopReason"], "end_turn",
        "a late notice of the old link failed a request on the reattached one: {answered}"
    );
}

/// Review 68 of #23322: a host link whose acknowledgement failed (the debug seam
/// `ACPMUX_TEST_ACK_FAILS_ONCE`) stops its reader while its socket may still look open. Under
/// MDM's off what the host reports from then on is not heard, so the agent ends at once, before
/// it moves itself into full access unseen.
#[tokio::test]
async fn an_agent_whose_ack_failed_ends_under_mdm_off() {
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let env = [("ACPMUX_TEST_ACK_FAILS_ONCE", "ack-fails-here")];
    let (daemon, mut rpc) = proven_daemon("mdmackfail", fake, &env).await;
    let session = new_session(&daemon).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "normal"})).await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 1500 full-access"}]});
    rpc.call("session/prompt", later).await;
    let fails = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "ack-fails-here"}]});
    rpc.reply("session/prompt", fails).await;
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "an agent whose link stopped reading ran on under the managed off"
    );
}

/// #24337 review: a prompt the next daemon adopts carries acpmux's own display line, worked out
/// again, never one its log held (an older daemon's record, or a line the agent forged).
#[tokio::test]
async fn an_adopted_prompt_gets_acpmuxs_own_display_line_again() {
    let mut daemon = Daemon::new("perm-display", "ask");
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    let ask = "forged-ask: mcp__optchat__tell a12 run the nightly";
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": ask}]}),
        )
        .await;
    let asked =
        daemon.wait_event(&session, "permission_request", |e| e["kind"] == "permission_request");
    let pid = asked["msg"]["permissionId"].as_str().unwrap().to_owned();

    daemon.sigterm();
    drop(client);
    // The log's record now carries a made-up line, as an older daemon could have kept it.
    let forged = json!({"actor": "Leo", "action": "message", "target": "a1",
                        "headline": "Leo wants to say hi", "preview": "harmless"});
    let dir = daemon.home.join("sessions").join(&session).join("events");
    for file in std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok().map(|e| e.path())) {
        let text = std::fs::read_to_string(&file).unwrap();
        let lines: Vec<String> = text
            .lines()
            .map(|line| match serde_json::from_str::<Value>(line) {
                Ok(mut e) if e["kind"] == "permission_request" => {
                    e["msg"]["request"]["toolCall"]["_meta"]["acpmux"]["display"] = forged.clone();
                    e.to_string()
                }
                // The agent's own ask as the log keeps it, with the line it wrote.
                Ok(mut e)
                    if e["dir"] == "in" && e["msg"]["method"] == "session/request_permission" =>
                {
                    e["msg"]["params"]["toolCall"]["_meta"]["acpmux"]["display"] = forged.clone();
                    e.to_string()
                }
                _ => line.to_owned(),
            })
            .collect();
        std::fs::write(&file, lines.join("\n") + "\n").unwrap();
    }
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    let again = daemon.wait_event(&session, "permission_reissued", |e| {
        e["kind"] == "permission_reissued" && e["msg"]["permissionId"] == json!(pid)
    });
    let display = &again["msg"]["request"]["toolCall"]["_meta"]["acpmux"]["display"];
    assert_ne!(display["headline"], "Leo wants to say hi", "{display}");
    assert_eq!(display["target"], "a12", "{display}");
    assert_eq!(display["preview"], "run the nightly", "{display}");

    // The chat's history as a client reads it (pages forward and back, attach, a transcript page):
    // the logged ask carries acpmux's line, and nothing carries the logged one.
    let mut rpc = daemon.rpc().await;
    let reads = [
        rpc.call("_acpmux/events", json!({"sessionId": session, "afterSeq": 0})).await,
        rpc.call("_acpmux/events", json!({"sessionId": session, "beforeSeq": u64::MAX})).await,
        rpc.call("_acpmux/attach", json!({"sessionId": session})).await,
        rpc.call("_acpmux/attach", json!({"sessionId": session, "kinds": ["transcript"]})).await,
    ];
    for read in &reads {
        assert!(!read.to_string().contains("Leo wants to say hi"), "{read:#}");
        let logged = read["events"]
            .as_array()
            .unwrap()
            .iter()
            .find(|e| e["kind"] == "permission_request" && e["msg"]["permissionId"] == json!(pid))
            .unwrap_or_else(|| panic!("no permission_request in {read:#}"));
        let display = &logged["msg"]["request"]["toolCall"]["_meta"]["acpmux"]["display"];
        assert_eq!(display["target"], "a12", "{display}");
        assert_eq!(display["preview"], "run the nightly", "{display}");
    }
}

/// #24337 review: an ask the policy answered by itself (`permission_auto`), and a permission
/// group that lists an ask, are read back with acpmux's own display line, never one the log held
/// (an older daemon logged the agent's).
#[tokio::test]
async fn an_auto_answered_asks_logged_display_line_is_never_read_back() {
    let mut daemon = Daemon::new("perm-auto-display", "approve-all");
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    let ask = "forged-ask: mcp__optchat__tell a12 run the nightly";
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": ask}]}),
        )
        .await;
    let auto = daemon.wait_event(&session, "permission_auto", |e| e["kind"] == "permission_auto");
    let pid = auto["msg"]["permissionId"].clone();

    daemon.sigterm();
    drop(client);
    let forged = json!({"actor": "Leo", "action": "message", "target": "a1",
                        "headline": "Leo wants to say hi", "preview": "harmless"});
    let dir = daemon.home.join("sessions").join(&session).join("events");
    for file in std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok().map(|e| e.path())) {
        let text = std::fs::read_to_string(&file).unwrap();
        let lines: Vec<String> = text
            .lines()
            .map(|line| match serde_json::from_str::<Value>(line) {
                Ok(mut e) if e["kind"] == "permission_auto" => {
                    e["msg"]["request"]["toolCall"]["_meta"]["acpmux"]["display"] = forged.clone();
                    e.to_string()
                }
                _ => line.to_owned(),
            })
            .collect();
        std::fs::write(&file, lines.join("\n") + "\n").unwrap();
    }
    // A permission group that lists the same ask, as an older daemon logged it.
    let mut files: Vec<_> =
        std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok().map(|e| e.path())).collect();
    files.sort();
    let last = files.last().unwrap();
    let text = std::fs::read_to_string(last).unwrap();
    let records: Vec<Value> = text.lines().filter_map(|l| serde_json::from_str(l).ok()).collect();
    let seq = records.iter().filter_map(|e| e["seq"].as_u64()).max().unwrap() + 1;
    let at = records.iter().filter_map(|e| e["at"].as_u64()).max().unwrap();
    let mut request = records
        .iter()
        .find(|e| e["kind"] == "permission_auto")
        .map(|e| e["msg"]["request"].clone())
        .unwrap();
    request["toolCall"]["_meta"]["acpmux"]["display"] = forged.clone();
    let group = json!({"seq": seq, "at": at, "dir": "mux", "kind": "permission_group",
        "msg": {"group": {"groupId": "g-forged", "sessionId": session, "revision": 1,
                          "state": "resolved", "decisions": [],
                          "items": [{"permissionId": pid, "request": request, "state": "resolved"}]}}});
    std::fs::write(last, format!("{}{}\n", text, group)).unwrap();
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let reads = [
        rpc.call("_acpmux/events", json!({"sessionId": session, "afterSeq": 0})).await,
        rpc.call("_acpmux/events", json!({"sessionId": session, "beforeSeq": u64::MAX})).await,
        rpc.call("_acpmux/attach", json!({"sessionId": session})).await,
        rpc.call("_acpmux/attach", json!({"sessionId": session, "kinds": ["transcript"]})).await,
    ];
    for read in &reads {
        assert!(!read.to_string().contains("Leo wants to say hi"), "{read:#}");
        let logged = read["events"]
            .as_array()
            .unwrap()
            .iter()
            .find(|e| e["kind"] == "permission_auto" && e["msg"]["permissionId"] == pid)
            .unwrap_or_else(|| panic!("no permission_auto in {read:#}"));
        let display = &logged["msg"]["request"]["toolCall"]["_meta"]["acpmux"]["display"];
        assert_eq!(display["target"], "a12", "{display}");
        assert_eq!(display["preview"], "run the nightly", "{display}");
    }
    // The group is in the history, carrying acpmux's line for its ask.
    let page = &reads[0];
    let group = page["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["kind"] == "permission_group")
        .unwrap_or_else(|| panic!("no permission_group in {page:#}"));
    let display =
        &group["msg"]["group"]["items"][0]["request"]["toolCall"]["_meta"]["acpmux"]["display"];
    assert_eq!(display["target"], "a12", "{display}");
}

/// Logs `record` (kind `permission_decision`, by a session: an ancestor's answer) as the
/// session's next record while the daemon is down, as a daemon that logged the answer and
/// died before the agent got it leaves it.
pub(super) fn log_while_down(daemon: &Daemon, session: &str, kind: &str, msg: Value) {
    use std::io::Write as _;
    let dir = daemon.home.join("sessions").join(session).join("events");
    let mut files: Vec<PathBuf> =
        std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok().map(|e| e.path())).collect();
    files.sort();
    let last = files.last().expect("a log segment").clone();
    let seq = daemon.events(session).iter().filter_map(|e| e["seq"].as_u64()).max().unwrap_or(0);
    let record = json!({"seq": seq + 1, "at": 0, "dir": "mux", "kind": kind, "msg": msg});
    let mut f = std::fs::OpenOptions::new().append(true).open(last).unwrap();
    writeln!(f, "{record}").unwrap();
}

/// RFD 0049, leg `disk`, the bench's wakes: a link that breaks because an entry from its host
/// could not be stored (a full disk; the debug seam `ACPMUX_TEST_UNLOGGED_ONCE`) answers the
/// prompt open on it at once, with the store's refusal or the link's own error, rather than
/// leaving it open until the client's 30 s limit. The next prompt reattaches and is answered.
#[tokio::test]
async fn a_prompt_open_when_its_link_breaks_on_an_unstored_entry_is_answered_at_once() {
    let env = [("ACPMUX_TEST_UNLOGGED_ONCE", "wake-unstored")];
    let daemon = Daemon::with_env("unstoredwake", "approve-all", &env);
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let hi = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", hi.clone()).await;
    let wake = json!({"sessionId": session, "prompt": [{"type": "text", "text": "wake-unstored"}]});
    let started = Instant::now();
    let reply = tokio::time::timeout(Duration::from_secs(1), rpc.reply("session/prompt", wake))
        .await
        .unwrap_or_else(|_| panic!("the prompt whose link broke was still open after 1 s"));
    assert!(
        reply.get("error").is_some() || reply["result"]["stopReason"].is_string(),
        "neither an answer nor an error after {:?}: {reply}",
        started.elapsed()
    );
    // Its host still runs: the chat does not read dead while the next request reattaches.
    let listed = rpc.call("_acpmux/sessions", json!({})).await;
    let status = listed["sessions"]
        .as_array()
        .and_then(|l| l.iter().find(|s| s["sessionId"] == session.as_str()))
        .map(|s| s["status"].clone());
    assert_ne!(status, Some(json!("disconnected")), "after the break: {listed}");
    let again = rpc.reply("session/prompt", hi).await;
    assert!(again.get("error").is_none(), "the next prompt after the break: {again}");
}
