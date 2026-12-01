use super::*;

const VM: &str =
    "The VM recovered after a restart. Re-read /tmp/cx-lanes/leo1024rd/SWARM-COMMON.txt";

#[test]
fn the_ninth_chat_of_one_identical_message_does_not_wake() {
    let mut fans = Fanouts::default();
    for n in 0..FANOUT_WAKES {
        assert!(!fans.over("gcp-codex-lane-12", VM, &format!("chat-{n}"), 1_000), "chat {n} wakes");
    }
    assert!(fans.over("gcp-codex-lane-12", VM, "chat-late", 2_000));
}

#[test]
fn a_copy_resent_to_the_same_chat_counts_once() {
    let mut fans = Fanouts::default();
    for _ in 0..(FANOUT_WAKES * 3) {
        assert!(!fans.over("s", VM, "chat-0", 1_000));
    }
}

#[test]
fn case_digits_and_spacing_do_not_make_a_new_message() {
    let mut fans = Fanouts::default();
    for n in 0..FANOUT_WAKES {
        let text = format!("Run {n} of the VM  recovered\nafter a RESTART");
        assert!(!fans.over("s", &text, &format!("chat-{n}"), 1_000));
    }
    assert!(fans.over("s", "run 99 of the vm recovered after a restart", "chat-x", 1_000));
}

#[test]
fn another_sender_or_another_text_is_its_own_fan_out() {
    let mut fans = Fanouts::default();
    for n in 0..FANOUT_WAKES {
        assert!(!fans.over("a", VM, &format!("chat-{n}"), 1_000));
    }
    assert!(!fans.over("b", VM, "chat-x", 1_000));
    assert!(!fans.over("a", "a different blocker", "chat-x", 1_000));
}

#[test]
fn the_window_ends_and_the_count_starts_again() {
    let mut fans = Fanouts::default();
    for n in 0..=FANOUT_WAKES {
        fans.over("s", VM, &format!("chat-{n}"), 1_000);
    }
    assert!(!fans.over("s", VM, "chat-new", 1_000 + FANOUT_WINDOW_MS));
}

#[test]
fn a_capped_blocker_becomes_a_named_fyi_but_fire_and_people_keep_their_class() {
    assert_eq!(
        capped_class(true, PromptClass::Block, false, false, false),
        (PromptClass::Fyi, true)
    );
    assert_eq!(
        capped_class(true, PromptClass::Question, true, true, false),
        (PromptClass::Question, true)
    );
    assert_eq!(
        capped_class(true, PromptClass::Block, false, false, true),
        (PromptClass::Block, false)
    );
    assert_eq!(
        capped_class(false, PromptClass::Block, false, false, false),
        (PromptClass::Block, false)
    );
}
