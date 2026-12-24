use super::*;

fn ctype_for(env: &[(&str, &str)]) -> Option<&'static str> {
    default_ctype(|key| {
        env.iter().find(|(name, _)| *name == key).map(|(_, value)| OsString::from(value))
    })
}

#[test]
fn a_child_with_no_locale_gets_a_utf8_ctype() {
    assert!(ctype_for(&[]).is_some_and(|ctype| ctype.ends_with(".UTF-8")));
    let empty = [("LANG", ""), ("LC_ALL", ""), ("LC_CTYPE", "")];
    assert_eq!(ctype_for(&empty), ctype_for(&[]), "empty values name no locale");
}

#[test]
fn a_child_that_names_a_locale_keeps_it() {
    for env in [("LANG", "C"), ("LANG", "ko_KR.UTF-8"), ("LC_ALL", "C"), ("LC_CTYPE", "UTF-8")] {
        assert_eq!(ctype_for(&[env]), None, "{env:?}");
    }
}

/// The empty launch values hide any locale this test process runs in, so a
/// rule that read only the process's environment would fail here.
#[test]
fn the_launch_environment_wins_over_this_process() {
    let launch = |lang: &str| {
        [("LANG", lang), ("LC_ALL", ""), ("LC_CTYPE", "")]
            .map(|(key, value)| (key.to_string(), value.to_string()))
    };
    assert!(default_ctype_over_own_env(&launch("")).is_some());
    assert_eq!(default_ctype_over_own_env(&launch("ja_JP.UTF-8")), None);
}

#[test]
fn a_locale_this_process_names_reaches_the_child() {
    let inherited = |key: &str| (key == "LANG").then(|| OsString::from("C"));
    let ctype = |launch_langs: &[&str]| {
        let launch: Vec<_> =
            launch_langs.iter().map(|lang| ("LANG".to_string(), lang.to_string())).collect();
        default_ctype_over(&launch, inherited)
    };
    assert_eq!(ctype(&[]), None);
    assert!(ctype(&[""]).is_some(), "an empty launch value hides the inherited one");
    assert!(ctype(&["C", ""]).is_some(), "the last value of a repeated key wins");
    assert_eq!(default_ctype_over_own_env(&[]), default_ctype(|key| std::env::var_os(key)));
}
