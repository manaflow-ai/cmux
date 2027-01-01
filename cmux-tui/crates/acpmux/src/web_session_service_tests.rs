use super::*;

fn status(browsers: &str, user: &str) -> Value {
    json!({"consent": {"signedInBrowsers": browsers, "signedInBrowsersUser": user}})
}

/// Only this surface's own word, for the account this machine is joined as, lets a browser in.
#[test]
fn only_a_grant_for_this_account_admits() {
    let me = Some("user-1");
    assert_eq!(decide(&status("granted", "user-1"), me), Ok(()));
    let machines =
        json!({"consent": {"signedInMachines": "granted", "signedInMachinesUser": "user-1"}});
    for (consent, account) in [
        (status("none", "user-1"), me),
        (status("granted", "user-2"), me),
        (status("granted", "user-1"), None),
        (machines, me),
        (json!({}), me),
        (Value::Null, me),
        (json!({"consent": {"signedInBrowsers": true, "signedInBrowsersUser": "user-1"}}), me),
    ] {
        let refusal = decide(&consent, account).expect_err("a browser was admitted");
        assert_eq!(refusal.reason, "consent_required", "{consent}");
    }
}
