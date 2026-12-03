use super::*;

#[test]
fn params_carry_start_stop_and_top() {
    assert_eq!(params(None, false, 5), json!({"sample": {"top": 5}}));
    assert_eq!(
        params(Some(4096), true, 7),
        json!({"sample": {"start": 4096, "stop": true, "top": 7}})
    );
}

#[test]
fn render_names_the_top_stack_and_mappings() {
    let v = json!({"available": true, "sample": {
        "on": true, "rate": 524288, "liveBytes": 3u64 << 30, "liveBlocks": 6000,
        "stacks": 2, "droppedSlots": 0, "droppedStacks": 0,
        "byLive": [{"liveBytes": 3u64 << 30, "liveBlocks": 6000, "totalBytes": 4u64 << 30,
                    "frames": ["acpmux::hub::book::push (src/hub/book.rs:10)"]}],
        "mappings": {"count": 3, "rssKib": 4 << 20, "anonKib": 3 << 20,
                     "top": [{"rssKib": 3 << 20, "mapping": "7f00-7f80 rw-p 3072 MiB [anon]"}]},
    }});
    let text = render(&v);
    assert!(text.starts_with("sampling on at one per 512.0 KB; 3.0 GB held"), "{text}");
    assert!(text.contains("#1 3.0 GB held in 6000 sampled blocks"), "{text}");
    assert!(text.contains("acpmux::hub::book::push"), "{text}");
    assert!(text.contains("resident 4.0 GB (3.0 GB anonymous)"), "{text}");
}

#[test]
fn render_says_an_older_daemon_has_none() {
    assert!(render(&json!({"available": false})).contains("older build"));
}
