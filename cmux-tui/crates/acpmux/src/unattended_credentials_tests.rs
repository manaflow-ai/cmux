use super::*;

fn env(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
}

#[test]
fn no_aws_pick_gets_no_credential_process_even_with_a_relocated_config() {
    let out = guarded_with(&env(&[("AWS_CONFIG_FILE", "/x"), ("AWS_PROFILE", " ")]), |_| None);
    for (key, value) in GUARD {
        assert_eq!(out.get(*key).map(String::as_str), Some(*value), "{key}");
    }
}

#[test]
fn an_aws_pick_in_the_profile_or_the_machine_keeps_the_chain() {
    let profile = env(&[("AWS_PROFILE", "bedrock")]);
    let mut expected_profile = profile.clone();
    for (key, value) in NO_BROWSER_GUARD {
        expected_profile.insert((*key).to_owned(), (*value).to_owned());
    }
    assert_eq!(guarded_with(&profile, |_| None), expected_profile);
    let machine = |k: &str| (k == "CLAUDE_CODE_USE_BEDROCK").then(|| "1".to_owned());
    let expected_machine = env(NO_BROWSER_GUARD);
    assert_eq!(guarded_with(&env(&[]), machine), expected_machine);
}

#[test]
fn unattended_runs_always_suppress_browser_launch() {
    let out = guarded_with(
        &env(&[("AWS_PROFILE", "bedrock"), ("NO_BROWSER", ""), ("NO_OPEN_BROWSER", "0")]),
        |_| None,
    );
    for (key, value) in NO_BROWSER_GUARD {
        assert_eq!(out.get(*key).map(String::as_str), Some(*value), "{key}");
    }
    assert_eq!(out.get("AWS_PROFILE").map(String::as_str), Some("bedrock"));
    assert!(!out.contains_key("AWS_CONFIG_FILE"));
}
