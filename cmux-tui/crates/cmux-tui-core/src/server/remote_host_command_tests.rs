use super::{RequestOrigin, admit};

#[test]
fn only_a_local_connection_that_is_not_a_page_reaches_cmux_remote() {
    // The owner's agent: a local Unix connection of this OS user, not the app.
    assert_eq!(admit(true, RequestOrigin::Agent, false).ok(), Some(false));
    // The verified app.
    assert_eq!(admit(true, RequestOrigin::User, true).ok(), Some(true));
    // A page, even one that relays as the app, is refused.
    let page = admit(true, RequestOrigin::Page, true).unwrap_err();
    assert_eq!(page.code, super::ORIGIN_FORBIDDEN);
    // Another device (a remote link) or a browser socket: refused whatever it claims, so no
    // agent of another person or another account's device reaches the ticket path.
    for origin in [RequestOrigin::Agent, RequestOrigin::User] {
        let remote = admit(false, origin, true).unwrap_err();
        assert_eq!(remote.code, super::ORIGIN_FORBIDDEN);
    }
}
