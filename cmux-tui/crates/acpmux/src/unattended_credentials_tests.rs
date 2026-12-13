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
    assert_eq!(guarded_with(&profile, |_| None), profile);
    let machine = |k: &str| (k == "CLAUDE_CODE_USE_BEDROCK").then(|| "1".to_owned());
    assert_eq!(guarded_with(&env(&[]), machine), env(&[]));
}
