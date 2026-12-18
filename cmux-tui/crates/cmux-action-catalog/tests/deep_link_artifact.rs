use cmux_action_catalog::deep_link::{
    artifact_link, artifact_native_link, artifact_web_link, call, is_artifact_id,
};
use serde_json::json;

const ID: &str = "art_01a27db66dda7725";

#[test]
fn every_form_names_the_artifact() {
    for url in [
        "cmux://artifact/art_01a27db66dda7725",
        "cmux-nightly://artifact/art_01a27db66dda7725",
        "cmux-dev-mytag://artifact/art_01a27db66dda7725",
        "cmux://artifact?id=art_01a27db66dda7725",
        "https://cmux.com/deeplink/artifact?id=art_01a27db66dda7725",
        "https://www.cmux.com/deeplink/artifact/?id=art_01a27db66dda7725",
        "https://cmux.com/ja/deeplink/artifact?id=art_01a27db66dda7725&utm_source=x",
        "https://cmux.com/zh-CN/deeplink/artifact?id=art_01a27db66dda7725",
    ] {
        assert_eq!(artifact_link(url, "cmux-nightly").as_deref(), Some(ID), "{url}");
    }
}

#[test]
fn anything_else_names_none() {
    for url in [
        "https://evil.com/deeplink/artifact?id=art_01a27db66dda7725",
        "https://cmux.com.evil.com/deeplink/artifact?id=art_01a27db66dda7725",
        "http://cmux.com/deeplink/artifact?id=art_01a27db66dda7725",
        "https://cmux.com/deeplink/agent?id=art_01a27db66dda7725",
        "https://cmux.com/deeplink/artifact?id=a&id=b",
        "https://cmux.com/deeplink/artifact?id=",
        "https://cmux.com/deeplink/artifact?id=..%2Fetc",
        "https://cmux.com/deeplink/artifact?id=art_1#x",
        "cmux://artifact/art_1/more",
        "cmux://artifact/..",
        "cmux://artifact/a%20b",
        "notcmux://artifact/art_1",
        "cmux://tab/art_1",
        "cmux://user@artifact/art_1",
        "see cmux://artifact/art_1",
    ] {
        assert_eq!(artifact_link(url, "cmux-nightly"), None, "{url}");
    }
    assert!(!is_artifact_id(&"a".repeat(65)));
    assert!(is_artifact_id(&"a".repeat(64)));
}

#[test]
fn printed_links_read_back() {
    let web = artifact_web_link(ID).unwrap();
    assert_eq!(web, "https://cmux.com/deeplink/artifact?id=art_01a27db66dda7725");
    assert_eq!(artifact_link(&web, "cmux").as_deref(), Some(ID));
    let native = artifact_native_link(ID, "cmux-nightly").unwrap();
    assert_eq!(artifact_link(&native, "cmux-nightly").as_deref(), Some(ID));
    assert_eq!(artifact_web_link("../x"), None);
}

#[test]
fn swift_reads_it_through_the_ffi_call() {
    let reply = call(
        &json!({"op": "artifactLink", "url": "cmux://artifact/art_01a27db66dda7725", "scheme": "cmux-nightly"}),
    );
    assert_eq!(reply.unwrap(), json!(ID));
    let none = call(&json!({"op": "artifactLink", "url": "cmux://tab/x", "scheme": "cmux"}));
    assert_eq!(none.unwrap(), serde_json::Value::Null);
}
