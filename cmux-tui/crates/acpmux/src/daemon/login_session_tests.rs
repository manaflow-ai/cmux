use super::*;

#[test]
fn the_job_loads_only_in_the_aqua_session_and_escapes_its_values() {
    let p = job_plist(
        "com.cmux.acpmux.daemon.x",
        &["/Apps/a&b/acpmux".into(), "daemon".into(), "run".into()],
        &[("ACPMUX_HOME".into(), "/h/<x>".into())],
        Path::new("/h/daemon.log"),
        AQUA,
    );
    assert!(p.contains("<key>LimitLoadToSessionType</key><string>Aqua</string>"));
    assert!(p.contains(
        "<string>/Apps/a&amp;b/acpmux</string><string>daemon</string><string>run</string>"
    ));
    assert!(p.contains("<key>ACPMUX_HOME</key><string>/h/&lt;x&gt;</string>"));
    assert!(p.contains("<key>KeepAlive</key><false/>"));
}

/// A Mac with no GUI login: the job goes to `user/<uid>`, which takes only a Background job, so
/// the daemon has launchd's bootstrap port instead of the ssh login's that started it.
#[test]
fn with_no_gui_login_the_job_loads_in_the_background_session() {
    let p = job_plist(
        "com.cmux.acpmux.daemon.x",
        &["/a/acpmux".into(), "daemon".into(), "run".into()],
        &[],
        Path::new("/h/daemon.log"),
        BACKGROUND,
    );
    assert!(p.contains("<key>LimitLoadToSessionType</key><string>Background</string>"), "{p}");
    assert!(!p.contains("Aqua"), "{p}");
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
    let unparsed = DOMAIN_PRINT.replace("asid = 103876", "asid = x");
    assert_eq!(domain_session_id(&unparsed), None, "an asid that is not a number");
}

/// Only the domain's own block, closed, with one asid: launchd output this does not expect
/// reads as unknown, never as another session.
#[test]
fn a_nested_cut_off_or_doubled_context_reads_as_unknown() {
    let nested =
        "gui/501 = {\n\tendpoints = {\n\t\tsecurity context = {\n\t\t\tasid = 7\n\t\t}\n\t}\n}\n";
    assert_eq!(domain_session_id(nested), None, "a block one level deeper is not the domain's");
    let cut = DOMAIN_PRINT.split("\t}\n").next().unwrap_or_default();
    assert!(cut.contains("asid = 103876"));
    assert_eq!(domain_session_id(cut), None, "a block that never closes");
    let doubled =
        DOMAIN_PRINT.replace("\t\tasid = 103876\n", "\t\tasid = 103876\n\t\tasid = 100024\n");
    assert_eq!(domain_session_id(&doubled), None, "two asids");
    let deeper = DOMAIN_PRINT.replace("\t\tuid = 501\n", "\t\tinner = {\n\t\t\tasid = 9\n\t\t}\n");
    assert_eq!(
        domain_session_id(&deeper),
        Some(103876),
        "an asid in a nested block is not counted"
    );
}

#[test]
fn a_daemon_outlived_its_login_only_when_both_sessions_read_and_differ() {
    assert_eq!(
        ended_verdict(Some(100024), Some(103876), false),
        Some(Ended { daemon: 100024, login: Some(103876) }),
        "the 2026-12-03 daemon: started before a WindowServer crash, still running after"
    );
    assert_eq!(ended_verdict(Some(103876), Some(103876), false), None);
    assert_eq!(ended_verdict(None, Some(103876), false), None, "its own session did not read");
    assert_eq!(ended_verdict(Some(100024), None, false), None, "no GUI login at the screen");
    assert_eq!(ended_verdict(None, None, false), None);
}

/// Inside the ended login launchd does not answer (`launchctl print gui/501`: "141: Reentrancy
/// avoided", 2026-12-04), so the login at the screen does not read there. A session whose
/// window server session is gone has ended all the same; the window server alone, with no
/// session of its own read, proves nothing, and a login that read wins over it.
#[test]
fn a_gone_window_server_session_proves_the_login_ended_when_launchd_does_not_answer() {
    assert_eq!(
        ended_verdict(Some(100024), None, true),
        Some(Ended { daemon: 100024, login: None }),
        "the 2026-12-04 daemon in session 100024"
    );
    assert_eq!(ended_verdict(None, None, true), None, "its own session did not read");
    assert_eq!(ended_verdict(Some(103876), Some(103876), true), None, "the login read: current");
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

/// One check is kept for 30 s: a burst of failing turns asks launchd once. Then it is read again.
#[test]
fn a_check_is_reused_for_its_window_then_read_again() {
    let _serial = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    forget_checked();
    let t0 = std::time::Instant::now();
    let reads = std::cell::Cell::new(0);
    let read = |ids: (Option<u32>, Option<u32>, bool)| {
        let reads = &reads;
        move || {
            reads.set(reads.get() + 1);
            ids
        }
    };
    let ended = Some(Ended { daemon: 100024, login: Some(103876) });
    assert_eq!(ended_with(t0, 1, read((Some(100024), Some(103876), false))), ended);
    let within = t0 + std::time::Duration::from_secs(29);
    assert_eq!(ended_with(within, 2, read((Some(1), Some(1), false))), ended, "reused");
    assert_eq!(reads.get(), 1);
    assert_eq!(last_checked().map(|c| (c.at_ms, c.ended)), Some((1, ended)));
    let after = t0 + std::time::Duration::from_secs(31);
    assert_eq!(ended_with(after, 3, read((Some(1), Some(1), false))), None, "read again");
    assert_eq!(reads.get(), 2);
    assert_eq!(last_checked().map(|c| (c.at_ms, c.ended)), Some((3, None)));
    forget_checked();
}

/// An answer that could not read both sessions is never kept: status would show it as a
/// current login, and the next failing turn would not look again. One the window server proved
/// is kept, with no login id.
#[test]
fn an_unread_session_is_not_kept() {
    let _serial = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    forget_checked();
    let t0 = std::time::Instant::now();
    assert_eq!(ended_with(t0, 1, || (Some(100024), None, false)), None);
    assert_eq!(ended_with(t0, 1, || (None, Some(103876), false)), None);
    assert_eq!(last_checked(), None);
    let ended = ended_with(t0, 2, || (Some(100024), Some(103876), false));
    let both = Some(Ended { daemon: 100024, login: Some(103876) });
    assert_eq!(ended, both, "the next turn looks again");
    forget_checked();
    let gone = Some(Ended { daemon: 100024, login: None });
    assert_eq!(ended_with(t0, 3, || (Some(100024), None, true)), gone);
    assert_eq!(last_checked().map(|c| (c.at_ms, c.ended)), Some((3, gone)), "kept");
    forget_checked();
}

/// The kept answer is process-wide: tests that touch it run one at a time.
static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// The check keeps both session ids, also for a daemon in the login at the screen: adoption
/// reads them from the same kept answer (`hub/login_hosts.rs`), not from a second `launchctl`.
#[test]
fn a_check_keeps_both_session_ids() {
    let _serial = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    forget_checked();
    let t0 = std::time::Instant::now();
    let ids = |c: Checked| (c.daemon, c.login, c.ended);
    let current = Some((103876, Some(103876), None));
    assert_eq!(checked_with(t0, 1, || (Some(103876), Some(103876), false)).map(ids), current);
    assert_eq!(checked_with(t0, 2, || (Some(1), Some(2), false)).map(ids), current, "reused");
    forget_checked();
}
