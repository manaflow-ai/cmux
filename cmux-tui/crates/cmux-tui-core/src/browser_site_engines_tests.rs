use super::*;

const FIXTURE: &str = include_str!("../tests/fixtures/browser_site_engines.json");

fn fixture() -> Value {
    serde_json::from_str(FIXTURE).expect("the fixture parses")
}

#[test]
fn the_shared_cases_match_the_app() {
    let fixture = fixture();
    let defaults = fixture["defaults"].as_object().expect("defaults").clone();
    for suite in fixture["suites"].as_array().expect("suites") {
        let rules = match &suite["rules"] {
            Value::String(name) if name == "defaults" => defaults.clone(),
            Value::Object(rules) => rules.clone(),
            other => panic!("bad rules {other}"),
        };
        for case in suite["cases"].as_array().expect("cases") {
            let url = case[0].as_str().expect("url");
            let expected = case[1].as_str().map(|engine| engine_tag(engine).expect("engine"));
            assert_eq!(site_engine(&rules, url), expected, "{url}");
        }
    }
}

/// A learned WebKit site opens in WebKit for an agent's tab too, under the rules the person set:
/// a host a rule sends to Chromium stays there, and the configured rules still answer.
#[test]
fn learned_webkit_sites_merge_under_the_rules() {
    let rules: Map<String, Value> = serde_json::from_value(serde_json::json!({
        "example.com": "chromium",
        "spotify.com": "webkit",
    }))
    .unwrap();
    let learned = ["tidal.com", "Listen.Example.com", "spotify.com", "", "a.b/path"];
    let merged = with_learned(&rules, &learned);
    assert_eq!(site_engine(&merged, "https://listen.tidal.com/album/1"), Some("webkit"));
    assert_eq!(site_engine(&merged, "https://listen.example.com/"), Some("cef"));
    assert_eq!(site_engine(&merged, "https://open.spotify.com/"), Some("webkit"));
    assert_eq!(site_engine(&merged, "https://www.youtube.com/watch?v=1"), None);
    assert!(!merged.contains_key("a.b/path"));
    assert_eq!(merged.len(), 3);
}
