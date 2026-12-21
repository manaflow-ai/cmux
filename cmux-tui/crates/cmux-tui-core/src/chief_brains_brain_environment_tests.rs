use super::*;

fn config() -> BrainsConfig {
    BrainsConfig {
        executable: PathBuf::new(),
        home: PathBuf::from("/tmp/chief-home"),
        app: AppValues::default(),
    }
}

/// A named Chief's brain (and the Chief acpmux it shares) starts from an empty environment:
/// the owner's build space must reach it, or a dev build's Chief talks to nightly's backend.
#[test]
fn a_named_chief_brain_keeps_the_owners_build_space() {
    let inherited = |key: &str| (key == "CMUX_BUILD_SPACE").then(|| "dev:my-tag".to_owned());
    let env = brain_environment(&config(), "c1", None, &inherited);
    assert_eq!(env.get("CMUX_BUILD_SPACE").map(String::as_str), Some("dev:my-tag"));
}

/// An owner refused a space (`unusable`): the brain keeps the refusal, never drops to nightly.
#[test]
fn an_unusable_build_space_reaches_the_brain_as_is() {
    let inherited = |key: &str| (key == "CMUX_BUILD_SPACE").then(|| "unusable".to_owned());
    let env = brain_environment(&config(), "c1", None, &inherited);
    assert_eq!(env.get("CMUX_BUILD_SPACE").map(String::as_str), Some("unusable"));
}

#[test]
fn a_nightly_owners_brain_gets_no_build_space() {
    let env = brain_environment(&config(), "c1", None, &|_| None);
    assert!(!env.contains_key("CMUX_BUILD_SPACE"));
}

#[test]
fn named_chief_review_uses_the_owner_choices_and_never_the_launchers_profile() {
    let model = "direct:morph-ultra/morph-kimik31";
    let inherited = |key: &str| key.starts_with("OPTCHAT_").then(|| "unrelated".to_owned());
    let absent = brain_environment(&config(), "c1", None, &inherited);
    assert!(!absent.contains_key("OPTCHAT_MEMORY_REVIEW"));
    assert!(!absent.contains_key("OPTCHAT_MEMORY_REVIEW_MODEL"));
    let config: BrainsConfig = serde_json::from_value(serde_json::json!({
        "home":"/h","executable":"/b","app":{
            "memory_review":"0","memory_review_model":model,"compactor_model":"unrelated"
        }
    }))
    .unwrap();
    let env = brain_environment(&config, "c1", None, &inherited);
    assert_eq!(env["OPTCHAT_MEMORY_REVIEW"], "0");
    assert_eq!(env["OPTCHAT_MEMORY_REVIEW_MODEL"], model);
    assert!(!env.contains_key("OPTCHAT_COMPACTOR_MODEL"));
}
