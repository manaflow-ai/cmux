use super::*;

#[test]
fn the_job_loads_only_in_the_aqua_session_and_escapes_its_values() {
    let p = job_plist(
        "com.cmux.acpmux.daemon.x",
        &["/Apps/a&b/acpmux".into(), "daemon".into(), "run".into()],
        &[("ACPMUX_HOME".into(), "/h/<x>".into())],
        Path::new("/h/daemon.log"),
    );
    assert!(p.contains("<key>LimitLoadToSessionType</key><string>Aqua</string>"));
    assert!(p.contains(
        "<string>/Apps/a&amp;b/acpmux</string><string>daemon</string><string>run</string>"
    ));
    assert!(p.contains("<key>ACPMUX_HOME</key><string>/h/&lt;x&gt;</string>"));
    assert!(p.contains("<key>KeepAlive</key><false/>"));
}

/// `launchctl print gui/501` as macOS 26 prints it (trimmed): the session id is the `asid` in
/// the `security context` block.
const DOMAIN_PRINT: &str = "gui/501 = {
	type = login
	handle = 103876
	active count = 469
	creator = loginwindow[3577]
	session = Aqua
	security context = {
		uid = 501
		asid = 103876
	}

	bringup time = 93 ms
	services = {
		   96455      - 	application.com.example.app
	}
}
";

#[test]
fn the_login_at_the_screen_is_the_asid_of_the_domains_security_context() {
    assert_eq!(domain_session_id(DOMAIN_PRINT), Some(103876));
}

#[test]
fn an_asid_outside_the_security_context_or_none_reads_as_unknown() {
    let outside =
        "gui/501 = {\n\tasid = 1\n\tsecurity context = {\n\t\tuid = 501\n\t}\n\tasid = 2\n}\n";
    assert_eq!(domain_session_id(outside), None, "only the security context's asid counts");
    assert_eq!(domain_session_id(""), None);
    assert_eq!(domain_session_id("security context = {\n\tasid = x\n}\n"), None);
}

#[test]
fn a_daemon_outlived_its_login_only_when_both_sessions_read_and_differ() {
    assert_eq!(
        ended_verdict(Some(100024), Some(103876)),
        Some(Ended { daemon: 100024, login: 103876 }),
        "the 2026-12-03 daemon: started before a WindowServer crash, still running after"
    );
    assert_eq!(ended_verdict(Some(103876), Some(103876)), None);
    assert_eq!(ended_verdict(None, Some(103876)), None, "its own session did not read");
    assert_eq!(ended_verdict(Some(100024), None), None, "no GUI login at the screen");
    assert_eq!(ended_verdict(None, None), None);
}

#[test]
fn an_ended_session_also_shows_as_codexs_preferences_error_and_the_keychain_refusal() {
    assert!(says_session_lost(
        "codex app-server refused model/list: failed to load configuration: Failed to synchronize managed preferences"
    ));
    assert!(says_session_lost("SecKeychainSearchCopyNext: errSecInteractionNotAllowed"));
    assert!(says_session_lost("security: User interaction is not allowed."));
    assert!(
        !says_session_lost("Not logged in · Please run /login"),
        "a sign-in failure is typed elsewhere"
    );
    assert!(!says_session_lost("HTTP 503: overloaded"));
}

/// The live check answers the same within its reuse window, and leaves that answer for
/// `daemon status` to read without asking launchd itself.
#[test]
fn the_live_check_is_reused_and_left_for_status() {
    let first = ended();
    assert_eq!(ended(), first);
    assert_eq!(last_ended(), Some(first));
}
