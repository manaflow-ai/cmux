use super::*;

#[test]
fn list_drops_unadvertised_link_services() {
    let reply = answer(&json!({"op": "list"}), &[CAPABILITY]).unwrap();
    let names: Vec<&str> =
        reply["methods"].as_array().unwrap().iter().filter_map(|m| m["name"].as_str()).collect();
    assert!(names.contains(&"link/api"));
    assert!(names.contains(&"link/version"));
    assert!(!names.contains(&"link/browser"));
    assert!(reply["digest"].as_str().unwrap().starts_with("fnv1a64:"));
}

#[test]
fn describe_and_errors() {
    assert!(answer(&json!({"op": "describe", "method": "link/version"}), &[]).is_ok());
    assert_eq!(answer(&json!({"op": "describe", "method": "nope"}), &[]).unwrap_err().0, "not_found");
    assert_eq!(answer(&json!({"op": "describe"}), &[]).unwrap_err().0, "bad_request");
    assert_eq!(answer(&json!({"op": "zap"}), &[]).unwrap_err().0, "bad_request");
    assert!(answer(&json!({"op": "llms"}), &[]).unwrap()["text"].as_str().unwrap().contains("link/version"));
}
