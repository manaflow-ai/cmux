//! Wire tests for the ask at the sign-in wall (RFD 0125 D7.3,
//! server/browser_wall.rs).

use super::super::*;

fn run_as(mux: &Arc<Mux>, request: Value, verified_app: bool) -> anyhow::Result<Value> {
    let writer = MessageWriter::new(QueuedSink {
        outbound: Arc::new(BoundedOutbound::default()),
        control: None,
    });
    let command: Command = serde_json::from_value(request)?;
    let client = mux.local_test_client(0);
    origin_gate::set_role_for_test(mux, client, "main");
    origin_gate::set_verified_app_for_test(mux, client, verified_app);
    handle_command(mux, client, command, &writer)
}

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    run_as(mux, request, true)
}

fn wall_mux() -> Arc<Mux> {
    let mux = Mux::new_for_test("browser-wall", crate::SurfaceOptions::default());
    set_chip(&mux, true);
    mux
}

fn set_chip(mux: &Arc<Mux>, on: bool) {
    let meta = cmux_config::WriteMeta { origin: cmux_config::Origin::User, ..Default::default() };
    mux.settings_apply(cmux_config::Op::Set {
        target: cmux_config::Target::Key(super::WALL_CHIP_SETTING.to_string()),
        value: json!(on),
        meta,
    })
    .expect("set browser.agents.wallChip");
}

#[test]
fn the_chip_is_off_by_default() {
    let mux = Mux::new_for_test("browser-wall-off", crate::SurfaceOptions::default());
    let asked = run(&mux, ask("wall-o1", "https://github.com/login")).unwrap();
    assert!(asked["chip"].is_null(), "{asked}");
    assert_eq!(asked["off"], true);
    // Off asks nothing, so turning it on still asks once.
    set_chip(&mux, true);
    assert!(!run(&mux, ask("wall-o1", "https://github.com/login")).unwrap()["chip"].is_null());
}

fn ask(session: &str, url: &str) -> Value {
    json!({"cmd":"ask-browser-wall","session":session,"agent":"Claude","workspace":"w-1","url":url})
}

#[test]
fn a_sign_in_page_asks_once_per_site_per_session() {
    let mux = wall_mux();
    let first = run(&mux, ask("wall-s1", "https://github.com/login")).unwrap();
    let chip = &first["chip"];
    assert_eq!(chip["site"], "github.com");
    assert_eq!(chip["text"], "Lend your github.com sign-in to Claude: Read, Read and act");
    assert_eq!(
        chip["choices"],
        json!([{"tier":"read","label":"Read"},{"tier":"act","label":"Read and act"}])
    );
    assert_eq!(chip["offers_remember"], true);
    // Once: the same wall on another host of the site asks nothing.
    let again = run(&mux, ask("wall-s1", "https://gist.github.com/login")).unwrap();
    assert!(again["chip"].is_null(), "{again}");
    // Another session is asked; a page that is no wall asks nothing.
    assert!(!run(&mux, ask("wall-s2", "https://github.com/login")).unwrap()["chip"].is_null());
    assert!(run(&mux, ask("wall-s3", "https://github.com/manaflow-ai")).unwrap()["chip"].is_null());
    // The session ended: a new one with its id is asked again.
    run(&mux, json!({"cmd":"end-browser-wall-session","session":"wall-s1"})).unwrap();
    assert!(!run(&mux, ask("wall-s1", "https://github.com/login")).unwrap()["chip"].is_null());
}

#[test]
fn a_lease_refusal_is_a_wall_and_no_workspace_offers_no_remember() {
    let mux = wall_mux();
    let asked = run(
        &mux,
        json!({"cmd":"ask-browser-wall","session":"wall-r1","agent":"Codex",
               "url":"https://www.figma.com/files","lease_refused":true}),
    )
    .unwrap();
    assert_eq!(asked["chip"]["site"], "figma.com");
    assert_eq!(asked["chip"]["offers_remember"], false);
    // The agent's tool error itself: the host's lease refusal names the page.
    let refusal = "browser.click: https://github.com/settings is blocked: github.com is not lent \
                   to this session (no live browser grant on the person's profile)";
    let asked = run(
        &mux,
        json!({"cmd":"ask-browser-wall","session":"wall-r1","agent":"Codex","workspace":"w-1",
               "refusal":refusal}),
    )
    .unwrap();
    assert_eq!(asked["chip"]["site"], "github.com");
    assert_eq!(asked["chip"]["remember_label"], "Remember for this workspace");
    // Another refusal is no wall.
    let other = json!({"cmd":"ask-browser-wall","session":"wall-r1","agent":"Codex",
                       "refusal":"browser.goto: https://x.test/a is blocked: not a valid URL"});
    assert!(run(&mux, other).unwrap()["chip"].is_null());
}

#[test]
fn one_click_writes_a_session_lease_from_the_chip() {
    let mux = wall_mux();
    let answered = run(
        &mux,
        json!({"cmd":"answer-browser-wall","session":"wall-a1","agent":"Claude",
               "workspace":"w-1","site":"github.com","tier":"act"}),
    )
    .unwrap();
    let grant = &answered["browser_grant"];
    assert_eq!(grant["agent_scope"], "session");
    assert_eq!(grant["holder"], "wall-a1");
    assert_eq!(grant["tier"], "act");
    assert_eq!(grant["granted_via"], "chip");
    let lasts = grant["expires_at"].as_u64().unwrap() - grant["created_at"].as_u64().unwrap();
    assert_eq!(lasts, cmux_browser_grants::DEFAULT_LEASE_MS);
    // The session's live leases, ready for the browser host.
    assert_eq!(
        answered["leases"],
        json!([{"site":"github.com","tier":"act","expiresAt":grant["expires_at"]}])
    );
    // No browser session named: the app hands them; none was handed here.
    assert!(answered["handed"].is_null(), "{answered}");
}

#[test]
fn an_answer_hands_the_agents_browser_session_its_leases() {
    let mux = wall_mux();
    let answered = run(
        &mux,
        json!({"cmd":"answer-browser-wall","session":"wall-h1","agent":"Claude",
               "browser_session":"claude-1","site":"github.com","tier":"read"}),
    )
    .unwrap();
    // This test daemon runs no host: the grant is written, the handoff says why not.
    assert_eq!(answered["browser_grant"]["tier"], "read");
    assert_eq!(answered["handed"], json!({"ok": false, "reason": "no browser host"}));
}

#[test]
fn remember_writes_a_workspace_lease() {
    let mux = wall_mux();
    let answered = run(
        &mux,
        json!({"cmd":"answer-browser-wall","session":"wall-m1","agent":"Claude",
               "workspace":"w-1","site":"github.com","tier":"read","remember":true}),
    )
    .unwrap();
    assert_eq!(answered["browser_grant"]["agent_scope"], "workspace");
    assert_eq!(answered["browser_grant"]["holder"], "w-1");
}

#[test]
fn the_chip_never_lends_commit_and_only_the_person_answers() {
    let mux = wall_mux();
    let commit = json!({"cmd":"answer-browser-wall","session":"wall-c1","agent":"Claude",
                        "site":"github.com","tier":"commit"});
    assert!(run(&mux, commit).is_err());
    let read = json!({"cmd":"answer-browser-wall","session":"wall-c1","agent":"Claude",
                      "site":"github.com","tier":"read"});
    let refused = run_as(&mux, read, false).unwrap_err();
    assert!(refused.to_string().contains("only a person lends a sign-in"), "{refused}");
}
