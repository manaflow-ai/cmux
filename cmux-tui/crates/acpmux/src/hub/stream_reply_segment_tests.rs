use super::StreamState;

/// Text between turns never takes an id an earlier run of such text had, however many turns
/// come between them (cmux#48659: `-.<boot>.1` named two replies an hour apart).
#[test]
fn replies_with_no_turn_never_reuse_a_segment() {
    let mut st = StreamState::default();
    let first = st.reply_segment_for(None, Some("msg_a"), "b");
    assert_eq!(first, "-.b.1");
    assert_eq!(st.reply_segment_for(None, Some("msg_a"), "b"), first, "one message, one segment");
    assert_eq!(st.reply_segment_for(Some("t1"), Some("msg_b"), "b"), "t1.b.1");
    assert_eq!(st.reply_segment_for(Some("t1"), Some("msg_c"), "b"), "t1.b.2");
    let later = st.reply_segment_for(None, Some("msg_d"), "b");
    assert_eq!(later, "-.b.2");
    assert_ne!(later, first);
    assert_eq!(
        st.reply_segment_for(Some("t2"), Some("msg_e"), "b"),
        "t2.b.1",
        "a turn counts from 1"
    );
    assert_eq!(st.reply_segment_for(None, Some("msg_f"), "b"), "-.b.3");
}

/// A cut (`reply_segment` cleared) preserves the segment for the exact same `messageId` so an
/// interleaved tool call cannot split one message mid-word, while a different `messageId` or an
/// unnamed chunk (`None`) still starts a new segment.
#[test]
fn a_cut_reuses_segment_for_same_message_id_and_splits_different_or_unnamed() {
    let mut st = StreamState::default();
    assert_eq!(st.reply_segment_for(Some("t1"), Some("step-7642"), "b"), "t1.b.1");
    st.reply_segment = None;
    assert_eq!(st.reply_segment_for(Some("t1"), Some("step-7642"), "b"), "t1.b.1");
    st.reply_segment = None;
    assert_eq!(st.reply_segment_for(Some("t1"), Some("step-7643"), "b"), "t1.b.2");
    assert_eq!(st.reply_segment_for(Some("t1"), None, "b"), "t1.b.3");
    st.reply_segment = None;
    assert_eq!(st.reply_segment_for(Some("t1"), None, "b"), "t1.b.4");
}

#[test]
fn active_reply_stream_expires_after_window_or_usage_clear() {
    let mut st = StreamState::default();
    assert!(!st.is_reply_streaming_actively());
    st.reply_segment_for(Some("t1"), None, "b");
    st.reply_streaming_active = true;
    st.last_reply_chunk_at = Some(std::time::Instant::now());
    assert!(st.is_reply_streaming_actively());

    // Stale chunk beyond AGY_ACTIVE_STREAM_WINDOW is no longer actively streaming.
    st.last_reply_chunk_at =
        std::time::Instant::now().checked_sub(std::time::Duration::from_secs(3));
    assert!(!st.is_reply_streaming_actively());

    // Fresh chunk activates again, then clearing reply_streaming_active (usage_update) stops it.
    st.last_reply_chunk_at = Some(std::time::Instant::now());
    assert!(st.is_reply_streaming_actively());
    st.reply_streaming_active = false;
    assert!(!st.is_reply_streaming_actively());
}
