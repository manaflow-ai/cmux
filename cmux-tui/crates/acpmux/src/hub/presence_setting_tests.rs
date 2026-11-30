use super::*;
use crate::user_settings::Settings;
use serde_json::json;

#[test]
fn only_true_is_live() {
    assert!(live_from_doc(&json!({"presence": {"live": true}})));
    assert!(live_from_doc(&json!({"presence.live": true})), "the flat form the owner may write");
    assert!(!live_from_doc(&json!({})), "off by default");
    assert!(!live_from_doc(&json!({"presence": {"live": false}})));
    assert!(!live_from_doc(&json!({"presence": {"live": "true"}})));
    assert!(!live_from_doc(&json!({"presence": {"live": 1}})));
}

#[test]
fn a_missing_file_is_off_and_an_unreadable_one_changes_nothing() {
    assert_eq!(live_from(&Settings::Missing), Some(false));
    assert_eq!(live_from(&Settings::Unreadable("half written".into())), None);
    assert_eq!(live_from(&Settings::Parsed(json!({"presence": {"live": true}}))), Some(true));
}

#[test]
fn only_a_change_of_the_setting_is_applied() {
    assert_eq!(next(None, Some(false)), Some(false), "the first read applies, off included");
    assert_eq!(next(Some(false), Some(true)), Some(true));
    assert_eq!(next(Some(true), Some(true)), None, "another key changed: a client's call stands");
    assert_eq!(next(Some(true), None), None, "an unreadable file keeps Live as it was");
    assert_eq!(next(Some(true), Some(false)), Some(false));
}

#[tokio::test]
async fn the_setting_drives_set_live() {
    let presence = super::super::presence::Presence::default();
    let mut last = None;
    for (doc, want) in [
        (json!({}), false),
        (json!({"presence": {"live": true}}), true),
        (json!({"presence": {"live": true}, "other": 1}), true),
        (json!({"presence": {"live": false}}), false),
    ] {
        if let Some(live) = next(last, live_from(&Settings::Parsed(doc))) {
            last = Some(live);
            presence.set_live(live);
        }
        assert_eq!(presence.is_live(), want);
    }
}
