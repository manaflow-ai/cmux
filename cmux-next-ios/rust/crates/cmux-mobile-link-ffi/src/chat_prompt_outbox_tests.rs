use super::*;

#[test]
fn a_prompt_sent_offline_goes_in_order_once_the_link_is_back_and_resends_after_a_loss() {
    let outbox = ChatPromptOutbox::new(10_000, 1);
    assert!(outbox.push("a".into(), "first".into(), vec![], false, 1_000, 1_000));
    assert!(outbox.push("b".into(), "second".into(), vec![], false, 1_001, 1_001));
    assert_eq!(outbox.next_request(1_002), None, "offline: queued");
    assert_eq!(outbox.unwritten(), vec!["a", "b"]);
    outbox.set_link(true, 1_002);
    let a = outbox.next_request(1_003).unwrap();
    assert_eq!(
        a,
        ChatPromptRequest { prompt_id: "a".into(), resend: false, attempt: 1, attachments: vec![] }
    );
    outbox.wrote("a".into());
    outbox.lost("a".into(), 1_004);
    outbox.set_link(false, 1_004);
    outbox.set_link(true, 1_002);
    let again = outbox.next_request(1_005).unwrap();
    assert_eq!(
        again,
        ChatPromptRequest { prompt_id: "a".into(), resend: true, attempt: 2, attachments: vec![] }
    );
    outbox.wrote("a".into());
    assert_eq!(outbox.next_request(1_005).unwrap().prompt_id, "b");
    assert_eq!(
        outbox.answered("a".into()),
        Some(ChatPromptDone {
            prompt_id: "a".into(),
            outcome: ChatPromptOutcome::Sent,
            text: "first".into(),
            attachments: vec![],
            cancel_upload_ids: vec![]
        })
    );
}

#[test]
fn the_sources_clock_drives_the_hold_and_the_look() {
    let outbox = ChatPromptOutbox::new(10_000, 1);
    outbox.push("a".into(), "hi".into(), vec![], false, 5_000, 5_000);
    assert_eq!(outbox.look("a".into(), 6_999), ChatPromptLook::Sent);
    assert_eq!(outbox.next_look_change_ms(5_000), Some(2_000));
    assert_eq!(outbox.look("a".into(), 7_000), ChatPromptLook::Retrying);
    assert_eq!(outbox.next_wake_ms(14_000), Some(1_000));
    assert!(outbox.expire(14_999).is_empty());
    assert_eq!(
        outbox.expire(15_000),
        vec![ChatPromptDone {
            prompt_id: "a".into(),
            outcome: ChatPromptOutcome::NotSent,
            text: "hi".into(),
            attachments: vec![],
            cancel_upload_ids: vec![]
        }]
    );
    assert_eq!(outbox.look("a".into(), 15_000), ChatPromptLook::Failed);
}

#[test]
fn unwritten_prompts_hand_over_with_their_taps() {
    let outbox = ChatPromptOutbox::new(10_000, 1);
    outbox.push("a".into(), "a".into(), vec![], false, 2_000, 2_000);
    outbox.push("b".into(), "b".into(), vec![], false, 2_500, 2_500);
    assert_eq!(
        outbox.drain_unwritten(),
        vec![
            ChatPromptTaken { prompt_id: "a".into(), tapped_ms: 2_000 },
            ChatPromptTaken { prompt_id: "b".into(), tapped_ms: 2_500 },
        ]
    );
    assert_eq!(outbox.pending(), 0);
}

#[test]
fn cancel_mid_upload_hands_text_and_attachments_back_at_once_with_the_upload_to_cancel() {
    let outbox = ChatPromptOutbox::new(10_000, 1);
    outbox.set_link(true, 0);
    assert!(outbox.push("a".into(), "pic".into(), vec!["x".into()], false, 0, 0));
    assert_eq!(
        outbox.cancel("a".into()),
        Some(ChatCancelStep::Returned {
            done: ChatPromptDone {
                prompt_id: "a".into(),
                outcome: ChatPromptOutcome::Cancelled,
                text: "pic".into(),
                attachments: vec![ChatAttachment { upload_id: "x".into(), state: ChatUploadState::Pending }],
                cancel_upload_ids: vec!["x".into()],
            }
        })
    );
    assert_eq!(outbox.pending(), 0);
}

