use serde_json::{Value, json};

use super::*;

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn parsed(words: &[&str]) -> Result<Invocation, UsageError> {
    let all = args(words);
    let rest = split(&all).expect("an auth command");
    parse(rest)
}

#[test]
fn token_takes_an_optional_team() {
    assert_eq!(parsed(&["auth", "token"]).unwrap(), Invocation::Token { team: None });
    let team = "team_aaaaaaaaaaaaaaaaaaaa";
    assert_eq!(
        parsed(&["auth", "token", "--team", team]).unwrap(),
        Invocation::Token { team: Some(team.to_owned()) }
    );
    assert_eq!(
        parsed(&["auth", "token", &format!("--team= {team} ")]).unwrap(),
        Invocation::Token { team: Some(team.to_owned()) }
    );
    // An empty team is the app's team, not an empty id.
    assert_eq!(parsed(&["auth", "token", "--team="]).unwrap(), Invocation::Token { team: None });
    assert!(split(&args(&["billing", "status"])).is_none());
}

#[test]
fn globals_stay_out_of_the_verb() {
    let all = args(&["auth", "token", "--json", "--team", "team_aaaaaaaaaaaaaaaaaaaa"]);
    let (global, command) = super::super::parse_globals(&all).expect("globals");
    assert_eq!(global.output, OutputMode::Json);
    assert_eq!(
        parse(split(&command).expect("auth")).unwrap(),
        Invocation::Token { team: Some("team_aaaaaaaaaaaaaaaaaaaa".to_owned()) }
    );
}

#[test]
fn help_and_bad_words_are_refused_or_answered() {
    assert_eq!(parsed(&["auth"]).unwrap(), Invocation::Help);
    assert_eq!(parsed(&["auth", "--help"]).unwrap(), Invocation::Help);
    assert_eq!(parsed(&["auth", "token", "-h"]).unwrap(), Invocation::Help);
    assert_eq!(parsed(&["auth", "help"]).unwrap(), Invocation::Help);
    assert!(parsed(&["auth", "login"]).unwrap_err().0.contains("login"));
    assert!(parsed(&["auth", "token", "extra"]).unwrap_err().0.contains("extra"));
    assert!(parsed(&["auth", "token", "--team"]).unwrap_err().0.contains("--team"));
    assert!(parsed(&["auth", "token", "--refresh"]).is_err());
}

#[test]
fn the_request_names_the_team_only_when_given() {
    assert_eq!(Value::Object(request(None)), json!({}));
    assert_eq!(Value::Object(request(Some("team_x"))), json!({ "team": "team_x" }));
}

#[test]
fn text_output_is_the_bare_token_for_command_substitution() {
    let answer = json!({
        "access_token": "eyJ.eyJ.sig",
        "token_type": "Bearer",
        "team": "team_aaaaaaaaaaaaaaaaaaaa",
        "expires_in": 540,
    });
    assert_eq!(token_line(&answer).as_deref(), Some("eyJ.eyJ.sig\n"));
    assert_eq!(token_line(&json!({})), None);
    assert_eq!(token_line(&json!({ "access_token": "" })), None);
    assert_eq!(token_line(&json!({ "access_token": "a b" })), None);
}

#[test]
fn refusals_exit_with_the_code_a_script_acts_on() {
    assert_eq!(exit_code(&json!({ "code": "not_signed_in" })), 3);
    assert_eq!(exit_code(&json!({ "code": "no_team" })), 3);
    assert_eq!(exit_code(&json!({ "code": "method_not_found" })), 5);
    assert_eq!(exit_code(&json!({ "code": "feature.disabled" })), 1);
    assert_eq!(exit_code(&json!({ "code": "forbidden" })), 1);
}

#[test]
fn usage_is_localized_and_names_the_export_form() {
    for locale in ["en_US.UTF-8", "ja_JP.UTF-8"] {
        let messages = &crate::localization::catalog_for_locale(locale).auth_token;
        assert!(messages.usage.contains("export CMUX_TOKEN=$(cmux auth token)"), "{locale}");
        assert!(messages.usage.contains("--team"), "{locale}");
        assert!(messages.usage.contains("--inference"), "{locale}");
        assert!(messages.usage.ends_with('\n'), "{locale}");
    }
}

/// `cmux login` and `cmux logout` are `vm sign-in` and `vm sign-out` (the app's Cloud verbs),
/// after the same global options; nothing else is rewritten.
#[test]
fn login_and_logout_are_the_apps_sign_in_verbs() {
    let alias = |words: &[&str]| account_alias(&args(words));
    assert_eq!(alias(&["login"]), Some(args(&["vm", "sign-in"])));
    assert_eq!(alias(&["--json", "logout"]), Some(args(&["--json", "vm", "sign-out"])));
    assert_eq!(
        alias(&["--socket", "/s", "login", "--json"]),
        Some(args(&["--socket", "/s", "vm", "sign-in", "--json"]))
    );
    assert_eq!(alias(&["cloud", "sign-in"]), None);
    assert_eq!(alias(&["vm", "sign-in"]), None);
    assert_eq!(alias(&["codex", "login"]), None);
    assert_eq!(alias(&["chat", "--", "login"]), None);
    assert_eq!(alias(&[]), None);
}

