use super::*;

/// An error path never walks the chats folder (a request task must not block on it);
/// a size `daemon status` measured is reused.
#[test]
fn only_a_measure_walks_the_chats_folder() {
    let dir = std::env::temp_dir().join(format!("acpmux-chats-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("a"), vec![0u8; 4096]).unwrap();
    assert_eq!(chats_size(&dir, false), None, "an error path must not walk");
    let measured = chats_size(&dir, true);
    assert!(measured.is_some_and(|n| n >= 4096));
    assert_eq!(chats_size(&dir, false), measured, "then it reuses the measure");
    let _ = std::fs::remove_dir_all(&dir);
}

fn kind_of(e: &RpcError) -> Option<&str> {
    e.data.as_ref()?.get("errorKind")?.as_str()
}

/// A turn the agent failed because it does not know its model (Claude Code refused
/// `fable-5.2`, Leo 2026-11-22) is `model.unrecognized`, for a sweeper; capacity is not.
#[test]
fn a_model_the_agent_does_not_know_is_model_unrecognized() {
    let e = RpcError::new(
        -32603,
        "[claude-code:unrecognized_model] There's an issue with the selected model \
             (fable-5.2). It may not exist or you may not have access to it.",
    );
    let mut typed = e.clone();
    annotate_as(&mut typed, None, dead_process(&e));
    assert_eq!(kind_of(&typed), Some(kind::MODEL_UNRECOGNIZED), "{typed:?}");
    let busy =
        RpcError::new(-32603, "Selected model is at capacity. Please try a different model.");
    let mut typed = busy.clone();
    annotate_as(&mut typed, None, dead_process(&busy));
    assert_ne!(kind_of(&typed), Some(kind::MODEL_UNRECOGNIZED), "{typed:?}");
}

/// Every form the turn finalizer treats as a dead process is `agent.exited`: the bare ACP
/// closes, "Internal error" and a short -32603. A long -32603 is the agent's own answer.
#[test]
fn the_finalizers_dead_process_forms_are_agent_exited() {
    for e in [
        RpcError::internal("agent process closed"),
        RpcError::new(-32603, "Internal error"),
        RpcError::new(-32000, "Internal error"),
        RpcError::new(-32603, "simulated internal error"),
    ] {
        let mut typed = e.clone();
        annotate_as(&mut typed, None, dead_process(&e));
        assert_eq!(kind_of(&typed), Some(kind::AGENT_EXITED), "{e:?}");
    }
    let answer = RpcError::new(
        -32603,
        "stream disconnected before completion: error sending request for url",
    );
    let mut typed = answer.clone();
    annotate_as(&mut typed, None, dead_process(&answer));
    assert_eq!(kind_of(&typed), None);
}

/// A request's reply is not a turn: a short internal error there is the daemon's own
/// failure, not a dead agent, and keeps no kind.
#[test]
fn a_short_request_error_is_not_agent_exited() {
    for e in [
        RpcError::internal("no agent session"),
        RpcError::internal("session/new returned no sessionId"),
        RpcError::new(-32603, "Internal error"),
    ] {
        let mut typed = e.clone();
        annotate(&mut typed, None);
        assert_eq!(kind_of(&typed), None, "{e:?}");
    }
    let mut closed = RpcError::internal("agent process closed");
    annotate(&mut closed, None);
    assert_eq!(kind_of(&closed), Some(kind::AGENT_EXITED));
}

/// An agent that cannot start because the disk is full says to free space, with the
/// disk's details; any other start failure is still `spawn.failed`.
#[test]
fn a_full_disk_at_spawn_is_disk_full() {
    let cwd = std::env::temp_dir();
    let errors = [std::io::ErrorKind::StorageFull, std::io::ErrorKind::QuotaExceeded]
        .map(std::io::Error::from);
    #[cfg(unix)]
    let errors = errors
        .into_iter()
        .chain([libc::ENOSPC, libc::EDQUOT].map(std::io::Error::from_raw_os_error));
    for error in errors {
        let e = anyhow::Error::from(error);
        let typed = spawn_failed(&e, "claude", "claude", &cwd);
        assert_eq!(kind_of(&typed), Some(kind::DISK_FULL), "{typed:?}");
        let data = typed.data.as_ref().unwrap();
        assert!(data["recovery"].as_str().unwrap().starts_with("The disk is full."), "{data}");
        assert!(data["details"]["freeBytes"].is_u64(), "{data}");
    }
    let e = anyhow::Error::from(std::io::Error::from_raw_os_error(libc::ENOENT));
    let typed = spawn_failed(&e, "claude", "claude", &cwd);
    assert_eq!(kind_of(&typed), Some(kind::SPAWN_FAILED), "{typed:?}");
}

/// A full disk a peer reported names that peer, never this machine's disk.
#[test]
fn a_peers_full_disk_names_the_peer_not_this_disk() {
    let mut e = RpcError::internal("write chat log: No space left on device (os error 28)");
    annotate_peer(&mut e, "big-blue");
    annotate(&mut e, None);
    assert_eq!(kind_of(&e), Some(kind::DISK_FULL));
    let data = e.data.as_ref().unwrap();
    assert_eq!(data["details"], json!({"peer": "big-blue"}), "{data}");
    assert!(data["recovery"].as_str().unwrap().contains("big-blue"), "{data}");
    let mut other = RpcError::internal("no agent session");
    annotate_peer(&mut other, "big-blue");
    assert!(other.data.is_none(), "{other:?}");
}

/// The finalizer adds the agent's last stderr line before typing: a dead process stays
/// `agent.exited` under its longer message, and a full disk in that line wins.
#[test]
fn a_dead_process_with_its_stderr_line_is_still_typed() {
    let mut e = RpcError::new(-32603, "Internal error (claude): model client crashed");
    annotate_as(&mut e, None, true);
    assert_eq!(kind_of(&e), Some(kind::AGENT_EXITED));
    let mut e = RpcError::new(-32603, "Internal error (claude): write: No space left on device");
    annotate_as(&mut e, None, true);
    assert_eq!(kind_of(&e), Some(kind::DISK_FULL));
}

/// A turn whose agent says it is not signed in is `auth.signed_out`, one whose credential
/// expired `auth.expired`, before `agent.exited` when the agent died of it. A connection
/// or capacity error is never an auth kind, whatever word about a token it carries.
#[test]
fn a_sign_in_failure_is_typed_and_a_transport_error_is_not() {
    for (message, dead, want) in [
        ("Not logged in · Please run /login", false, Some(kind::AUTH_SIGNED_OUT)),
        ("Invalid API key · Fix external API key", false, Some(kind::AUTH_SIGNED_OUT)),
        ("log in to Muse before opening a session", false, Some(kind::AUTH_SIGNED_OUT)),
        (
            "agent process closed (claude): Not logged in · Please run /login",
            true,
            Some(kind::AUTH_SIGNED_OUT),
        ),
        (
            "API Error: 401 OAuth token has expired. Please obtain a new token.",
            false,
            Some(kind::AUTH_EXPIRED),
        ),
        (
            "Provided authentication token is expired. Please try signing in again.",
            false,
            Some(kind::AUTH_EXPIRED),
        ),
        (
            "Failed to authenticate: OAuth session expired and could not be refreshed",
            false,
            Some(kind::AUTH_EXPIRED),
        ),
        (
            "HTTP 503: Failed to authenticate: OAuth session expired and could not be refreshed",
            false,
            None,
        ),
        ("API Error: Connection error.", false, None),
        ("HTTP 503: authentication_failed", false, None),
        ("HTTP 502: authentication_failed", false, None),
        ("HTTP 504: credential expired", false, None),
        ("Not logged in · Please run /login (connection error)", false, None),
        ("HTTP 400: invalid token expiry value", false, None),
        ("stream disconnected before completion: the token stream expired", false, None),
        (
            "API Error: 503 no non-exhausted claude accounts; the login pool expires soon",
            false,
            None,
        ),
        ("agent process closed", true, Some(kind::AGENT_EXITED)),
        (
            r#"API Error: 503 {"error":{"code":"inference.gateway_offline","message":"Your model gateway is offline"}}"#,
            false,
            Some(kind::GATEWAY_OFFLINE),
        ),
        (
            r#"API Error: 502 {"error":{"code":"inference.gateway_login","message":"the agent's sign-in on your Mac expired"}}"#,
            true,
            Some(kind::GATEWAY_LOGIN),
        ),
    ] {
        let mut e = RpcError::new(-32000, message);
        annotate_as(&mut e, None, dead);
        assert_eq!(kind_of(&e), want, "{message}");
        if want.is_some_and(|k| k.starts_with("gateway.")) {
            let recovery = e.data.as_ref().unwrap()["recovery"].as_str().unwrap().to_owned();
            assert!(
                recovery.contains("your Mac") && !recovery.contains("harness login"),
                "{recovery}"
            );
        }
        if want.is_some_and(|k| k.starts_with("auth.")) {
            let recovery = e.data.as_ref().unwrap()["recovery"].as_str().unwrap().to_owned();
            assert!(recovery.contains("cmux harness login"), "{recovery}");
        }
    }
}

/// A start the agent refused for its sign-in (cursor-agent's ACP auth_required, gemini's
/// "API key missing", grok's "Authentication required") gains `agent.sign_in_required`
/// naming the harness; any other start error, or an outage that mentions a token, does not
/// (hq#11225).
#[test]
fn a_start_refused_for_its_sign_in_names_the_harness() {
    for (code, message, harness) in [
        (ACP_AUTH_REQUIRED, "Authentication required", "cursor"),
        (-32603, "API key missing", "gemini"),
        (-32603, "agent process closed (grok): Authentication required", "grok"),
        (-32603, "Invalid API key · Please run /login", "claude"),
    ] {
        let mut e = RpcError::new(code, message);
        assert!(start_sign_in(&mut e, harness), "{message}");
        let data = e.data.unwrap();
        assert_eq!(data["reason"], SIGN_IN_REQUIRED, "{message}");
        assert_eq!(data["errorKind"], kind::AUTH_SIGNED_OUT, "{message}");
        assert_eq!(data["details"]["harness"], harness);
        let recovery = data["recovery"].as_str().unwrap();
        assert!(recovery.contains(&format!("cmux harness login {harness}")), "{recovery}");
        assert_eq!(e.message, message, "the agent's own words stay");
    }
    let mut expired = RpcError::new(-32603, "OAuth token has expired");
    assert!(start_sign_in(&mut expired, "claude"));
    assert_eq!(expired.data.unwrap()["errorKind"], kind::AUTH_EXPIRED);
    for (code, message) in [
        (-32603, "spawn harness process: No such file or directory"),
        (-32603, "HTTP 503: authentication_failed"),
        (-32602, "bad params"),
        (ACP_AUTH_REQUIRED, "quota exceeded for this project"),
        (ACP_AUTH_REQUIRED, "internal server error"),
        (-32603, "not authenticated yet, retrying"),
    ] {
        let mut e = RpcError::new(code, message);
        assert!(!start_sign_in(&mut e, "cursor"), "{message}");
        assert!(e.data.is_none(), "{message}");
    }
}

/// grok 1.0.77, signed out on a fresh Cloud machine, answers `session/new` with -32000
/// "Authentication required" and the string data "no auth method id provided" (its own
/// words, run by hand against `grok agent stdio`). A start typed only object data, so grok's
/// start reached the app as a bare `agent_session.refused` (cloud harness matrix,
/// grok-app-start). The sign-in is typed, and the agent's data stays under `agentData`.
#[test]
fn a_signed_out_start_with_string_data_names_the_harness() {
    let mut e = RpcError::new(ACP_AUTH_REQUIRED, "Authentication required");
    e.data = Some(json!("no auth method id provided"));
    assert!(start_sign_in(&mut e, "grok"));
    let data = e.data.unwrap();
    assert_eq!(data["reason"], SIGN_IN_REQUIRED);
    assert_eq!(data["details"]["harness"], "grok");
    assert_eq!(data[AGENT_DATA], "no auth method id provided");

    // The same class in the other typers: a turn error or a peer's full disk with an agent's
    // string data is still typed, and an untyped one keeps the agent's data as it was.
    let mut full = RpcError::new(-32603, "No space left on device (os error 28)");
    full.data = Some(json!("write failed"));
    annotate_peer(&mut full, "box");
    let data = full.data.unwrap();
    assert_eq!(data["errorKind"], kind::DISK_FULL);
    assert_eq!(data[AGENT_DATA], "write failed");

    let mut full = RpcError::new(-32603, "No space left on device (os error 28)");
    full.data = Some(json!(["write failed"]));
    annotate(&mut full, None);
    assert_eq!(full.data.unwrap()["errorKind"], kind::DISK_FULL);

    let mut other = RpcError::new(-32602, "bad params");
    other.data = Some(json!("the agent's own"));
    annotate(&mut other, None);
    assert_eq!(other.data, Some(json!("the agent's own")));
}

/// The gateway's 401 for a Gemini or Grok call with no team or owner key says
/// `agent.sign_in_required`: a turn or start that fails on it is a sign-in, typed
/// `auth.signed_out`, and a start's refusal names the harness (hq#11225).
#[test]
fn the_gateways_sign_in_marker_is_a_sign_in() {
    for message in [
        "[API Error: 401 cmux: sign in required (agent.sign_in_required)]",
        "agent process closed (grok): 401 Unauthorized: cmux: sign in required (agent.sign_in_required)",
    ] {
        assert_eq!(auth_kind(message), Some(kind::AUTH_SIGNED_OUT), "{message}");
    }
    let mut e = RpcError::new(
        -32603,
        "Request failed: 401 cmux: sign in required (agent.sign_in_required)",
    );
    assert!(start_sign_in(&mut e, "gemini"));
    let data = e.data.unwrap();
    assert_eq!(data["reason"], SIGN_IN_REQUIRED);
    assert_eq!(data["errorKind"], kind::AUTH_SIGNED_OUT);
    assert_eq!(data["details"]["harness"], "gemini");
}

/// A Claude turn from a daemon whose macOS login ended: its sign-in failure is retyped, so the
/// chat says to restart acpmux instead of offering Sign in, which could not help (2026-12-03).
#[test]
fn an_ended_login_retypes_a_sign_in_failure() {
    let mut e = RpcError::internal("Not logged in · Please run /login");
    annotate(&mut e, None);
    assert_eq!(kind_of(&e), Some(kind::AUTH_SIGNED_OUT), "today's typing, before the check");
    login_session_ended(&mut e, 100024, Some(103876));
    assert_eq!(kind_of(&e), Some(kind::LOGIN_SESSION_ENDED));
    let data = e.data.as_ref().unwrap();
    assert_eq!(data["recovery"], login_session_ended_recovery());
    assert_eq!(
        data["details"],
        serde_json::json!({"daemonSession": 100024, "loginSession": 103876,
                           "agentMessage": "Not logged in · Please run /login"}),
        "the agent's words move to the details"
    );
    assert!(e.message.contains("macOS login that ended"), "{}", e.message);
    // The chat card reads the message's words: none of the sign-in ones may stay (failureCopy.ts).
    let m = e.message.to_lowercase();
    for word in
        ["not logged in", "/login", "sign in again", "signed in again", "oauth", "authenticat"]
    {
        assert!(!m.contains(word), "{word:?} in {}", e.message);
    }
    // A later annotation keeps it: a typed error is never typed again.
    annotate(&mut e, None);
    assert_eq!(kind_of(&e), Some(kind::LOGIN_SESSION_ENDED));
}

/// The turn's card text follows the retyped cause (`finish.rs`): only a retyped error says so.
#[test]
fn only_a_retyped_error_reads_as_an_ended_login() {
    let mut e = RpcError::internal("Failed to synchronize managed preferences");
    assert!(!is_login_session_ended(&e));
    annotate(&mut e, None);
    assert!(!is_login_session_ended(&e), "no other typing claims it");
    login_session_ended(&mut e, 100024, Some(103876));
    assert!(is_login_session_ended(&e));
    // The fix it names starts a new daemon in the login at the screen and ends no agent for good:
    // a restart from an ended login exits instead of exec'ing in place (`restart_leaves_login`).
    let recovery = login_session_ended_recovery();
    assert!(recovery.contains("daemon restart"), "{recovery}");
    assert!(!recovery.contains("--end-agents"), "{recovery}");
}

/// A start refused for a sign-in was typed `agent.sign_in_required`, which shows Sign in: the
/// retype drops it.
#[test]
fn an_ended_login_drops_a_starts_sign_in_reason() {
    let mut e = RpcError::internal("Not logged in · Please run /login");
    assert!(start_sign_in(&mut e, "claude"));
    assert_eq!(e.data.as_ref().unwrap()["reason"], SIGN_IN_REQUIRED);
    login_session_ended(&mut e, 100024, Some(103876));
    let data = e.data.as_ref().unwrap();
    assert!(data.get("reason").is_none(), "{data}");
    assert_eq!(data["errorKind"], kind::LOGIN_SESSION_ENDED);
}

/// The default home's daemon is the `acpmux` on PATH; a build with a home of its own names that
/// home and its own binary, quoted for a shell.
#[test]
fn the_shutdown_command_names_a_builds_own_home_and_binary() {
    let default = Path::new("/Users/me/.acpmux");
    let exe = Path::new("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/acpmux");
    assert_eq!(shutdown_command(default, default, Some(exe)), "acpmux daemon restart");
    assert_eq!(
        shutdown_command(Path::new("/Users/me/.acpmux/builds/nightly"), default, Some(exe)),
        "ACPMUX_HOME=/Users/me/.acpmux/builds/nightly \
         '/Applications/cmux NIGHTLY.app/Contents/Resources/bin/acpmux' daemon restart"
    );
    assert_eq!(
        shutdown_command(Path::new("/tmp/it's"), default, None),
        "acpmux daemon restart",
        "no binary to name: the plain command"
    );
    assert_eq!(shell_quote("/tmp/it's"), "'/tmp/it'\\''s'");
}

/// The agent's own error data stays beside the new kind.
#[test]
fn an_ended_login_keeps_the_agents_data() {
    let mut e = RpcError::internal("Not logged in").with_data(serde_json::json!("raw agent data"));
    login_session_ended(&mut e, 1, Some(2));
    let data = e.data.as_ref().unwrap();
    assert_eq!(data[AGENT_DATA], "raw agent data");
    assert_eq!(data["errorKind"], kind::LOGIN_SESSION_ENDED);
}

/// A Codex in-band failure kept the agent's `errorText` and code: the card showed its words and
/// no restart. A retyped cause replaces them; the streamed chunks are still matched by the
/// agent's own words.
#[test]
fn a_retyped_cause_leads_the_turns_card_fields() {
    let said = "Failed to synchronize managed preferences";
    let mut e = RpcError::internal(said);
    let mut fields = Map::new();
    fields.insert("errorText".into(), json!(said));
    fields.insert("errorCode".into(), json!(-32603));
    fields.insert("errorSource".into(), json!("codex"));
    fields.insert("errorChunkSeqs".into(), json!([7, 8]));
    let before = fields.clone();
    follow_retyped_cause(&e, &mut fields);
    assert_eq!(fields, before, "an error acpmux did not retype keeps the agent's fields");
    assert_eq!(agent_words(&e), said);
    login_session_ended(&mut e, 100024, Some(103876));
    assert_eq!(agent_words(&e), said, "the chunks are matched by what the agent streamed");
    follow_retyped_cause(&e, &mut fields);
    assert_eq!(fields["errorText"], json!(e.message));
    assert_eq!(fields["errorCode"], kind::LOGIN_SESSION_ENDED);
    assert_eq!(fields["errorSource"], "acpmux");
    assert_eq!(fields["errorChunkSeqs"], json!([7, 8]), "its streamed chunks stay hidden");
}

/// Each agent's own `session/new` refusal with no sign-in, as its ACP server answered it from a
/// scratch HOME (2026-12-14): Grok 2.0.15 and Antigravity 1.5.30 "Authentication required", Pi's
/// adapter (pi-acp 0.0.36) "Configure an API key or log in with an OAuth provider", Muse 1.4.28
/// "log in to Muse before opening a session". Each is the agent's own sign-in, which its login
/// clears: never a transient failure the probe retries (the picker's "Checking" with nothing to
/// press, the person's Nightly 2026-12-14), and the picker offers its Sign In.
#[test]
fn each_agents_signed_out_refusal_is_its_own_sign_in() {
    for (agent, message) in [
        ("grok", "Authentication required (code -32000)"),
        ("antigravity", "Authentication required (code -32000)"),
        (
            "pi",
            "Authentication required: Configure an API key or log in with an OAuth provider. \
             (code -32000)",
        ),
        ("muse", "log in to Muse before opening a session (code -32000)"),
        (
            "github-copilot",
            "Authentication required: GitHub Copilot is not signed in. Run `opencode auth login --provider github-copilot`.",
        ),
        (
            "github-copilot-cli",
            "Authentication required: GitHub Copilot CLI is not signed in. Run `copilot login`.",
        ),
    ] {
        assert!(probe_needs_person(message), "{agent} is retried as Checking: {message}");
        assert!(probe_wants_sign_in(message), "{agent} offers no Sign In: {message}");
    }
    assert!(probe_needs_person("Connect OpenRouter in Models"));
    assert!(!probe_wants_sign_in("Connect OpenRouter in Models"));
}

#[test]
fn gemini_no_browser_and_code_assist_refusals_stop_probe_retries() {
    let manual = "Manual authorization is required but the current session is non-interactive. Please run the Gemini CLI in an interactive terminal to log in, provide a GEMINI_API_KEY, or ensure Application Default Credentials are configured.";
    assert_eq!(auth_kind(manual), Some(kind::AUTH_SIGNED_OUT));
    assert!(probe_needs_person(manual));

    let user_code = "Failed to authenticate with user code.";
    assert_eq!(auth_kind(user_code), Some(kind::AUTH_SIGNED_OUT));
    assert!(probe_needs_person(user_code));

    let unsupported = "This client is no longer supported for Gemini Code Assist for individuals. To continue using Gemini, please migrate to the Antigravity suite of products: https://antigravity.google";
    assert!(probe_needs_person(unsupported));
    assert!(!probe_wants_sign_in(unsupported));
}

#[test]
fn uniichat_signed_out_needs_person_and_missing_executable_does_not_offer_sign_in() {
    let unii = "UniiChat: this computer is not signed in to uniichat.com. Run `unii login`.";
    assert!(probe_needs_person(unii));
    assert!(probe_wants_sign_in(unii));
    assert!(!probe_missing_executable(unii));

    for missing in [
        "Internal error: Could not start pi: executable not found",
        "pi is not installed or not on the daemon's PATH",
        "pi was not found (waited 2s in case an update was replacing it)",
        "spawn failed: No such file or directory (os error 2)",
    ] {
        assert!(probe_missing_executable(missing), "expected missing executable: {missing}");
        assert!(!probe_needs_person(missing), "must not classify as sign-in: {missing}");
        assert!(!probe_wants_sign_in(missing), "must not show Sign In button: {missing}");
    }

    assert!(!probe_missing_executable("HTTP 503: upstream unavailable, executable not found"));
}