#[test]
fn a_written_prompt_is_edited_as_a_new_one_and_removed_on_the_mac() {
    let outbox = ChatPromptOutbox::new(10_000, 1);
    outbox.set_link(true, 0);
    outbox.push("a".into(), "old".into(), vec!["x".into()], false, 0, 0);
    outbox.uploaded("x".into(), "/m/x".into(), 1);
    let r = outbox.next_request(1).unwrap();
    assert_eq!(
        r.attachments,
        vec![ChatUploadedAttachment { upload_id: "x".into(), mac_path: "/m/x".into() }]
    );
    outbox.wrote("a".into());
    assert_eq!(
        outbox.edit("a".into(), "a2".into(), "new".into(), vec!["x".into()], 2),
        Some(ChatEditStep::Replaced { remove_prompt_id: "a".into(), cancel_upload_ids: vec![] })
    );
    assert_eq!(outbox.next_request(2).unwrap().attachments.len(), 1, "x kept its upload");
    assert_eq!(outbox.remove_answered("a".into(), false).unwrap().outcome, ChatPromptOutcome::MaybeSent);
    assert!(!outbox.retry_now("a2".into(), 3), "a2 is being written");
}

#[test]
fn a_not_now_refusal_retries_and_a_real_one_gives_the_prompt_back() {
    assert_eq!(chat_prompt_default_hold_ms(), 30_000);
    let outbox = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 1);
    outbox.set_link(true, 1_000);
    assert!(outbox.push("a".into(), "hi".into(), vec![], false, 1_000, 1_000));
    outbox.next_request(1_000).unwrap();
    outbox.wrote("a".into());
    let busy = outbox.refusal("a".into(), None, Some("-32000".into()), Some("hub.starting".into()), 2_000);
    assert_eq!(busy, Some(ChatRefusal::Retry { attempt: 1, retry_in_ms: 1_000 }));
    assert_eq!(outbox.look("a".into(), 2_000), ChatPromptLook::Retrying);
    assert_eq!(outbox.retry_in_ms("a".into(), 2_400), Some(600));
    assert_eq!(outbox.next_request(2_999), None);
    assert!(outbox.next_request(3_000).unwrap().resend);
    outbox.wrote("a".into());
    let native = outbox.refusal("a".into(), Some("native".into()), Some("timed_out".into()), None, 40_000);
    assert_eq!(
        native,
        Some(ChatRefusal::Retry { attempt: 2, retry_in_ms: 2_000 }),
        "past 10 s, not given back"
    );
    let real = outbox.refusal("a".into(), None, None, Some("remote.full_access_required".into()), 42_000);
    let Some(ChatRefusal::Final { done }) = real else { panic!("a real refusal is final: {real:?}") };
    assert_eq!(done.outcome, ChatPromptOutcome::Refused);
    assert_eq!(done.text, "hi");
    assert_eq!(outbox.refusal("a".into(), None, None, None, 43_000), None);
}

#[test]
fn the_macs_resend_notices_change_the_look_and_a_refusal_ends_it() {
    let outbox = ChatPromptOutbox::new(30_000, 1);
    outbox.set_link(true, 1_000);
    outbox.push("a".into(), "hi".into(), vec![], false, 1_000, 1_000);
    outbox.next_request(1_000).unwrap();
    outbox.wrote("a".into());
    assert_eq!(outbox.resend_notice("a".into(), "retrying".into(), Some(4_000), 2_000), None);
    assert_eq!(outbox.look("a".into(), 2_000), ChatPromptLook::Retrying);
    assert_eq!(outbox.retry_in_ms("a".into(), 2_000), Some(4_000));
    assert_eq!(outbox.resend_notice("a".into(), "accepted".into(), None, 3_000), None);
    assert_eq!(outbox.look("a".into(), 3_000), ChatPromptLook::Sent);
    assert_eq!(outbox.resend_notice("a".into(), "weird".into(), None, 3_000), None);
    let refused = outbox.resend_notice("a".into(), "refused".into(), None, 4_000).unwrap();
    assert_eq!(refused.outcome, ChatPromptOutcome::Refused);
}
