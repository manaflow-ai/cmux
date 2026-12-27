//! An app reads a stream it opened (FEEDBACK 5): `cmux.terminal.attach(params, onItem)` in the
//! native QuickJS host. The open goes out as `open`, never as a `call`; each item the VM handled is
//! answered with `consumed` (the supervisor's credit for one more); the end and a close forget it.

use crate::common;

use common::{Harness, app};
use serde_json::json;

/// Module named `apps` so `verify-cmux-tui-hosted.sh --filter apps::` selects
/// every app platform test in the workspace.
mod apps {
    use super::*;

    const OPENED: &str = "stream_00000000000000000000000000000001";

    fn opened(h: &mut Harness) -> (u64, u64) {
        h.eval("open()");
        assert!(h.calls.is_empty(), "a stream op went out as a call: {:?}", h.calls);
        let (cb, sub, name, params) = h.opened.last().cloned().expect("an open");
        assert_eq!(name, "terminal.attach");
        assert_eq!(params, json!({ "terminal": "term_1" }));
        h.answer(cb, true, json!({ "value": { "stream_id": OPENED } })).expect("answer");
        (cb, sub)
    }

    fn item(h: &mut Harness, sub: u64, x: u64) {
        let body = json!({ "item": { "kind": "patch", "render": { "cursor": { "x": x } } } });
        h.vm.event(sub, &body).expect("event");
        h.pump().expect("pump");
    }

    #[test]
    fn an_app_reads_the_items_of_a_stream_it_opened_and_answers_each_one() {
        let mut h = Harness::new(&app(r#"
            globalThis.seen = []
            globalThis.open = () => {
              cmux.terminal.attach({ terminal: "term_1" }, (item) => seen.push(item.render.cursor.x)).then((s) => {
                seen.push(s.value.stream_id)
                s.ended.then((end) => seen.push("end:" + end.reason))
              })
              return 0
            }
            return {}"#));
        let (_, sub) = opened(&mut h);
        item(&mut h, sub, 3);
        item(&mut h, sub, 4);
        assert_eq!(h.consumed, [sub, sub], "one credit per item handled");
        h.vm.event(sub, &json!({ "end": { "reason": "closed" } })).expect("end");
        h.pump().expect("pump");
        assert_eq!(h.eval("seen"), json!([OPENED, 3, 4, "end:closed"]));
        // After the end the stream is gone: a stray item earns no credit.
        item(&mut h, sub, 5);
        assert_eq!(h.consumed, [sub, sub]);
        assert_eq!(h.eval("seen.length"), json!(4));
    }

    #[test]
    fn closing_a_stream_unsubscribes_and_later_items_earn_no_credit() {
        let mut h = Harness::new(&app(r#"
            globalThis.seen = []
            globalThis.open = () => {
              cmux.stream("terminal.attach", { terminal: "term_1" }, (item) => seen.push(item.render.cursor.x)).then((s) => {
                globalThis.close = () => s.close()
                s.ended.then((end) => seen.push("end:" + end.reason))
              })
              return 0
            }
            return {}"#));
        let (_, sub) = opened(&mut h);
        item(&mut h, sub, 1);
        h.eval("close()");
        assert_eq!(h.unsubscribed, [sub]);
        item(&mut h, sub, 2);
        assert_eq!(h.consumed, [sub]);
        assert_eq!(h.eval("seen"), json!([1, "end:canceled"]));
    }
}
