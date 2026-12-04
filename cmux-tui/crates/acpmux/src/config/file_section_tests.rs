use super::*;
use crate::config::{Config, MachineWakeConfig, SessionResourceConfig};

#[cfg(unix)]
fn write_private(path: &Path, bytes: &[u8]) {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::write(path, bytes).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
}

#[cfg(unix)]
#[test]
fn a_section_read_alone_is_the_one_a_whole_load_gives() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("config.json");
    let mut cfg = Config::default();
    cfg.set_session_resource("session.cpu_class", "background").unwrap();
    cfg.machine_wake = Some(MachineWakeConfig {
        enabled: true,
        base_url: "https://wake.example".into(),
        token: None,
    });
    write_private(&path, &serde_json::to_vec(&cfg).unwrap());
    let whole = Config::load_from(&path).unwrap();

    let session: SessionResourceConfig = Config::section_at(&path, "session").unwrap();
    assert_eq!(session, whole.session);
    assert_eq!(session.cpu_class, Some(crate::cpu_class::CpuClass::Background));
    let wake: Option<MachineWakeConfig> = Config::section_at(&path, "machineWake").unwrap();
    assert_eq!(wake, whole.machine_wake);
}

#[cfg(unix)]
#[test]
fn a_missing_file_or_key_is_the_default_and_a_broken_one_is_none() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("config.json");
    let missing = Config::section_at::<SessionResourceConfig>(&path, "session");
    assert_eq!(missing, Some(Default::default()));

    write_private(&path, br#"{"defaults": {}}"#);
    assert_eq!(Config::section_at::<Option<MachineWakeConfig>>(&path, "machineWake"), Some(None));

    write_private(&path, br#"{"machineWake": {"enabled": "yes"}}"#);
    assert_eq!(Config::section_at::<Option<MachineWakeConfig>>(&path, "machineWake"), None);

    write_private(&path, b"{not json");
    assert_eq!(Config::section_at::<SessionResourceConfig>(&path, "session"), None);
}
