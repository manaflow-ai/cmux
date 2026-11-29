use super::*;

#[test]
fn describe_says_only_what_a_peer_may_know() {
    let value = describe("Studio", &[Grant::View, Grant::Install], Desktop::NotHere);
    let object = value.as_object().unwrap();
    let mut keys: Vec<_> = object.keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(keys, ["arch", "desktop", "grants", "hostd", "name", "needs_person", "os"]);
    assert_eq!(value["grants"], json!(["view", "install"]));
    assert_eq!(value["desktop"], "not_logged_in");
    assert_eq!(value["needs_person"], json!(["login"]));
    assert_eq!(describe("Studio", &[], Desktop::Here)["needs_person"], json!([]));
}
