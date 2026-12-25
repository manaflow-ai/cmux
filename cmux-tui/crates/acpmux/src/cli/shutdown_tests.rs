use super::*;

fn argv(words: &[&str]) -> Vec<String> {
    words.iter().map(|w| (*w).to_owned()).collect()
}

#[test]
fn a_bare_stop_names_its_session_and_nearest_parents() {
    let parents = [
        argv(&["/bin/sh", "-c", "acpmux daemon restart"]),
        argv(&["/usr/bin/python3", "/Users/x/deploy/tools/nightly-update", "--once"]),
        argv(&["/sbin/launchd"]),
        argv(&["/never/shown"]),
    ];
    assert_eq!(
        caller(Some("coord".into()), &parents).as_deref(),
        Some("session coord < sh acpmux daemon restart < python3 nightly-update < launchd")
    );
}

#[test]
fn nothing_readable_names_no_caller() {
    assert_eq!(caller(None, &[]), None);
    assert_eq!(caller(Some("  ".into()), &[argv(&[""])]), None);
}

#[test]
fn the_reason_fits_the_daemons_cap() {
    let long = "x".repeat(500);
    let parents = vec![argv(&[&long, &long, &long]); 3];
    let by = caller(Some(long.clone()), &parents).unwrap();
    assert!(format!("cli: daemon restart (by {by})").chars().count() <= 160);
}
