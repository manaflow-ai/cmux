use optchat_core::{
    compact_request, size_check_for, Kind, Memory, NodeId, SizeCheck, Store, NODE, TRIES,
};

fn retry(tries: &[String], room: usize) -> String {
    match size_check_for(tries, room, "original input") {
        SizeCheck::Retry(note) => note,
        other => panic!("expected a size correction, got {other:?}"),
    }
}

#[test]
fn repeated_overshoots_tighten_the_target_without_replaying_a_partial_draft() {
    let line = "user: build 42 stays in staging. "
        .repeat(20)
        .trim()
        .to_owned();
    let first = retry(std::slice::from_ref(&line), NODE);
    let second = retry(&[line.clone(), line.clone()], NODE);
    assert!(first.contains(&format!("{} bytes", line.len())));
    assert!(first.contains("512-byte limit"));
    assert!(first.contains("words"));
    assert!(!first.contains("build 42"));
    assert_ne!(first, second);
    let tries = vec![line.clone(); TRIES];
    assert_eq!(
        size_check_for(&tries, NODE, "original input"),
        SizeCheck::Accept(line)
    );
}

#[test]
fn shorter_words_cannot_relax_the_previous_word_budget() {
    let dense = "build-4938 ".repeat(60);
    let small = "go ".repeat(212);
    let first = retry(std::slice::from_ref(&dense), NODE);
    let next = retry(&[dense, small], NODE);
    let target = |text: &str| {
        text.split_once("about ")
            .and_then(|(_, t)| t.split_whitespace().next())
            .and_then(|n| n.parse::<usize>().ok())
    };
    assert!(matches!((target(&first), target(&next)), (Some(a), Some(b)) if b < a && a < 55));
}

#[test]
fn a_cut_multilingual_message_uses_the_actual_remaining_bytes() {
    let correction = retry(&["駅".repeat(200)], 450);
    assert!(correction.contains("600 bytes"));
    assert!(correction.contains("450-byte limit"));
    assert!(correction.contains("characters"));
    assert!(!correction.contains('駅'));
    let fits = "駅".repeat(150);
    assert_eq!(
        size_check_for(&["駅".repeat(200), fits.clone()], 450, "original input"),
        SizeCheck::Accept(fits)
    );
}

#[test]
fn leaf_and_merge_keep_the_complete_input_and_the_cache_prefix() {
    struct Source;
    impl Store for Source {
        fn message(&self, _: u64) -> (Kind, String) {
            (Kind::User, "αβγ".repeat(120))
        }
        fn node(&self, id: NodeId) -> Option<String> {
            Some(
                if id.i == 0 {
                    "user: use build 41"
                } else {
                    "user: correction, build 42 only"
                }
                .into(),
            )
        }
    }
    let memory = Memory::new(128_000);
    for (id, input) in [
        (NodeId::new(0, 0), format!("user: {}", "αβγ".repeat(120))),
        (
            NodeId::new(1, 0),
            "user: use build 41\nuser: correction, build 42 only".into(),
        ),
    ] {
        let request = compact_request(&memory, &Source, id, "shared".into()).unwrap();
        assert_eq!(request.system, "shared");
        assert_eq!(request.context, "<chat>\n</chat>");
        assert!(request
            .step
            .ends_with(&format!("<input>\n{input}\n</input>")));
        assert!(request.step.contains("The host checks the length"));
        assert!(!request.step.contains(optchat_core::RULER));
        assert!(request.step.contains("512 bytes"));
        if id.l > 0 {
            assert!(request.step.contains("both lines together"));
        }
    }
}
