use super::{parse, print};
use crate::cli::OutputMode;
use serde_json::json;

#[test]
fn port_parses_and_the_link_prints() {
    assert_eq!(parse(&["3000".to_owned()]), Ok(3000));
    assert!(parse(&["0".to_owned()]).is_err());
    assert!(parse(&[]).is_err());
    let mut out = Vec::new();
    let reply =
        json!({"ok": true, "outcome": "shared", "url": "https://p.example/x", "message": "m"});
    assert_eq!(print(&reply, OutputMode::Human, &mut out), 0);
    assert_eq!(String::from_utf8(out).unwrap(), "https://p.example/x\nm\n");
    let mut out = Vec::new();
    let refused = json!({"ok": false, "error": {"code": "preview.port", "message": "no link"}});
    assert_eq!(print(&refused, OutputMode::Human, &mut out), 3);
}
