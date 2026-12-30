//! Per-message cost of the wire: `cargo run --release --example bench -p cmux-acpmux-remote-wire`.
use cmux_acpmux_remote_wire::parse;
use cmux_acpmux_remote_wire::wire::{Config, Effect, Event, Wire, chat_names};
use serde_json::{Value, json};
use std::hint::black_box;
use std::time::Instant;

fn bench_ns<F: FnMut() -> usize>(iters: u32, mut f: F) -> (f64, usize) {
    // Warmup
    let mut sink = 0usize;
    for _ in 0..iters.min(200) {
        sink = sink.wrapping_add(f());
    }
    let start = Instant::now();
    for _ in 0..iters {
        sink = sink.wrapping_add(f());
    }
    let ns = start.elapsed().as_nanos() as f64 / f64::from(iters);
    (ns, sink)
}

fn main() {
    let mut total_sink = 0usize;

    // 1. Small streamed Event::Record (original bench workload)
    let mut wire = Wire::new(Config { session: Some("s1".into()), ..Config::default() });
    let record_small = r#"{"seq":1,"kind":"transcript","payload":{"text":"hello world, a typical streamed chunk"}}"#;
    let (ns_event_small, s) = bench_ns(200_000, || {
        black_box(wire.event(Event::Record { data: black_box(record_small).into() })).len()
    });
    total_sink = total_sink.wrapping_add(s);

    // 2. Large 4 KiB tool-output Event::Record
    let mut large_obj = String::from(
        r#"{"seq":42,"kind":"transcript","payload":{"method":"session/update","type":"tool_output","stdout":""#,
    );
    for _ in 0..120 {
        large_obj.push_str("line of compiler output without escapes 0123456789 ");
    }
    large_obj.push_str(r#"","exitCode":0,"meta":{"cwd":"/workspace/project","ok":true}}}"#);
    let (ns_event_4kb, s) = bench_ns(40_000, || {
        black_box(wire.event(Event::Record { data: black_box(large_obj.as_str()).into() })).len()
    });
    total_sink = total_sink.wrapping_add(s);

    // 3. Event::Presence (matching session)
    let presence =
        r#"{"sessionId":"s1","users":[{"id":"u1","name":"Alice"},{"id":"u2","name":"Bob"}]}"#;
    let (ns_presence, s) = bench_ns(100_000, || {
        black_box(wire.event(Event::Presence { data: black_box(presence).into() })).len()
    });
    total_sink = total_sink.wrapping_add(s);

    // 4. Event::Changed (quiet / non-noting wire with large icon field)
    let icon_blob = "A".repeat(4096);
    let changed_json = json!({
        "sessionId": "s1",
        "session": {
            "sessionId": "s1",
            "title": "Refactor wire hot path",
            "indicator": "working",
            "unread": true,
            "icon": icon_blob,
            "formerNames": ["n1", "n2", "n3", "n4", "n5", "n6", "n7", "n8", "n9", "n10"]
        }
    })
    .to_string();
    let (ns_changed_quiet, s) = bench_ns(30_000, || {
        black_box(wire.event(Event::Changed { data: black_box(changed_json.as_str()).into() }))
            .len()
    });
    total_sink = total_sink.wrapping_add(s);

    // 5. Event::Changed (noting wire with large icon field)
    let mut noting_wire = Wire::new(Config {
        session: Some("s1".into()),
        host: Some("h1".into()),
        notes_chat: true,
        ..Config::default()
    });
    let (ns_changed_noting, s) = bench_ns(30_000, || {
        black_box(
            noting_wire.event(Event::Changed { data: black_box(changed_json.as_str()).into() }),
        )
        .len()
    });
    total_sink = total_sink.wrapping_add(s);

    // 6. Frame + Done round-trip (_acpmux/typing, original bench workload)
    let frame = r#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/typing","params":{"sessionId":"s1","on":true}}"#;
    let (ns_frame_done, s) = bench_ns(200_000, || {
        let step = wire.frame(black_box(frame));
        let mut acc = step.effects.len();
        for e in step.effects {
            if let Effect::Call { task, .. } = e {
                acc += black_box(wire.done(task, Ok("{}".into()))).len();
            }
        }
        acc
    });
    total_sink = total_sink.wrapping_add(s);

    // 7. link.inspect with 50 mixed paths & file:// URLs
    let mut paths_list = Vec::with_capacity(50);
    for i in 0..50usize {
        match i % 5 {
            0 => paths_list.push(format!("/workspace/project/src/file_{i}.rs")),
            1 => paths_list.push(format!("/workspace/project/assets/shot_{i}.PNG?v=2")),
            2 => paths_list.push(format!("file:///tmp/screenshot%20{i}.webp#top")),
            3 => paths_list.push(format!("file://localhost/tmp/diagram_{i}.jpeg")),
            _ => paths_list.push(format!("/workspace/project/README_{i}.md")),
        }
    }
    let link_frame = json!({
        "jsonrpc": "2.0",
        "id": 99,
        "method": "link.inspect",
        "params": { "paths": paths_list }
    })
    .to_string();
    let (ns_link_inspect, s) =
        bench_ns(20_000, || black_box(wire.frame(black_box(link_frame.as_str()))).effects.len());
    total_sink = total_sink.wrapping_add(s);

    // 8. _acpmux/events done (with_more on 100-event ~20 KiB transcript page)
    let events_arr: Vec<Value> = (0..100usize)
        .map(|i| {
            json!({
                "seq": i + 1,
                "kind": "transcript",
                "payload": {
                    "method": "session/update",
                    "type": "agent_message_chunk",
                    "text": "Here is a streamed assistant message chunk with realistic prose content."
                }
            })
        })
        .collect();
    let events_page_raw = json!({"events": events_arr, "hasMore": true}).to_string();
    let events_req = r#"{"jsonrpc":"2.0","id":11,"method":"_acpmux/events","params":{"sessionId":"s1","limit":100}}"#;
    let (ns_events_with_more, s) = bench_ns(5_000, || {
        let step = wire.frame(black_box(events_req));
        let mut acc = 0usize;
        for e in step.effects {
            if let Effect::Call { task, .. } = e {
                acc += black_box(wire.done(task, Ok(black_box(events_page_raw.as_str()).into())))
                    .len();
            }
        }
        acc
    });
    total_sink = total_sink.wrapping_add(s);

    // 9. _acpmux/attach done (session + 100 historical events)
    let attach_raw = json!({
        "session": {
            "sessionId": "r1",
            "title": "Active coding chat",
            "indicator": "working",
            "unread": false,
            "icon": icon_blob
        },
        "events": events_arr
    })
    .to_string();
    let attach_req =
        r#"{"jsonrpc":"2.0","id":12,"method":"_acpmux/attach","params":{"sessionId":"s1"}}"#;
    let (ns_attach_done, s) = bench_ns(5_000, || {
        let step = noting_wire.frame(black_box(attach_req));
        let mut acc = 0usize;
        for e in step.effects {
            if let Effect::Call { task, .. } = e {
                acc += black_box(noting_wire.done(task, Ok(black_box(attach_raw.as_str()).into())))
                    .len();
            }
        }
        acc
    });
    total_sink = total_sink.wrapping_add(s);

    // 10. Event JSON deserialization + dispatch (streaming Deserialize vs serde Content buffering)
    let event_wire_json = json!({"kind": "record", "data": record_small}).to_string();
    let (ns_event_deser_dispatch, s) = bench_ns(100_000, || {
        let ev: Event = serde_json::from_str(black_box(event_wire_json.as_str())).unwrap();
        black_box(wire.event(ev)).len()
    });
    total_sink = total_sink.wrapping_add(s);

    // 11. parse::remote_image_path + parse::is_first_token + chat_names
    let summary_map = json!({
        "sessionId": "r1",
        "title": "Short title",
        "titleSource": "auto",
        "lastPrompt": "Optimize wire hot paths",
        "indicator": "working",
        "unread": true
    });
    let summary_obj = summary_map.as_object().unwrap();
    let (ns_parse_misc, s) = bench_ns(50_000, || {
        let mut acc = 0usize;
        for p in &paths_list {
            if parse::remote_image_path(black_box(p)).is_some() {
                acc += 1;
            }
        }
        if parse::is_first_token(black_box(record_small)) {
            acc += 1;
        }
        acc += black_box(chat_names(summary_obj)).len();
        acc
    });
    total_sink = total_sink.wrapping_add(s);

    println!(
        "event {ns_event_small:.0} ns/msg, frame+answer {ns_frame_done:.0} ns/msg (sink {total_sink})"
    );
    println!("METRIC event_record_small_ns={ns_event_small:.1}");
    println!("METRIC event_record_4kb_ns={ns_event_4kb:.1}");
    println!("METRIC event_presence_ns={ns_presence:.1}");
    println!("METRIC event_changed_quiet_ns={ns_changed_quiet:.1}");
    println!("METRIC event_changed_noting_ns={ns_changed_noting:.1}");
    println!("METRIC frame_typing_done_ns={ns_frame_done:.1}");
    println!("METRIC frame_link_inspect_50_ns={ns_link_inspect:.1}");
    println!("METRIC done_events_with_more_100_ns={ns_events_with_more:.1}");
    println!("METRIC done_attach_100events_ns={ns_attach_done:.1}");
    println!("METRIC event_serde_and_dispatch_ns={ns_event_deser_dispatch:.1}");
    println!("METRIC parse_paths50_and_names_ns={ns_parse_misc:.1}");
}
