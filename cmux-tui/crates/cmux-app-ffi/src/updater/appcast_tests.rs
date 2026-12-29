use super::*;

const FEED: &str = r#"<?xml version="1.0"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item><title>Build &amp; 12</title><sparkle:version>12</sparkle:version><sparkle:shortVersionString>0.12.0</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion><pubDate>Sat, 10 Oct 2026 03:05:21 +0000</pubDate>
<sparkle:channel>nightly</sparkle:channel><description><![CDATA[New: things]]></description>
<enclosure url="https://example.com/a.dmg" length="42" sparkle:edSignature="sig=="/>
<sparkle:deltas><enclosure url="https://example.com/d.delta" sparkle:version="11" length="1"/></sparkle:deltas></item>
<item><sparkle:version>9</sparkle:version></item>
<item><title>no version</title></item>
</channel></rss>"#;

#[test]
fn items_are_read() {
    let items = parse(FEED).unwrap();
    assert_eq!(items.len(), 2);
    let first = &items[0];
    assert_eq!(first["version"], "12");
    assert_eq!(first["displayVersion"], "0.12.0");
    assert_eq!(first["title"], "Build & 12");
    assert_eq!(first["minimumSystemVersion"], "26.0");
    assert_eq!(first["downloadURL"], "https://example.com/a.dmg");
    assert_eq!(first["description"], "New: things");
    assert_eq!(first["channel"], "nightly");
    assert_eq!(first["listsDeltas"], true);
    assert_eq!(first["edSignature"], "sig==");
    assert_eq!(first["length"], 42);
    assert_eq!(first["date"], 1_791_601_521);
    assert_eq!(items[1]["displayVersion"], "9");
    assert_eq!(items[1]["listsDeltas"], false);
}

#[test]
fn a_feed_without_a_channel_or_xml_is_refused() {
    assert!(parse("<rss></rss>").is_err());
    assert!(parse("<rss><channel></rss>").is_err());
}

#[test]
fn builds_order_like_sparkle() {
    assert!(is_older("9", "10"));
    assert!(!is_older("10", "9"));
    assert!(!is_older("12", "12"));
    assert!(is_older("1.0", "1.0.1"));
    assert!(!is_older("1.0", "1.0.0"));
    assert!(is_older("1.0beta", "1.0"));
    assert!(is_older("2026.1.9", "2026.1.10"));
}

fn candidates(list: &[(&str, Option<&str>, Option<&str>)]) -> Vec<Candidate> {
    list.iter()
        .map(|(v, min, max)| Candidate {
            version: v.to_string(),
            min: min.map(Into::into),
            max: max.map(Into::into),
        })
        .collect()
}

#[test]
fn selection_offers_the_newest_this_mac_runs() {
    let items =
        candidates(&[("10", None, None), ("12", Some("27.0"), None), ("11", Some("26.0"), None)]);
    assert_eq!(select(&items, "9", (26, 1, 0)), json!({ "kind": "updateAvailable", "item": 2 }));
    assert_eq!(
        select(&items, "11", (26, 1, 0)),
        json!({ "kind": "requiresNewerSystem", "item": 1, "required": "27.0" })
    );
    assert_eq!(select(&items, "12", (26, 1, 0)), json!({ "kind": "upToDate", "latest": 2 }));
    assert_eq!(select(&[], "1", (26, 0, 0)), json!({ "kind": "upToDate", "latest": null }));
}

#[test]
fn ops_run_through_call() {
    assert_eq!(call("appcast.is_older", &json!({ "lhs": "1", "rhs": "2" })).unwrap(), json!(true));
    let reply = call("appcast.parse", &json!({ "xml": "<x/>" })).unwrap();
    assert_eq!(reply["error"], "appcast has no <channel>");
    assert!(matches!(call("appcast.nope", &json!({})), Err(OpError::Unknown)));
}

#[test]
fn streaming_compare_and_parse_system_handle_edge_cases() {
    assert_eq!(compare("1.0", "1.0.0"), Ordering::Equal);
    assert_eq!(compare("1.0.0", "1.0.00"), Ordering::Equal);
    assert_eq!(compare("1.0beta1", "1.0"), Ordering::Less);
    assert_eq!(compare("1.0", "1.0.1"), Ordering::Less);
    assert_eq!(compare("1.0-alpha", "1.0-beta"), Ordering::Less);
    assert_eq!(compare("2026.12.29", "2026.12.30"), Ordering::Less);
    assert_eq!(compare("1.0🚀", "1.0"), Ordering::Less);
    assert_eq!(parse_system("26"), Some((26, 0, 0)));
    assert_eq!(parse_system("26.1"), Some((26, 1, 0)));
    assert_eq!(parse_system("15.6.1"), Some((15, 6, 1)));
    assert_eq!(parse_system("15.6.1.0"), None);
    assert_eq!(parse_system(""), None);
    assert_eq!(parse_system("15.a"), None);
}
