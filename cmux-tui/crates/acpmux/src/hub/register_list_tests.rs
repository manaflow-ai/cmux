use super::*;

#[test]
fn a_chat_whose_process_runs_answers() {
    let r = row("desktop-zoe", "s1", Some((42, Some(7))), true, None);
    assert_eq!(r["answers"], true);
    assert_eq!(r["pid"], 42);
    assert!(r["why"].is_null(), "{r}");
    assert!(r["lapses"].as_str().unwrap().contains("renew hook"), "{r}");
}

#[test]
fn a_chat_whose_process_exited_says_what_brings_it_back() {
    let r = row("desktop-zoe", "s1", Some((42, Some(7))), false, None);
    assert_eq!(r["answers"], false);
    let why = r["why"].as_str().unwrap();
    assert!(why.contains("acpmux register --install-hook"), "{why}");
    assert!(why.contains("`acpmux register desktop-zoe` again"), "{why}");
}

#[test]
fn a_recorded_reason_wins_and_no_token_never_answers() {
    let stale = "registration stale: Claude Code restarted (now process 42)";
    let r = row("d", "s1", Some((42, Some(7))), true, Some(stale));
    assert_eq!(r["answers"], false);
    assert_eq!(r["why"], stale);
    assert_eq!(row("d", "s1", None, true, None)["answers"], false);
}
