use super::*;

/// A Cloud machine's os-release names its system and version, as Ubuntu writes it.
#[test]
fn os_release_reads_the_pretty_name_else_name_and_version() {
    let ubuntu = "NAME=\"Ubuntu\"\nVERSION_ID=\"24.04\"\nPRETTY_NAME=\"Ubuntu 24.04.4 LTS\"\n";
    assert_eq!(os_release_name(ubuntu).as_deref(), Some("Ubuntu 24.04.4 LTS"));
    assert_eq!(os_release_name("NAME=Debian\nVERSION_ID='12'\n").as_deref(), Some("Debian 12"));
    assert_eq!(os_release_name("NAME=Arch\n").as_deref(), Some("Arch"));
    assert_eq!(os_release_name("PRETTY_NAME=\"\"\n"), None);
}

/// The CPU model as a person says it: no trademark marks, core counts or clock suffix.
#[test]
fn cpuinfo_names_the_model_without_the_noise() {
    let epyc = "processor\t: 0\nvendor_id\t: AuthenticAMD\nmodel name\t: AMD EPYC 7B13 64-Core Processor\n";
    assert_eq!(cpuinfo_model(epyc).as_deref(), Some("AMD EPYC 7B13"));
    let xeon = "model name\t: Intel(R) Xeon(R) CPU @ 2.20GHz\n";
    assert_eq!(cpuinfo_model(xeon).as_deref(), Some("Intel Xeon"));
    let arm = "processor\t: 0\nBogoMIPS\t: 50.00\nModel\t\t: Raspberry Pi 5 Model B Rev 1.0\n";
    assert_eq!(cpuinfo_model(arm).as_deref(), Some("Raspberry Pi 5 Model B Rev 1.0"));
    assert_eq!(cpuinfo_model("processor\t: 0\n"), None);
}

/// A move's record names a Cloud machine "Cloud" and a device by its name, and reads back.
#[test]
fn a_device_reads_back_from_its_record_and_names_itself() {
    let mac = Device {
        name: "Leo's MacBook Pro".into(),
        place: DEVICE.into(),
        os: Some("macOS 26.1".into()),
        arch: "aarch64".into(),
        tools: vec!["git".into(), "swift".into()],
    };
    let value = serde_json::to_value(&mac).unwrap();
    assert_eq!(Device::of(&value), Some(mac.clone()));
    assert_eq!(mac.label(), "Leo's MacBook Pro");
    let cloud = Device { place: CLOUD.into(), name: "cmux-vm-7".into(), ..mac };
    assert_eq!(cloud.label(), "Cloud");
    assert!(Device::of(&serde_json::json!({"sessionId": "x"})).is_none());
    let here = Device::here();
    assert!(!here.name.is_empty() && !here.arch.is_empty(), "{here:?}");
}
