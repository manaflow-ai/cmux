use super::*;

#[test]
fn the_truth_table() {
    use Presence::*;
    for link_up in [true, false] {
        for presence in [Online, Offline, Unknown] {
            for mailbox_available in [true, false] {
                let got = route(RouteInput { link_up, presence, mailbox_available, cloud_holder: false });
                let want = if link_up && presence != Offline {
                    Route::Link
                } else if mailbox_available {
                    Route::Mailbox
                } else {
                    Route::Fail(FailReason::NoRoute)
                };
                assert_eq!(got, want, "{link_up} {presence:?} {mailbox_available}");
            }
        }
    }
}

#[test]
fn a_link_that_dropped_falls_to_the_mailbox_with_the_same_id() {
    let input = RouteInput {
        link_up: true,
        presence: Presence::Online,
        mailbox_available: true,
        cloud_holder: false,
    };
    let first = decide("0D9F5E2C-7B3A-4E61-8F20-5C4B3A291807", input);
    assert_eq!(first.route, Route::Link);
    let then = link_failed(&first.id, input);
    assert_eq!(then.route, Route::Mailbox);
    assert_eq!(then.id, first.id);
    let none = link_failed(&first.id, RouteInput { mailbox_available: false, ..input });
    assert_eq!(none.route, Route::Fail(FailReason::NoRoute));
}

#[test]
fn a_cloud_held_chat_takes_its_inbox_whatever_the_mac_and_keeps_the_id() {
    use Presence::*;
    for link_up in [true, false] {
        for presence in [Online, Offline, Unknown] {
            for mailbox_available in [true, false] {
                let input = RouteInput { link_up, presence, mailbox_available, cloud_holder: true };
                let d = decide("0D9F5E2C-7B3A-4E61-8F20-5C4B3A291807", input);
                assert_eq!(d.route, Route::CloudInbox);
                assert_eq!(d.id, "0d9f5e2c-7b3a-4e61-8f20-5c4b3a291807");
            }
        }
    }
    let input =
        RouteInput { link_up: false, presence: Offline, mailbox_available: false, cloud_holder: true };
    // An id the inbox would replace fails here instead of risking a second run.
    assert_eq!(decide("has space", input).route, Route::Fail(FailReason::BadInboxId));
    assert_eq!(decide(&"a".repeat(129), input).route, Route::Fail(FailReason::BadInboxId));
    assert_eq!(decide("", input).route, Route::Fail(FailReason::BadInboxId));
    assert_eq!(decide(&"a".repeat(128), input).route, Route::CloudInbox);
    assert_eq!(decide("s4-ab.cd:ef_09", input).route, Route::CloudInbox);
}

#[test]
fn the_inbox_post_is_the_stores_request() {
    let (path, body) = inbox_post("chat_1", "s4-0a", "hi \"there\"").unwrap();
    assert_eq!(path, "/v1/auto-sessions/chat_1/inbox");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&body).unwrap(),
        serde_json::json!({"id": "s4-0a", "text": "hi \"there\""})
    );
    assert!(inbox_post("chat_1", "bad id", "x").is_none());
    assert!(inbox_post("chat_1", "ok", "").is_none());
    assert!(inbox_post("../x", "ok", "x").is_none());
    assert!(inbox_post("", "ok", "x").is_none());
}
