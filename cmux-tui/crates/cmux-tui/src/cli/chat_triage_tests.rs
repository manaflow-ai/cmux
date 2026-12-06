use super::*;

fn w(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| (*s).to_owned()).collect()
}

#[test]
fn parses_snooze_presets_wake_and_own_session() {
    assert_eq!(
        parse_in(Verb::Snooze, &w(&["s-1", "--until", "tonight"]), None).unwrap(),
        Parsed::Run(Action::Snooze { session: "s-1".into(), until: "tonight".into() }),
    );
    assert_eq!(
        parse_in(Verb::Snooze, &w(&["--until=until-needed"]), Some("own-1".into())).unwrap(),
        Parsed::Run(Action::Snooze { session: "own-1".into(), until: "until-needed".into() }),
    );
    assert_eq!(
        parse_in(Verb::Snooze, &w(&["s-1"]), None).unwrap(),
        Parsed::Run(Action::Snooze { session: "s-1".into(), until: "1h".into() }),
    );
    assert_eq!(
        parse_in(Verb::Snooze, &w(&["s-1", "--wake"]), None).unwrap(),
        Parsed::Run(Action::Unsnooze { session: "s-1".into() }),
    );
    assert!(parse_in(Verb::Snooze, &w(&["s-1", "--wake", "--until", "1h"]), None).is_err());
}

#[test]
fn parses_settle_reopen_and_never_settle() {
    assert_eq!(
        parse_in(Verb::Settle, &w(&["s-1"]), None).unwrap(),
        Parsed::Run(Action::Settle { session: "s-1".into() }),
    );
    assert_eq!(
        parse_in(Verb::Settle, &w(&["s-1", "--never"]), None).unwrap(),
        Parsed::Run(Action::AutoSettle { session: "s-1".into(), never: true }),
    );
    assert_eq!(
        parse_in(Verb::Settle, &w(&["s-1", "--follow"]), None).unwrap(),
        Parsed::Run(Action::AutoSettle { session: "s-1".into(), never: false }),
    );
    assert_eq!(
        parse_in(Verb::Reopen, &w(&["s-1"]), None).unwrap(),
        Parsed::Run(Action::Reopen { session: "s-1".into() }),
    );
    assert_eq!(
        parse_in(Verb::NeverSettle, &w(&["s-1", "on"]), None).unwrap(),
        Parsed::Run(Action::AutoSettle { session: "s-1".into(), never: true }),
    );
    assert_eq!(
        parse_in(Verb::NeverSettle, &w(&["s-1", "off"]), None).unwrap(),
        Parsed::Run(Action::AutoSettle { session: "s-1".into(), never: false }),
    );
    assert_eq!(
        parse_in(Verb::Unsnooze, &w(&["@"]), Some("own-2".into())).unwrap(),
        Parsed::Run(Action::Unsnooze { session: "own-2".into() }),
    );
}

#[test]
fn maps_actions_to_acpmux_session_subcommands() {
    assert_eq!(
        acp_args(&Action::Snooze { session: "s-1".into(), until: "tomorrow".into() }),
        w(&["session", "snooze", "s-1", "--until", "tomorrow", "--json"]),
    );
    assert_eq!(
        acp_args(&Action::Unsnooze { session: "s-1".into() }),
        w(&["session", "unsnooze", "s-1", "--json"]),
    );
    assert_eq!(
        acp_args(&Action::Settle { session: "s-1".into() }),
        w(&["session", "settle", "s-1", "--json"]),
    );
    assert_eq!(
        acp_args(&Action::Reopen { session: "s-1".into() }),
        w(&["session", "unsettle", "s-1", "--json"]),
    );
    assert_eq!(
        acp_args(&Action::AutoSettle { session: "s-1".into(), never: true }),
        w(&["session", "auto-settle", "s-1", "never", "--json"]),
    );
}
