use super::*;

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

#[test]
fn via_reads_handoff_app_and_nothing() {
    assert_eq!(via_of(&words(&[])).unwrap(), Via::Default);
    assert_eq!(via_of(&words(&["--dry-run", "--via", "handoff"])).unwrap(), Via::Handoff);
    assert_eq!(via_of(&words(&["--via", "APP"])).unwrap(), Via::App);
    assert!(via_of(&words(&["--via", "fuse"])).is_err());
}

#[test]
fn cloud_and_here_take_the_handoff_when_asked() {
    assert_eq!(place("cloud", None, false, Via::Handoff, || false), Some("cloud"));
    assert_eq!(place("here", None, false, Via::Handoff, || false), Some("local"));
    assert_eq!(place("local", None, false, Via::Default, || true), Some("local"));
}

#[test]
fn the_default_stays_the_app_move_while_the_setting_is_off() {
    assert_eq!(place("cloud", None, false, Via::Default, || false), None);
    assert_eq!(place("cloud", None, false, Via::App, || true), None);
}

#[test]
fn other_moves_never_take_the_handoff() {
    assert_eq!(place("build-box", None, false, Via::Handoff, || true), None);
    assert_eq!(place("auto", None, false, Via::Handoff, || true), None);
    assert_eq!(place("here", Some("peer"), false, Via::Handoff, || true), None);
    assert_eq!(place("here", None, true, Via::Handoff, || true), None);
}

#[test]
fn the_setting_is_not_read_when_via_decides() {
    assert_eq!(place("cloud", None, false, Via::App, || panic!("read")), None);
    assert_eq!(place("cloud", None, false, Via::Handoff, || panic!("read")), Some("cloud"));
}

#[test]
fn env_override_reads_on_off_and_ignores_noise() {
    assert_eq!(env_on(Some("1")), Some(true));
    assert_eq!(env_on(Some("off")), Some(false));
    assert_eq!(env_on(Some("maybe")), None);
    assert_eq!(env_on(None), None);
}

#[test]
fn acpmux_only_options_are_refused_with_the_way_out() {
    assert!(refuses_option("--after-turn").unwrap().contains("--via app"));
    assert_eq!(refuses_option("--dry-run"), None);
    assert_eq!(refuses_option("--via"), None);
}
