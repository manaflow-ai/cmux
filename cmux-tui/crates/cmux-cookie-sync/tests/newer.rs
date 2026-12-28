//! A sync never puts a source browser's older cookie over one the cmux
//! profile set later (the person signed in again in cmux after Chrome's copy).

use crate::common;

use cmux_cookie_sync::newer::{Candidate, held_newer};
use common::{MODERN, OLD, create, insert_at};

fn candidate(host: &str, name: &str, created: i64) -> Candidate {
    Candidate { host: host.to_owned(), name: name.to_owned(), path: "/".to_owned(), created }
}

const CHROME_SIGN_IN: i64 = 13_400_000_000_000_000;
const CMUX_SIGN_IN_LATER: i64 = CHROME_SIGN_IN + 3_600_000_000;

#[test]
fn a_cookie_cmux_set_later_is_held_and_an_older_or_equal_one_is_not() {
    let dir = tempfile::tempdir().unwrap();
    let target = dir.path().join("Cookies");
    let conn = create(&target, MODERN);
    // The person signed in again in cmux an hour after Chrome's copy.
    insert_at(&conn, "github.com", "user_session", b"v10cmux", "", CMUX_SIGN_IN_LATER);
    // Imported earlier from Chrome: it keeps Chrome's creation time.
    insert_at(&conn, ".github.com", "_octo", b"v10same", "", CHROME_SIGN_IN);
    // Older in cmux than Chrome's new value.
    insert_at(&conn, ".github.com", "logged_in", b"v10old", "", CHROME_SIGN_IN - 1);
    // A partitioned cookie of the same name is another cookie.
    insert_at(&conn, "example.com", "sid", b"v10part", "https://top.example", CMUX_SIGN_IN_LATER);
    drop(conn);

    let held = held_newer(
        &target,
        &[
            candidate("github.com", "user_session", CHROME_SIGN_IN),
            candidate(".github.com", "_octo", CHROME_SIGN_IN),
            candidate(".github.com", "logged_in", CHROME_SIGN_IN),
            candidate("example.com", "sid", CHROME_SIGN_IN),
            candidate("gitlab.com", "new", CHROME_SIGN_IN),
            // Host-only and domain cookies of one site are different cookies.
            candidate(".github.com", "user_session", CHROME_SIGN_IN),
        ],
    )
    .unwrap();
    assert_eq!(held, vec![true, false, false, false, false, false]);
}

#[test]
fn no_cmux_database_yet_holds_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let held = held_newer(&dir.path().join("Cookies"), &[candidate("github.com", "a", 1)]).unwrap();
    assert_eq!(held, vec![false]);
}

#[test]
fn an_old_schema_without_top_frame_site_key_still_compares() {
    let dir = tempfile::tempdir().unwrap();
    let target = dir.path().join("Cookies");
    let conn = create(&target, OLD);
    conn.execute(
        "INSERT INTO cookies(creation_utc, host_key, name, value, path, expires_utc, secure, httponly, last_access_utc) \
         VALUES(?1, 'github.com', 'user_session', '', '/', 0, 1, 1, ?1)",
        [CMUX_SIGN_IN_LATER],
    )
    .unwrap();
    drop(conn);
    let held =
        held_newer(&target, &[candidate("github.com", "user_session", CHROME_SIGN_IN)]).unwrap();
    assert_eq!(held, vec![true]);
}

#[test]
fn duplicate_candidates_and_over_256_hosts_fallback_are_exact() {
    let dir = tempfile::tempdir().unwrap();
    let target = dir.path().join("Cookies");
    let conn = create(&target, MODERN);
    conn.execute_batch("BEGIN").unwrap();
    for i in 0..300u32 {
        let host = format!("h{i}.example.com");
        insert_at(&conn, &host, "sid", b"v10", "", CHROME_SIGN_IN + i64::from(i));
    }
    conn.execute_batch("COMMIT").unwrap();
    drop(conn);

    // >256 distinct hosts exercises the non-IN fallback path, plus duplicate
    // candidates for the same key with different timestamps.
    let mut candidates: Vec<Candidate> = (0..300u32)
        .map(|i| candidate(&format!("h{i}.example.com"), "sid", CHROME_SIGN_IN + 100))
        .collect();
    candidates.push(candidate("h50.example.com", "sid", CHROME_SIGN_IN));
    candidates.push(candidate("h50.example.com", "sid", CHROME_SIGN_IN + 50));

    let held = held_newer(&target, &candidates).unwrap();
    let mut expected: Vec<bool> = (0..300u32).map(|i| i > 100).collect();
    expected.push(true); // h50 created at +50 > +0
    expected.push(false); // h50 created at +50 == +50
    assert_eq!(held, expected);
}
