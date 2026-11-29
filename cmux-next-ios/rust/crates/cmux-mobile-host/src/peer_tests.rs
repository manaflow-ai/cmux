use super::*;

#[test]
fn kinds_parse_and_default_to_phone() {
    assert_eq!(PeerKind::parse(""), Some(PeerKind::Phone));
    assert_eq!(PeerKind::parse("mac"), Some(PeerKind::Mac));
    assert_eq!(PeerKind::parse("linux"), Some(PeerKind::Linux));
    assert_eq!(PeerKind::parse("Mac"), None);
    assert_eq!(PeerKind::parse("server"), None);
    assert_eq!(PeerKind::default(), PeerKind::Phone);
}

#[test]
fn a_machine_opens_only_what_it_was_granted() {
    // Paired with nothing granted: it may say hello and ask what it may do, nothing more.
    assert!(allows(&[], "machine").is_ok());
    assert!(allows(&[], "version").is_ok());
    assert_eq!(allows(&[], "file"), Err("not_granted"));
    assert_eq!(allows(&[], "file-preview"), Err("not_granted"));
    assert_eq!(allows(&[], "needs-you"), Err("not_granted"));
    assert_eq!(allows(&[], "appearance"), Err("not_granted"));
    assert_eq!(allows(&[], "appearance-wallpaper"), Err("not_granted"));
    let view = [Grant::View];
    assert!(allows(&view, "file-preview").is_ok());
    assert_eq!(allows(&view, "daemon"), Err("not_granted"));
    assert_eq!(allows(&view, "acpmux"), Err("not_granted"));
    let control = [Grant::View, Grant::Control];
    assert!(allows(&control, "daemon").is_ok());
    assert!(allows(&control, "surface").is_ok());
    // Phone-only lanes and unknown names are never offered to machines.
    assert_eq!(allows(&[Grant::View, Grant::Control], "cloud-acpmux"), Err("not_offered"));
    assert_eq!(allows(&[Grant::View, Grant::Control], "cloud-directory"), Err("not_offered"));
    assert_eq!(allows(&[Grant::View, Grant::Control], "auth2"), Err("not_offered"));
    // A person's site data goes to their own phone only, never a machine or a Cloud VM
    // (hq RFD 0125 D7.6), whatever it was granted.
    assert_eq!(allows(&[Grant::View, Grant::Control, Grant::Run], "site-data"), Err("not_offered"));
}

#[test]
fn grants_read_from_the_apps_devices_line() {
    let grants: Vec<Grant> = serde_json::from_str(r#"["view","control","install"]"#).unwrap();
    assert_eq!(grants, vec![Grant::View, Grant::Control, Grant::Install]);
    assert!(serde_json::from_str::<Vec<Grant>>(r#"["shell"]"#).is_err());
    #[derive(Deserialize)]
    struct Record {
        #[serde(deserialize_with = "known_grants")]
        grants: Vec<Grant>,
    }
    let record: Record = serde_json::from_str(r#"{"grants":["view","screen","run"]}"#).unwrap();
    assert_eq!(record.grants, vec![Grant::View, Grant::Run], "a newer grant is dropped, not fatal");
}
