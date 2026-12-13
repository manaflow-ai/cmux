use super::HereDeviceKind;

#[test]
fn a_newer_clients_device_kind_reads_as_other() {
    let kind: HereDeviceKind = serde_json::from_str(r#""watch""#).unwrap();
    assert_eq!(kind, HereDeviceKind::Other);
    let kind: HereDeviceKind = serde_json::from_str(r#""phone""#).unwrap();
    assert_eq!(kind, HereDeviceKind::Phone);
}
