//! A blocked provider must not turn a person's recent corrections into blank history.
use optchat_core::{
    frozen_text, turn_input, zoom, Kind, Memory, NodeId, Store, Work, JOBS, NODE, VIEW,
};
use std::{cell::Cell, collections::HashMap};

#[derive(Default)]
struct Log {
    entries: Vec<(Kind, String)>,
    nodes: HashMap<NodeId, String>,
    reads: Cell<usize>,
}

impl Store for Log {
    fn message(&self, i: u64) -> (Kind, String) {
        self.reads.set(self.reads.get() + 1);
        self.entries[i as usize].clone()
    }

    fn node(&self, id: NodeId) -> Option<String> {
        self.nodes.get(&id).cloned()
    }
}

impl Log {
    fn push(&mut self, memory: &mut Memory, kind: Kind, text: String) -> u64 {
        self.entries.push((kind, text));
        memory.append_in(self)
    }

    fn pump(&mut self, memory: &mut Memory) -> usize {
        let mut model = 0;
        for work in memory.pump(self) {
            match work {
                Work::Free { node, text } => {
                    assert!(text.len() <= NODE);
                    assert!(self.nodes.insert(node, text).is_none());
                }
                Work::Model { .. } => model += 1,
            }
        }
        model
    }
}

fn behind() -> (Log, Memory) {
    let mut log = Log::default();
    let mut memory = Memory::default();
    for i in 0..400 {
        log.push(
            &mut memory,
            Kind::Echo,
            format!("build {i}: {}", "x".repeat(900)),
        );
    }
    assert_eq!(log.pump(&mut memory), JOBS);
    (log, memory)
}

#[test]
fn short_messages_jump_a_full_window_without_starting_more_requests() {
    let (mut log, mut memory) = behind();
    for i in 0..20 {
        log.push(&mut memory, Kind::User, format!("correction #{i:02}"));
        log.push(&mut memory, Kind::Talk, format!("answer #{i:02}"));
    }
    log.reads.set(0);
    assert_eq!(log.pump(&mut memory), 0);
    assert!(log.reads.get() <= 40);
    for i in 400..440 {
        let id = NodeId::new(0, i);
        assert!(memory.is_built(id), "missing {id:?}");
        assert_eq!(log.node(id), optchat_core::free_node_text(id, &log));
    }
    log.reads.set(0);
    assert_eq!(log.pump(&mut memory), 0);
    assert_eq!(log.reads.get(), 0, "no rescan while waiting for summaries");
    assert_eq!(memory.busy().count(), JOBS);
    let rendered = turn_input(&memory, &log, None, 0);
    for i in 0..20 {
        assert_eq!(
            rendered
                .view
                .matches(&format!("correction #{i:02}"))
                .count(),
            1
        );
    }
}

#[test]
fn recent_unbuilt_words_survive_tool_noise_with_bounded_frozen_bytes_and_full_zoom() {
    let (mut log, mut memory) = behind();
    let mut last = 0;
    for i in 0..25 {
        last = log.push(
            &mut memory,
            Kind::User,
            format!("ask-{i:02} {} end-{i:02}", "🎨".repeat(2000)),
        );
        log.push(
            &mut memory,
            Kind::Talk,
            format!("reply-{i:02} {}", "b".repeat(800)),
        );
        for _ in 0..6 {
            log.push(
                &mut memory,
                Kind::Tool,
                format!("command {}", "a".repeat(1000)),
            );
            log.push(
                &mut memory,
                Kind::Echo,
                format!("result {}", "c".repeat(1000)),
            );
        }
    }
    let imported = log.push(&mut memory, Kind::User, "private import".into());
    memory.mark_imported(imported);
    log.push(&mut memory, Kind::User, "fresh request".into());
    let input = turn_input(&memory, &log, None, 1);
    for i in 5..25 {
        assert!(input.view.contains(&format!("ask-{i:02} ")));
        assert!(input.view.contains(&format!("end-{i:02}")));
    }
    assert!(input.view.contains("reply-24"));
    assert!(!input.view.contains("ask-00"));
    assert!(!input.view.contains("private import"));
    assert!(!input.view.contains("fresh request"));
    assert_eq!(input.delta.join("").matches("fresh request").count(), 1);
    let base = optchat_core::render_view(&memory, &log);
    assert!(input.view.len() <= base.text.len() + 24 * 1024);
    assert!(zoom(&memory, &log, last, 1)
        .unwrap()
        .ends_with(&log.entries[last as usize].1));
    for id in &input.frozen.unbuilt {
        log.nodes.insert(*id, "later summary".to_owned());
    }
    assert_eq!(frozen_text(&input.frozen, &log), input.view);
    let next = turn_input(&memory, &log, Some(&input.frozen), 0);
    assert!(!next.rerendered);
    assert_eq!(next.view, input.view);
}

