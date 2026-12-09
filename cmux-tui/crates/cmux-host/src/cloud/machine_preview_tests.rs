use serde_json::json;

use super::{calls, check_ask, reply_for};

#[test]
fn the_port_is_checked_and_the_machine_is_never_the_callers() {
    assert_eq!(check_ask(&json!({"port": 3000})), Ok(3000));
    assert!(check_ask(&json!({"port": 0})).is_err());
    assert!(check_ask(&json!({"port": 70000})).is_err());
    assert!(check_ask(&json!({"port": 3000, "machine": "vm_other"})).is_ok());
    let [refresh, link] = calls("vm_mine0000000000000000", 3000);
    assert_eq!(refresh.path, "/v1/cloud/machines/vm_mine0000000000000000/previews/refresh");
    assert_eq!(link.path, "/v1/cloud/machines/vm_mine0000000000000000/previews/3000/links");
    assert_eq!((refresh.method.as_str(), link.method.as_str()), ("POST", "POST"));
}

#[test]
fn a_link_is_shared_and_a_closed_port_says_what_to_do() {
    let ok = json!({"ok": true, "status": 200, "body": {"previews": []}});
    let made = json!({"ok": true, "status": 201, "body": {"url": "https://p.example/?cmux_share=s", "link": {"expiresAt": 5}}});
    let reply = reply_for(3000, &ok, Some(&made));
    assert_eq!(reply["outcome"], "shared");
    assert_eq!(reply["url"], "https://p.example/?cmux_share=s");
    assert_eq!(reply["expires_at"], 5);
    let none = json!({"ok": true, "status": 404, "body": {"error": {"message": "no preview on that port"}}});
    let reply = reply_for(3000, &ok, Some(&none));
    assert_eq!(reply["error"]["code"], "preview.port");
    assert!(
        reply["error"]["message"].as_str().unwrap().contains("Start a server listening on 3000")
    );
    let refused = json!({"ok": false, "error": {"code": "vm.unbound", "message": "x"}});
    assert_eq!(reply_for(3000, &refused, None)["error"]["code"], "vm.unbound");
}
