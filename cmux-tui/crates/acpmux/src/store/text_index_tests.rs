#![cfg(acpmux_tests_rest)]

use std::path::PathBuf;
use serde_json::json;
use super::*;

fn chunk(seq: u64, message: &str, text: &str) -> EventRecord {
    let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c",
        "update": {"sessionUpdate": "agent_message_chunk", "messageId": message,
            "content": {"type": "text", "text": text}}}});
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg,
        host_seq: None,
    }
}


fn root() -> PathBuf {
    std::env::temp_dir().join(format!("acpmux-text-index-{}", uuid::Uuid::now_v7()))
}


fn noise(seq: u64) -> EventRecord {
    let msg = json!({"params": {"update": {"sessionUpdate": "tool_call_update", "pad": "x".repeat(8000)}}});
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "tool_call_update".into(),
        msg,
        host_seq: None,
    }
}

fn rollover(store: &LocalStore, seq: &mut u64) {
    for _ in 0..9 {
        *seq += 1;
        store.append("c", &noise(*seq)).unwrap();
    }
    store.flush().unwrap();
}

#[test]
fn rollover_search_joins_words_and_returns_a_reply_only_once() {
    let root = root();
    let store = LocalStore::new(root.clone(), 64 * 1024).unwrap();
    let mut seq = 1;
    store.append("c", &chunk(seq, "m", "shared alpha ")).unwrap();
    rollover(&store, &mut seq);
    seq += 1;
    store.append("c", &chunk(seq, "m", "beta shared")).unwrap();
    store.flush().unwrap();
    assert_eq!(store.segments("c").unwrap().len(), 2);
    for query in ["alpha beta", "shared", "alpha beta", "shared"] {
        let query = crate::session_search::Query::from_params(&json!({"query": query})).unwrap();
        let result = crate::session_search::search(&store, "c", &query).unwrap();
        assert_eq!(result["entries"], 1);
        assert_eq!(result["hits"].as_array().unwrap().len(), 1);
        assert_eq!(result["hits"][0]["seq"], 1);
        assert_eq!(result["hits"][0]["at"], 1);
    }
    let _ = std::fs::remove_dir_all(&root);
}
