use super::*;
use crate::client::Client;
use crate::config::{Config, StoreMode};
use crate::rpc::method;

fn memory_hub() -> std::sync::Arc<crate::hub::Hub> {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    crate::hub::Hub::new(cfg, store)
}

#[test]
fn a_hello_is_read_and_never_fails() {
    let ours = crate::protocol::ABI;
    let hello = |meta: Value| json!({"clientInfo": {"name": "x"}, "_meta": {"acpmux": meta}});
    assert_eq!(skew(read(&hello(json!({}))).abi), Skew::PreHello);
    assert_eq!(skew(read(&hello(json!({"abi": "two"}))).abi), Skew::PreHello);
    assert_eq!(skew(read(&hello(json!({"abi": -1}))).abi), Skew::PreHello);
    // 0 is no revision (`peer_abi`); 1, the base, is behind this build.
    assert_eq!(skew(read(&hello(json!({"abi": 0}))).abi), Skew::PreHello);
    assert_eq!(skew(read(&hello(json!({"abi": 1}))).abi), Skew::Older);
    assert_eq!(skew(read(&hello(json!({"abi": ours}))).abi), Skew::Same);
    assert_eq!(skew(read(&hello(json!({"abi": ours + 9}))).abi), Skew::Newer);
    let long = "b".repeat(500);
    let read_long = read(&hello(json!({"build": long})));
    assert_eq!(read_long.build.map(|b| b.len()), Some(64));
    // The daemon's result names itself in agentInfo.
    let result =
        json!({"agentInfo": {"name": "acpmux"}, "_meta": {"acpmux": {"abi": ours, "build": "b1"}}});
    assert_eq!(
        read(&result),
        Hello { client: "acpmux".into(), abi: Some(ours), build: Some("b1".into()) }
    );
}

/// Over a real socket: the daemon answers its `abi` and `build`; the CLI client says its own and
/// reads the daemon's; a pre-hello client, a newer one and a malformed one all initialize, and
/// `_acpmux/status` counts each with its skew.
#[tokio::test]
async fn old_and_new_peers_initialize_and_status_counts_them() {
    let hub = memory_hub();
    let dir = cmux_unix_socket::short_test_dir("acpmux-abi");
    let path = dir.path().join("d.sock");
    let listener = crate::server::bind_unix(&path).await.unwrap();
    tokio::spawn(crate::server::serve_unix(hub, listener));
    let client = Client::connect(&path).await.unwrap();
    let ours = crate::protocol::ABI;
    assert_eq!(client.daemon_abi(), ours);

    let name = format!("abi-test-{}", std::process::id());
    let hello = |meta: Value| {
        json!({"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": name},
            "_meta": {"acpmux": meta}})
    };
    for meta in [
        json!({}),
        json!({"abi": ours + 5, "abiMin": ours, "build": "future"}),
        json!({"abi": [1, 2], "build": 7}),
    ] {
        let init = client.request(method::INITIALIZE, hello(meta.clone())).await.unwrap();
        assert_eq!(init.pointer("/_meta/acpmux/abi"), Some(&json!(ours)), "{meta}: {init}");
        assert_eq!(
            init.pointer("/_meta/acpmux/build").and_then(Value::as_str),
            Some(crate::hub::build())
        );
    }

    let status = client.request(method::MUX_STATUS, json!({})).await.unwrap();
    assert_eq!(status.pointer("/abi/abi"), Some(&json!(ours)), "{status}");
    let peers = status.pointer("/abi/peers").and_then(Value::as_array).unwrap();
    let mine = |skew: &str| {
        peers
            .iter()
            .filter(|p| p["client"] == json!(name) && p["skew"] == json!(skew))
            .map(|p| p["hellos"].as_u64().unwrap())
            .sum::<u64>()
    };
    // The empty and the malformed hello are both pre-hello; the future one (whose range still
    // reaches this build's, as `protocol/range.rs` requires) is newer.
    assert_eq!(mine("pre-hello"), 2, "{status}");
    assert_eq!(mine("newer"), 1, "{status}");
    // The CLI's own hello is counted the same: this build, same revision.
    assert!(
        peers.iter().any(|p| p["client"] == json!("acpmux-cli")
            && p["skew"] == json!("same")
            && p["build"] == json!(crate::hub::build())),
        "{status}"
    );
}

/// An in-tree acpmux client's hello on this line: a `clientInfo` with this build's
/// `crate::hub::VERSION`, or one named `acpmux-…` whatever its version. #67959 matched the first
/// only, so the move, transfer and transfer-watch hellos (which send no version) stayed `pre-hello`.
fn is_in_tree_hello(line: &str) -> bool {
    line.contains("\"clientInfo\"")
        && (line.contains("crate::hub::VERSION") || line.contains("{\"name\": \"acpmux-"))
}

#[test]
fn the_detector_matches_versionless_acpmux_hellos() {
    assert!(is_in_tree_hello(r#"json!({"protocolVersion": 1, "clientInfo": {"name": "acpmux-move"}})"#));
    assert!(is_in_tree_hello(
        r#""clientInfo": {"name": "acpmux-watchdog", "version": crate::hub::VERSION},"#
    ));
    // An MCP or agent hello acpmux sends as a client of someone else's server is not its own.
    assert!(!is_in_tree_hello(r#""clientInfo": {"name": "cmux", "version": env!("CARGO_PKG_VERSION")},"#));
}

/// The detector for the class: every hello this crate builds for an acpmux daemon carries the ABI
/// hello, so no in-tree client reads `pre-hello` in `abi.peers` and none is left out of a compat
/// downgrade. On a lane machine at beeabbc27 the mesh read, outbox, watchdog and `acpmux-ls-paged`
/// clients were 3708 of 20k hellos, all `pre-hello`. The out-of-tree `acpmux-ls-paged`
/// (leo-workspace `tools/acpmux_ls_paged.py`) is stamped and checked there.
#[test]
fn every_in_tree_hello_carries_the_abi() {
    let src = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut missing = Vec::new();
    let mut stack = vec![src];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                stack.push(path);
                continue;
            }
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            if !name.ends_with(".rs") || name.contains("test") || name.contains("bench") {
                continue;
            }
            let text = std::fs::read_to_string(&path).unwrap();
            let lines: Vec<&str> = text.lines().collect();
            for (i, line) in lines.iter().enumerate() {
                if !is_in_tree_hello(line) {
                    continue;
                }
                let window = &lines[i.saturating_sub(12)..(i + 30).min(lines.len())];
                if !window.iter().any(|l| l.contains("abi_hello::")) {
                    missing.push(format!("{}:{}", path.display(), i + 1));
                }
            }
        }
    }
    assert!(missing.is_empty(), "hellos without `abi_hello::stamp`/`meta`: {missing:?}");
}

#[test]
fn meta_reads_as_this_build() {
    let hello = json!({"clientInfo": {"name": "acpmux-watchdog"}, "_meta": super::meta()});
    let read = super::read(&hello);
    assert_eq!(read.abi, Some(crate::protocol::ABI));
    assert_eq!(read.build.as_deref(), Some(crate::hub::build()));
    assert_eq!(super::skew(read.abi), super::Skew::Same);
}
