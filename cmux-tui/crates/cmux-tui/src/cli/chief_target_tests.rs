use super::*;
use serde_json::Value;

#[test]
fn every_vector_picks_the_daemon_the_rule_names() {
    let vectors: Value =
        serde_json::from_str(include_str!("../../../../../schemas/chief-cmux-target/vectors.json"))
            .unwrap();
    let env = vectors["case_environment"].as_object().unwrap();
    for case in vectors["cases"].as_array().unwrap() {
        let exists: Vec<&str> =
            case["sockets"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
        let got = daemon_socket(
            |key| env.get(key).and_then(Value::as_str).map(str::to_owned),
            |path| exists.iter().any(|name| path == Path::new(name)),
        );
        assert_eq!(
            got.as_ref().map(|(path, _)| path.as_path()),
            case["expect"]["daemon"].as_str().map(Path::new),
            "{}",
            case["name"]
        );
    }
}

#[test]
fn outside_a_chief_env_the_usual_resolution_applies() {
    let env = |key: &str| (key == APP_DAEMON_KEY).then(|| "/x/app-daemon.sock".to_owned());
    assert_eq!(daemon_socket(env, |_| true), None);
}

#[cfg(unix)]
#[test]
fn restored_links_only_fall_back_to_their_own_owner() {
    let root = Path::new("/test/isolated-a");
    let app = root.join("state/app-daemon.sock");
    let control = root.join("state/app.sock");
    let env = |key: &str| match key {
        OWNER_KEY => Some(root.join("optchat/owner.sock").display().to_string()),
        APP_CONTROL_KEY => Some(control.display().to_string()),
        APP_DAEMON_KEY => Some(app.display().to_string()),
        "CMUX_CHIEF_HOME" => Some(root.display().to_string()),
        _ => None,
    };
    assert_eq!(daemon_socket(env, |_| true), Some((app.clone(), false)));
    let owner = root.join("optchat/owner.sock");
    assert_eq!(daemon_socket(env, |path| path != control), Some((owner.clone(), true)));
    assert_eq!(daemon_socket(env, |path| path != app), Some((owner.clone(), true)));
    assert_eq!(daemon_socket(env, |_| false), Some((owner, true)));
    let empty = |key: &str| if key == OWNER_KEY { Some(String::new()) } else { env(key) };
    assert_eq!(daemon_socket(empty, |_| true), None);
    let explicit =
        |key: &str| if key == OWNER_KEY { Some("/run/own.sock".to_owned()) } else { env(key) };
    assert_eq!(daemon_socket(explicit, |_| false), Some((PathBuf::from("/run/own.sock"), false)));
}
