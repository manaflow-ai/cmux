use super::*;

#[test]
fn the_carrier_setting_reads_like_the_mac_daemon() {
    assert!(!carrier_on(None), "absent is off");
    assert!(!carrier_on(Some("off")));
    assert!(!carrier_on(Some("bogus")), "unknown is off");
    assert!(carrier_on(Some("on")));
    assert!(carrier_on(Some(" direct-only ")));
    assert!(carrier_on(Some("direct_only")));
    assert!(!carrier_on_in_config("{}"));
    assert!(!carrier_on_in_config("not json"));
    assert!(!carrier_on_in_config(r#"{"transport": {"tailnetCarrier": "off"}}"#));
    assert!(carrier_on_in_config(
        "{\n  // chosen in Settings\n  \"transport\": {\"tailnetCarrier\": \"on\",},\n}"
    ));
}

#[test]
fn the_settings_file_is_where_the_mac_app_keeps_it() {
    use std::ffi::OsString;
    let env = |pairs: &'static [(&'static str, &'static str)]| {
        move |name: &str| pairs.iter().find(|(key, _)| *key == name).map(|(_, value)| OsString::from(value))
    };
    assert_eq!(
        next_config_path(env(&[("CMUX_NEXT_CONFIG_FILE", "~/x.json"), ("HOME", "/h")])),
        std::path::PathBuf::from("/h/x.json")
    );
    let dir = if cfg!(target_os = "macos") { "cmux-next" } else { "cmux" };
    assert_eq!(
        next_config_path(env(&[("HOME", "/h")])),
        std::path::PathBuf::from(format!("/h/.config/{dir}/cmux-next.json"))
    );
}
