//! Grok Build 2.x (the unified, Cursor-backed CLI) signing in from cmux's own Sign In, which runs
//! `grok login --device-auth` on plain pipes. With no terminal, grok 2.0.15 skips its "Choose a
//! sign-in method" chooser, signs in with Cursor and prints one cursor.com link with no device code;
//! once approved it keeps the login in `~/.grok/auth.json` under `cursor::<id>` (read on this Mac,
//! 2026-12-14, key names only). cmux read neither: no x.ai link with a code meant no offer, so the
//! sign-in stood at "Getting a sign-in code" until it lapsed, and a finished login read as signed
//! out, while the same CLI in a terminal wants its chooser answered first. The person, 2026-12-14:
//! "we need to accept the permission in the cli or something before it fully works … the user
//! doesn't know that, so grok just keeps going and continuing in the gui".

use super::super::parse::{offer, page_hosts};
use super::super::*;

/// `grok login --device-auth` on pipes (grok 2.0.15, macOS; its challenge and uuid replaced).
const GROK_UNIFIED_PIPES: &str = "Open this URL in a browser to sign in:\n\n  https://cursor.com/api/auth/login?redirect_uri=%2FloginDeepControl%3Fchallenge%3DCHALLENGE%26uuid%3DUUID%26mode%3Dlogin%26redirectTarget%3Dcli%26surface%3Dgrok-build%26signInStarted%3D1&force_authkit=1\n\nWaiting for the sign-in to finish...\n";

const GROK_UNIFIED_LINK: &str = "https://cursor.com/api/auth/login?redirect_uri=%2FloginDeepControl%3Fchallenge%3DCHALLENGE%26uuid%3DUUID%26mode%3Dlogin%26redirectTarget%3Dcli%26surface%3Dgrok-build%26signInStarted%3D1&force_authkit=1";

#[test]
fn grok_unified_offers_its_cursor_link_with_no_code() {
    let got = offer(Agent::Grok, GROK_UNIFIED_PIPES).expect("grok 2.x's cursor.com link is its offer");
    assert_eq!(got.url, GROK_UNIFIED_LINK);
    assert_eq!(got.user_code, None);
    // Its page is closed on cursor.com, where it signs in.
    assert!(page_hosts(Agent::Grok, GROK_UNIFIED_LINK).iter().any(|h| h == "cursor.com"));
    // Only Grok's and Cursor's sign-ins offer a cursor.com link.
    assert_eq!(offer(Agent::Codex, GROK_UNIFIED_PIPES), None);
    assert_eq!(offer(Agent::Claude, GROK_UNIFIED_PIPES), None);
    // An x.ai link still needs its device code (grok 1.x's device flow).
    assert_eq!(offer(Agent::Grok, "Open https://accounts.x.ai/device to sign in.\n"), None);
}

#[test]
fn grok_unified_cursor_login_reads_signed_in() {
    let store = std::env::temp_dir().join(format!("grok-unified-store-{}", std::process::id()));
    std::fs::create_dir_all(&store).unwrap();
    for signed_out in [
        r#"{"cursor::fixture":{"refresh_token":""}}"#,
        r#"{"cursor::fixture":{"refresh_token":null}}"#,
        r#"{"cursor::":{"refresh_token":"r"}}"#,
        r#"{"cursorish::fixture":{"refresh_token":"r"}}"#,
    ] {
        std::fs::write(store.join("auth.json"), signed_out).unwrap();
        assert!(!signed_in_at(Agent::Grok, &store), "{signed_out}");
    }
    std::fs::write(store.join("auth.json"), r#"{"cursor::fixture":{"refresh_token":"r"}}"#).unwrap();
    assert!(signed_in_at(Agent::Grok, &store));
    let _ = std::fs::remove_dir_all(&store);
}

/// A stand-in grok 2.x: on pipes it prints its cursor.com link, then once `approve` exists writes
/// a `cursor::` login where `GROK_HOME` says and exits 0.
#[cfg(unix)]
fn grok_unified_stub(root: &Path, approve: &Path) -> PathBuf {
    let program = root.join("grok");
    crate::test_exec::write_executable(
        &program,
        format!(
            "#!/bin/sh\n[ \"$*\" = 'login --device-auth' ] || exit 9\n\
             printf '%s' '{shown}'\n\
             i=0; while [ ! -e {approve} ]; do i=$((i+1)); [ $i -gt 300 ] && exit 3; sleep 0.05; done\n\
             printf '{{\"cursor::fixture\":{{\"refresh_token\":\"r\"}}}}' > \"$GROK_HOME/auth.json\"\n",
            shown = GROK_UNIFIED_PIPES,
            approve = approve.display()
        ),
    );
    program
}

#[cfg(unix)]
#[tokio::test]
async fn grok_unified_sign_in_offers_its_link_and_finishes_signed_in() {
    let root = std::env::temp_dir().join(format!("grok-unified-e2e-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    let approve = root.join("approve");
    let m = Machine { root: root.clone(), home: root.clone() };
    let mut cli =
        Cli { program: grok_unified_stub(&root, &approve).display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), root.display().to_string());
    cli.env.insert("GROK_HOME".into(), root.join(".grok").display().to_string());
    let started = start_in(&m, &cli, Agent::Grok, None, None).await.expect("an offer, not a lapse");
    assert_eq!(started.url, GROK_UNIFIED_LINK);
    assert_eq!(started.user_code, None);
    std::fs::write(&approve, "").unwrap();
    let done = finish(&started.login_id, None, None).await.expect("finished");
    assert!(done.signed_in, "a cursor:: login is Grok's sign-in");
    let _ = std::fs::remove_dir_all(&root);
}
