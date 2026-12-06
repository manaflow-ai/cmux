use super::*;

#[test]
fn search_text_prints_each_chat_with_its_snippet_and_what_was_left_out() {
    let found = json!({"ready": true, "enabled": true, "unreadable": 1,
        "nextCursor": "k1.2", "hits": [
        {"chat": {"key": "codex:a", "title": "Bump\nit"}, "role": "answer", "snippet": "…to 1.2…"},
        {"chat": {"key": "claude-code:b", "title": null}, "role": "prompt", "snippet": "bump"},
    ]});
    assert_eq!(
        search_text(&found),
        "codex:a  Bump it\n    answer: …to 1.2…\nclaude-code:b  (untitled)\n    prompt: bump\n\
             (1 chats could not be read)\n(the first 2 found; raise --limit for more)\n"
    );
    let none = json!({"ready": true, "enabled": true, "hits": [], "nextCursor": null});
    assert_eq!(search_text(&none), "no chat says that\n");
}

/// `ready_page` asks again only while the index scans and chats are on.
#[test]
fn only_a_scanning_index_is_asked_again() {
    assert!(scanning(&json!({"ready": false, "enabled": true})));
    assert!(!scanning(&json!({"ready": true, "enabled": true})));
    assert!(!scanning(&json!({"ready": false, "enabled": false})), "chats are off");
    assert!(!scanning(&json!({})), "an older daemon says nothing: taken as ready");
}

#[test]
fn import_preview_text_says_how_each_chat_resumes_and_what_it_leaves_out() {
    let preview = json!({"ready": true, "enabled": true, "host": "mac-1",
    "summary": {"chats": 2, "ready": 1, "alreadyImported": 0, "needsAttention": 1,
                "native": 1, "terminal": 0, "readOnly": 1},
    "rows": [
        {"key": "claude-code:a", "title": "Fix it", "state": "ready", "resume": "native",
         "source": {"harness": "claude-code"}, "omissions": []},
        {"key": "cursor-agent:b", "title": null, "state": "needsAttention", "resume": "readOnly",
         "source": {"harness": "cursor-agent"},
         "omissions": [{"code": "unreadable", "detail": "Permission denied"}]},
    ]});
    assert_eq!(
        import_preview_text(&preview),
        "2 chats on mac-1: 1 ready, 0 already imported, 1 need attention \
         (1 resume natively, 0 in a terminal, 1 read only)\n\
         ready  native  claude-code  claude-code:a  Fix it\n\
         needsAttention  readOnly  cursor-agent  cursor-agent:b  (untitled)\n\
         \x20   unreadable: Permission denied\n"
    );
    assert_eq!(import_preview_text(&json!({"enabled": false})), "the chat index is off\n");
}