#[test]
fn restart_repairs_preexisting_backlog_and_keeps_the_same_frontier() {
    let (mut log, mut memory) = behind();
    let last = log.push(&mut memory, Kind::User, "new decision".into());
    let mut restored = Memory::resume(&memory.checkpoint(), memory.len(), [], VIEW, &log).unwrap();
    assert_eq!(log.pump(&mut restored), JOBS);
    let id = NodeId::new(0, last);
    assert_eq!(log.node(id).as_deref(), Some("user: new decision"));
    let frontier = log.nodes.iter().map(|(id, text)| (*id, text.len()));
    let mut again =
        Memory::resume(&restored.checkpoint(), restored.len(), frontier, VIEW, &log).unwrap();
    assert_eq!(log.pump(&mut again), JOBS);
    assert_eq!(again.checkpoint(), restored.checkpoint());
}

#[test]
fn identical_lines_in_a_tool_result_keep_the_count_and_exact_original() {
    let mut log = Log::default();
    let mut memory = Memory::default();
    let output = format!(
        "start\n{}last error: wrong target",
        "retrying build\n".repeat(200)
    );
    let id = log.push(&mut memory, Kind::Echo, output.clone());
    assert_eq!(log.pump(&mut memory), 0);
    let text = log.node(NodeId::new(0, id)).unwrap();
    assert!(text.contains("200") && text.contains("retrying build"));
    assert!(text.contains("last error: wrong target"));
    assert!(zoom(&memory, &log, id, 1).unwrap().ends_with(&output));
    // Repetition in a person's words is never normalized.
    log.push(&mut memory, Kind::User, output);
    assert_eq!(log.pump(&mut memory), 1);
}

#[test]
fn the_host_bound_precedes_request_creation_and_does_not_block_free_work() {
    let mut log = Log::default();
    let mut memory = Memory::default();
    for i in 0..90 {
        log.push(&mut memory, Kind::Echo, "blob".repeat(512));
        memory.mark_imported(i);
    }
    for _ in 0..90 {
        log.push(&mut memory, Kind::Talk, "answer".repeat(512));
    }
    let short = log.push(&mut memory, Kind::User, "urgent".into());
    let work = memory.pump_limited(&log, 4);
    assert_eq!(memory.busy().count(), 4);
    assert_eq!(
        memory.busy().filter(|id| memory.is_imported(id.i)).count(),
        1
    );
    assert!(work
        .iter()
        .any(|w| matches!(w, Work::Free { node, .. } if node.i == short)));
    let running: Vec<_> = memory.busy().copied().collect();
    // A turn starts. Let work already on the wire finish, without admitting replacements.
    for node in &running[..2] {
        memory.fail(*node);
    }
    assert!(memory.pump_limited(&log, 2).is_empty());
    assert_eq!(memory.busy().count(), 2);
    assert_eq!(memory.pump_limited(&log, 4).len(), 2);
}

#[test]
fn a_blocked_window_cannot_turn_short_tool_results_into_an_unbounded_prompt() {
    let (mut log, mut memory) = behind();
    for i in 0..20 {
        log.push(
            &mut memory,
            Kind::User,
            format!("owner-{i:02} {}", "x".repeat(850)),
        );
    }
    for i in 0..1300 {
        log.push(&mut memory, Kind::Tool, format!("{i}: {}", "z".repeat(490)));
    }
    assert_eq!(log.pump(&mut memory), 0);
    let input = turn_input(&memory, &log, None, 0);
    assert!(input.view.len() <= VIEW, "got {} bytes", input.view.len());
    assert!(optchat_core::render_view(&memory, &log).text.len() <= VIEW);
    for i in 0..20 {
        assert!(input.view.contains(&format!("owner-{i:02} ")));
    }
    assert_eq!(input.view, frozen_text(&input.frozen, &log));
    assert!(zoom(&memory, &log, 750, 1).unwrap().contains("330: z"));
}

