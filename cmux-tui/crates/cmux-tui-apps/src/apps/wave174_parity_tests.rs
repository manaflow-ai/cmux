use std::collections::{BTreeMap, BTreeSet};
use std::hint::black_box;
use std::time::Instant;

use serde_json::{Value, json};

fn legacy_canonical(v: &Value) -> String {
    match v {
        Value::Array(items) => {
            format!("[{}]", items.iter().map(legacy_canonical).collect::<Vec<_>>().join(","))
        }
        Value::Object(map) => {
            let sorted: BTreeMap<&String, &Value> =
                map.iter().filter(|(_, v)| !v.is_null()).collect();
            let fields: Vec<String> = sorted
                .iter()
                .map(|(k, v)| format!("{}:{}", Value::String((*k).clone()), legacy_canonical(v)))
                .collect();
            format!("{{{}}}", fields.join(","))
        }
        other => other.to_string(),
    }
}

fn legacy_entry_key(name: &str, params: &Value) -> String {
    let params = if params.is_null() { json!({}) } else { params.clone() };
    format!("{name} {}", legacy_canonical(&params))
}

#[test]
fn signals_cache_canonical_and_entry_key_match_legacy() {
    let samples = [
        Value::Null,
        json!({}),
        json!({"b": 2, "a": 1, "drop": null}),
        json!({"nested": {"z": [1, null, "hi\"quote\\slash\n"], "a": true, "gone": null}, "k": -42.5}),
        json!([{"x": null, "y": "café"}, [], {}]),
    ];
    for sample in &samples {
        assert_eq!(super::signals_cache::canonical(sample), legacy_canonical(sample));
        assert_eq!(
            super::signals_cache::entry_key("workspace.list", sample),
            legacy_entry_key("workspace.list", sample),
        );
    }
}

#[test]
fn set_contains_ignore_case_matches_lowercase_lookup() {
    let mut set = BTreeSet::new();
    set.insert("github.com/manaflow-ai/app".to_string());
    set.insert("café/app".to_string());

    assert!(super::set_contains_ignore_case(&set, "github.com/manaflow-ai/app"));
    assert!(super::set_contains_ignore_case(&set, "GitHub.com/ManaFlow-AI/App"));
    assert!(super::set_contains_ignore_case(&set, "CAFÉ/APP"));
    assert!(!super::set_contains_ignore_case(&set, "github.com/other/app"));
}

#[test]
fn is_release_matches_placeholder_rules() {
    assert!(!crate::release::is_release(""));
    assert!(!crate::release::is_release("0.0.0-"));
    assert!(!crate::release::is_release("0.0.0-dev.1"));
    assert!(crate::release::is_release("0.0.0"));
    assert!(crate::release::is_release("0.0.1"));
    assert!(crate::release::is_release("1.2.3-beta.1"));
}

#[test]
fn egress_host_granted_subdomain_edge_cases() {
    let mut grants = BTreeSet::new();
    grants.insert("net:*.example.com".to_string());
    grants.insert("net:exact.test".to_string());

    assert!(super::egress::host_granted("api.example.com", &grants));
    assert!(super::egress::host_granted("a.b.example.com", &grants));
    assert!(!super::egress::host_granted("example.com", &grants));
    assert!(!super::egress::host_granted(".example.com", &grants));
    assert!(!super::egress::host_granted("notexample.com", &grants));
    assert!(super::egress::host_granted("exact.test", &grants));
    assert!(!super::egress::host_granted("sub.exact.test", &grants));
}

#[test]
fn kept_state_json_bytes_matches_to_string_len() {
    let state = json!({
        "cursor": 142,
        "filter": "status:open \"quoted\"",
        "tabs": ["inbox", "assigned", "review"],
        "meta": {"expanded": true, "unicode": "héllo 🚀"}
    });
    assert_eq!(crate::json_bytes::json_bytes(&state), state.to_string().len());
}

#[test]
#[ignore = "wave174 microbenchmark (run with --release -- --ignored --nocapture)"]
fn bench_wave174_hot_paths() {
    let params = json!({
        "workspaceId": "ws_0123456789abcdef",
        "repo": "manaflow-ai/cmux",
        "filters": {"status": "open", "author": "leo", "unused": null, "labels": ["perf", "rust"]},
        "limit": 50
    });
    let iters = 100_000usize;

    let t0 = Instant::now();
    let mut sum_old = 0usize;
    for _ in 0..iters {
        sum_old = sum_old
            .wrapping_add(legacy_entry_key(black_box("github.pulls"), black_box(&params)).len());
    }
    let old_key = t0.elapsed();

    let t1 = Instant::now();
    let mut sum_new = 0usize;
    for _ in 0..iters {
        sum_new = sum_new.wrapping_add(
            super::signals_cache::entry_key(black_box("github.pulls"), black_box(&params)).len(),
        );
    }
    let new_key = t1.elapsed();
    assert_eq!(sum_old, sum_new);
    println!(
        "signals_cache::entry_key: old={:?} new={:?} speedup={:.2}x",
        old_key,
        new_key,
        old_key.as_secs_f64() / new_key.as_secs_f64()
    );

    let state = json!({
        "activeTab": "prs",
        "items": (0..40).map(|i| json!({"id": i, "title": format!("PR #{i}: perf win"), "open": true})).collect::<Vec<_>>()
    });
    let state_iters = 50_000usize;
    let t2 = Instant::now();
    let mut b_old = 0usize;
    for _ in 0..state_iters {
        b_old = b_old.wrapping_add(black_box(&state).to_string().len());
    }
    let old_bytes = t2.elapsed();

    let t3 = Instant::now();
    let mut b_new = 0usize;
    for _ in 0..state_iters {
        b_new = b_new.wrapping_add(crate::json_bytes::json_bytes(black_box(&state)));
    }
    let new_bytes = t3.elapsed();
    assert_eq!(b_old, b_new);
    println!(
        "kept_state json_bytes: old={:?} new={:?} speedup={:.2}x",
        old_bytes,
        new_bytes,
        old_bytes.as_secs_f64() / new_bytes.as_secs_f64()
    );

    let mut installed = BTreeSet::new();
    for i in 0..64 {
        installed.insert(format!("github.com/org/ext-{i}"));
    }
    let refs: Vec<String> = (0..64).map(|i| format!("github.com/org/ext-{i}")).collect();
    let set_iters = 50_000usize;
    let t4 = Instant::now();
    let mut hits_old = 0usize;
    for _ in 0..set_iters {
        for r in &refs {
            if installed.contains(&black_box(r.as_str()).to_lowercase()) {
                hits_old += 1;
            }
        }
    }
    let old_set = t4.elapsed();

    let t5 = Instant::now();
    let mut hits_new = 0usize;
    for _ in 0..set_iters {
        for r in &refs {
            if super::set_contains_ignore_case(&installed, black_box(r.as_str())) {
                hits_new += 1;
            }
        }
    }
    let new_set = t5.elapsed();
    assert_eq!(hits_old, hits_new);
    println!(
        "set_contains_ignore_case: old={:?} new={:?} speedup={:.2}x",
        old_set,
        new_set,
        old_set.as_secs_f64() / new_set.as_secs_f64()
    );
}