/// `whoami` names the user and team from `auth.token`, and never the token itself.
#[test]
fn whoami_names_the_user_and_team_never_the_token() {
    let answer = json!({"access_token": "tok-secret", "team": "team_1", "user": "user_1"});
    let found = identity(Some(&answer), None);
    assert_eq!(
        found,
        json!({"signed_in": true, "user": "user_1", "team": "team_1", "email": null})
    );
    assert!(!found.to_string().contains("tok-secret"));
    let line = identity_line(&found);
    assert!(line.contains("user_1") && line.contains("team_1"), "{line}");
    let no_team = identity(None, None);
    assert_eq!(no_team["team"], Value::Null);
    assert!(identity_line(&no_team).contains("no team"));
}

/// `whoami --json` carries the account email from the app's local `auth.status`, so launch tooling
/// can check which account a tagged dev build signed in as (`scripts/lib/mobile-attach.sh`).
/// The email is normalized; a signed-out or unreadable status leaves it null, and the human line
/// is unchanged.
#[test]
fn whoami_adds_the_signed_in_email_from_auth_status() {
    let token = json!({"access_token": "tok-secret", "team": "team_1", "user": "user_1"});
    let status = json!({"signed_in": true, "email": " Person@Example.com ", "user_id": "u"});
    let found = identity(Some(&token), Some(&status));
    assert_eq!(found["email"], json!("person@example.com"));
    assert_eq!(found["user"], json!("user_1"));
    assert!(!found.to_string().contains("tok-secret"));
    assert_eq!(identity_line(&found), identity_line(&identity(Some(&token), None)));
    let signed_out = json!({"signed_in": false, "email": "person@example.com"});
    assert_eq!(identity(Some(&token), Some(&signed_out))["email"], Value::Null);
    assert_eq!(
        identity(Some(&token), Some(&json!({"signed_in": true, "email": ""})))["email"],
        Value::Null
    );
    assert_eq!(identity(None, Some(&status))["email"], json!("person@example.com"));
}

/// `cmux login --help` names `login` before `vm sign-in`'s help (the Cloud and remote command
/// matrix); without a help flag there is no note.
#[test]
fn login_help_names_the_alias() {
    let words = |text: &str| text.split_whitespace().map(str::to_owned).collect::<Vec<_>>();
    let note = account_alias_help_note(&words("login --help")).expect("a note");
    assert!(note.contains("`cmux login`") && note.contains("`cmux vm sign-in`"), "{note}");
    let note = account_alias_help_note(&words("--json logout -h")).expect("a note");
    assert!(note.contains("`cmux logout`") && note.contains("sign-out"), "{note}");
    assert_eq!(account_alias_help_note(&words("login")), None);
    assert_eq!(account_alias_help_note(&words("whoami --help")), None);
}

#[test]
fn machine_routes_asks_for_the_machines_team_and_never_beside_a_team() {
    // Chat-move readback, run 46827880157: acpmux's Auto mode needs the team its Cloud machines are in.
    assert_eq!(
        parsed(&["auth", "token", "--machine-routes"]).unwrap(),
        Invocation::MachineRoutesToken
    );
    assert_eq!(
        parsed(&["auth", "token", "--machine-routes"]).unwrap().params(),
        Some(json!({ "purpose": "machine-routes" }))
    );
    let both =
        parsed(&["auth", "token", "--machine-routes", "--team", "team_aaaaaaaaaaaaaaaaaaaa"]);
    assert!(both.unwrap_err().0.contains("--team"));
}

#[test]
fn inference_token_uses_only_the_active_account_and_never_changes_plain_requests() {
    assert_eq!(
        parsed(&["auth", "token", "--inference"]).unwrap().params(),
        Some(json!({ "purpose": "inference" }))
    );
    assert_eq!(parsed(&["auth", "token"]).unwrap().params(), Some(json!({})));
    for args in [
        vec!["--inference", "--machine-routes"],
        vec!["--machine-routes", "--inference"],
        vec!["--team", "team_x", "--inference"],
        vec!["--inference", "--team=team_x"],
        vec!["--inference", "--team="],
        vec!["--team", "--inference"],
    ] {
        let words = [&["auth", "token"][..], args.as_slice()].concat();
        assert!(parsed(&words).is_err(), "{words:?}");
    }
}

#[test]
fn a_bridge_token_refresh_must_match_its_issuer() {
    let ask = parsed(&["auth", "token", "--expect-api-origin=https://owner.invalid"]).unwrap();
    let Invocation::ForIssuer(issuer) = ask else { panic!("missing issuer constraint") };
    assert!(matches_issuer(&json!({"api_origin":"https://owner.invalid/"}), &issuer));
    for wrong in
        ["", "http://owner.invalid", "https://owner.invalid.other", "https://owner.invalid/path"]
    {
        assert!(!matches_issuer(&json!({"api_origin":wrong}), &issuer));
    }
    assert!(!matches_issuer(&json!({"access_token":"fixture"}), &issuer));
    assert!(parsed(&["auth", "token", "--expect-api-origin="]).is_err());
    let pin = "--expect-api-origin=https://owner.invalid";
    for args in [
        vec!["--team=other", pin],
        vec!["--machine-routes", pin],
        vec![pin, "--inference", "--team="],
        vec!["--inference", pin, "--machine-routes"],
        vec!["--inference", pin, pin],
        vec!["--expect-api-origin=", "--inference"],
    ] {
        let words = [&["auth", "token"][..], args.as_slice()].concat();
        assert!(parsed(&words).is_err(), "{words:?}");
    }
}
