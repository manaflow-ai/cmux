use super::*;

// One test: the holds are process-wide, so a second test in parallel would see this one's.
#[test]
fn page_loads_hold_freed_pages_and_the_last_one_gives_them_back() {
    use crate::rpc::method;
    for m in [method::MUX_ATTACH, method::MUX_STATUS, method::MUX_WATCH, method::SESSION_LIST] {
        assert!(loads_a_page(m), "{m} loads a page");
    }
    // A prompt, a chat's stream and a typing notice are steady work: no hold, the idle delay.
    for m in [method::SESSION_PROMPT, method::MUX_EVENTS, method::MUX_TYPING, method::INITIALIZE] {
        assert!(page_load(m).is_none(), "{m} holds nothing");
    }
    assert_eq!(purge_delay_set(), IDLE_PURGE_DELAY_MS);

    let a = page_load(method::MUX_ATTACH);
    assert_eq!(purge_delay_set(), LOADING_PURGE_DELAY_MS);
    let b = page_load(method::MUX_STATUS);
    drop(a);
    assert_eq!(purge_delay_set(), LOADING_PURGE_DELAY_MS, "a page still loads");
    drop(b);
    assert_eq!(purge_delay_set(), IDLE_PURGE_DELAY_MS, "the last load gives pages back at once");

    // 60 pages side by side, dropped in any order, end on the idle delay.
    let holds: Vec<_> = (0..60).map(|_| page_load(method::MUX_WATCH)).collect();
    assert_eq!(purge_delay_set(), LOADING_PURGE_DELAY_MS);
    std::thread::scope(|s| {
        for h in holds {
            s.spawn(move || drop(h));
        }
    });
    assert_eq!(purge_delay_set(), IDLE_PURGE_DELAY_MS);
}
