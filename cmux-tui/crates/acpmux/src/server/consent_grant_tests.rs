use super::*;

/// Only the person's own local connection reaches these methods.
#[test]
fn consent_grant_methods_refuse_a_connection_that_is_not_the_persons_local_one() {
    assert!(person_local(true, Origin::Local).is_ok());
    for (person, origin) in [
        (false, Origin::Local),
        (true, Origin::Web),
        (true, Origin::Peer),
        (true, Origin::LocalApp),
        (false, Origin::Peer),
    ] {
        let refused = person_local(person, origin).unwrap_err();
        assert_eq!(
            refused.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str),
            Some("permission.person_required"),
            "{person} {origin:?}"
        );
    }
}

#[test]
fn screen_share_grant_request_preserves_the_daemon_and_only_passes_known_grants() {
    for grant in ["screen_recording", "accessibility"] {
        let (daemon, body) = screen_share_grant_request(
            &json!({"daemonId": "target-daemon", "deviceId": "target-device", "grant": grant, "op": "set", "extra": true}),
        )
        .expect("a known permission and exact daemon");
        assert_eq!(daemon, "target-daemon");
        assert_eq!(
            body,
            json!({"op": "screen_share_open_grant", "deviceId": "target-device", "grant": grant})
        );
    }
    for invalid in [
        json!({"machineId": "target-daemon", "deviceId": "target-device", "grant": "accessibility"}),
        json!({"daemonId": "", "deviceId": "target-device", "grant": "accessibility"}),
        json!({"daemonId": "target-daemon", "grant": "accessibility"}),
        json!({"daemonId": "target-daemon", "deviceId": "target-device", "grant": "portal_grant"}),
        json!({"daemonId": "target-daemon", "deviceId": "target-device", "grant": true}),
    ] {
        assert!(screen_share_grant_request(&invalid).is_err(), "{invalid}");
    }
}
