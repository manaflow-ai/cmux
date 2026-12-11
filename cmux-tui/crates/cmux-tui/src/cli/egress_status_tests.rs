use super::*;

#[test]
fn the_json_names_mode_source_and_unlisted() {
    let status = status_json(
        Mode::Enforce,
        &ModeSource::Bundle("com.cmuxterm.app.nightly".into()),
        &[("example.org".to_owned(), "cmux::site")],
    );
    assert_eq!(
        status,
        json!({
            "mode": "enforce",
            "source": "bundle",
            "env": null,
            "bundle_id": "com.cmuxterm.app.nightly",
            "unlisted": [{"host": "example.org", "site": "cmux::site"}],
        })
    );
    assert_eq!(
        human(&status),
        "egress: enforce (from the app bundle com.cmuxterm.app.nightly); 1 unlisted host(s) in this process"
    );
}

#[test]
fn the_env_and_default_sources_read_back() {
    let env = status_json(Mode::Log, &ModeSource::Env("log".into()), &[]);
    assert_eq!((env["source"].as_str(), env["env"].as_str()), (Some("env"), Some("log")));
    let default = status_json(Mode::Log, &ModeSource::Default(None), &[]);
    assert_eq!(default["source"], "default-log");
    assert_eq!(default["bundle_id"], Value::Null);
    assert_eq!(
        human(&default),
        "egress: log (from the release default); 0 unlisted host(s) in this process"
    );
}
