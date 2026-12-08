//! A record names the phone served as the app by its pairing record's name, never its
//! credential's id, and reads back as the live record of that name unless a phone of that name
//! was removed since it was written.

use super::*;

fn hub() -> std::sync::Arc<Hub> {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

#[test]
fn a_record_names_the_phone_and_reads_back_as_its_live_record() {
    let hub = hub();
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    assert_eq!(hub.phone_record(Control::Local, Some(&phone.id)), json!("phone"));
    assert_eq!(hub.phone_record(Control::Local, None), Value::Null, "the Mac app's own");
    assert_eq!(hub.phone_record(Control::Web, Some(&phone.id)), Value::Null, "a Web one's");
    let written = crate::store::now_ms();
    // The Mac app issues a new credential at each launch: the same phone.
    let (again, _) = hub.pairing.issue_phone("phone").unwrap();
    let named = json!({KEY: "phone"});
    assert_eq!(hub.restored_phone(&named, Control::Local, written), Some(again.id.clone()));
    assert_eq!(hub.phone_record(Control::Local, Some(&phone.id)), json!("phone"), "replaced id");
    // Removed, then paired again under its name: not the phone that sent it.
    hub.pairing.revoke(&again.id).unwrap();
    let gone = hub.restored_phone(&named, Control::Local, written).unwrap();
    assert!(hub.phone_as_app_ended(Control::Local, Some(&gone)).is_some());
    let (_, _) = hub.pairing.issue_phone("phone").unwrap();
    let gone = hub.restored_phone(&named, Control::Local, written).unwrap();
    assert!(hub.phone_as_app_ended(Control::Local, Some(&gone)).is_some(), "paired again");
    // Its record written again keeps it gone.
    assert!(hub.phone_record(Control::Local, Some(&gone)).is_string());
    let rewritten = json!({KEY: hub.phone_record(Control::Local, Some(&gone))});
    let later = crate::store::now_ms();
    let read = hub.restored_phone(&rewritten, Control::Local, later).unwrap();
    assert!(hub.phone_as_app_ended(Control::Local, Some(&read)).is_some(), "{rewritten}");
    assert_eq!(hub.restored_phone(&json!({KEY: null}), Control::Local, written), None);
    assert_eq!(hub.restored_phone(&named, Control::Web, written), None);
}

#[test]
fn a_record_from_before_records_named_their_sender_is_the_macs_only_when_provably() {
    let hub = hub();
    let older = json!({"text": "hi"});
    assert_eq!(hub.restored_phone(&older, Control::Local, 1), None, "no phone was ever paired");
    drop(hub.pairing.issue_phone("phone").unwrap());
    assert_eq!(hub.restored_phone(&older, Control::Local, 1).as_deref(), Some(SENDER_UNKNOWN));
    let came = |transport: &str| {
        let sender = crate::prompt_provenance::named_sender("lane", "chat");
        let p = crate::prompt_provenance::observed(sender, transport);
        crate::prompt_provenance::marked(older.clone(), Some(&p))
    };
    // As acpmux stamped it: an agent's message over the unix socket is the Mac's; one over the
    // app's connection may be the phone's, served as the app.
    assert_eq!(hub.restored_phone(&came("unix"), Control::Local, 1), None, "the unix socket's");
    let app = hub.restored_phone(&came("app"), Control::Local, 1);
    assert_eq!(app.as_deref(), Some(SENDER_UNKNOWN), "the app's connection's");
    let trigger = crate::prompt_provenance::marked(older, Some(&json!({"kind": "trigger"})));
    assert_eq!(hub.restored_phone(&trigger, Control::Local, 1), None, "a trigger's");
}