#[test]
fn one_worker_gives_imports_a_turn_while_foreground_work_keeps_arriving() {
    let mut log = Log::default();
    let mut memory = Memory::default();
    for i in 0..10 {
        log.push(&mut memory, Kind::Echo, "log".repeat(400));
        if i < 4 {
            memory.mark_imported(i);
        }
    }
    let mut imports = Vec::new();
    for _ in 0..4 {
        let work = memory.pump_limited(&log, 1);
        let Work::Model { node } = work[0] else {
            panic!("expected one call")
        };
        imports.push(memory.is_imported(node.i));
        memory.fail(node);
    }
    assert_eq!(imports, [false, false, false, true]);
}

#[test]
fn a_legacy_view_of_unmerged_built_rows_is_capped_on_first_use() {
    let mut memory = Memory::default();
    let mut log = Log::default();
    for i in 0..1300 {
        log.push(&mut memory, Kind::Tool, format!("{i} {}", "q".repeat(490)));
        if i % 128 == 0 {
            log.pump(&mut memory);
        }
    }
    log.pump(&mut memory);
    let previous = optchat_core::Frozen {
        parts: memory.view().to_vec(),
        front: memory.len(),
        previews: vec![],
        unbuilt: vec![],
        cuts: vec![],
        starts: vec![],
    };
    assert!(frozen_text(&previous, &log).len() > 4 * VIEW);
    log.push(&mut memory, Kind::User, "new request".into());
    let input = turn_input(&memory, &log, Some(&previous), 1);
    assert!(input.rerendered && input.view.len() <= VIEW);
    assert!(input.delta.join("").contains("new request"));
    assert!(frozen_text(&previous, &log).len() > 4 * VIEW);
}

#[test]
fn free_parents_keep_the_recent_correction_and_model_requests_stay_small() {
    let mut log = Log::default();
    let mut memory = Memory::default();
    for i in 0..1300 {
        let (kind, text) = if i == 600 {
            (Kind::User, "protect this request".into())
        } else {
            (Kind::Tool, "x".repeat(235))
        };
        log.push(&mut memory, kind, text);
        log.pump(&mut memory);
    }
    let view = turn_input(&memory, &log, None, 0);
    assert!(view.view.contains("protect this request"));
    assert!(view.view.len() <= VIEW);
    let next = log.push(&mut memory, Kind::Echo, "large".repeat(1024));
    let request =
        optchat_core::compact_request(&memory, &log, NodeId::new(0, next), String::new()).unwrap();
    assert!(
        request.context.len() <= VIEW / 4,
        "{}",
        request.context.len()
    );
    assert!(request.context.contains("protect this request"));
}

#[test]
fn parked_failures_do_not_create_a_worker_for_every_ready_parent() {
    let mut log = Log::default();
    let mut memory = Memory::default();
    for _ in 0..600 {
        log.push(&mut memory, Kind::Tool, "z".repeat(490));
    }
    for _ in 0..16 {
        let work = memory.pump_limited(&log, 2);
        for one in work {
            match one {
                Work::Free { node, text } => {
                    log.nodes.insert(node, text);
                }
                Work::Model { node } => memory.park(node),
            }
        }
    }
    assert!(memory.busy().count() <= 4);
    let long = log.push(&mut memory, Kind::User, "fresh".repeat(500));
    let work = memory.pump_limited(&log, 2);
    assert!(work
        .iter()
        .any(|item| matches!(item, Work::Model {node} if node.l == 0 && node.i == long)));
    let short = log.push(&mut memory, Kind::User, "fresh".to_owned());
    let work = memory.pump_limited(&log, 2);
    assert!(work
        .iter()
        .any(|item| matches!(item,Work::Free{node,..} if node.i==short)));
}

#[test]
fn a_parked_leaf_leaves_room_for_a_new_one_and_yields_on_retry() {
    let mut log = Log::default();
    let mut memory = Memory::default();
    let mut leaves = Vec::new();
    for step in 0..3 {
        let index = log.push(
            &mut memory,
            Kind::User,
            format!("{step} {}", "fresh".repeat(500)),
        );
        let id = NodeId::new(0, index);
        if step == 2 {
            assert_eq!(memory.busy().count(), 2);
            assert!(memory.pump_limited(&log, 1).is_empty());
            memory.fail(leaves[0]);
        }
        let work = memory.pump_limited(&log, 1);
        assert!(
            work.iter()
                .any(|w| matches!(w, Work::Model { node } if *node == id)),
            "step {step}"
        );
        memory.park(id);
        leaves.push(id);
    }
    assert_eq!(memory.busy().count(), 2);
}
