fn page_msg<'a>(
    class: PromptClass,
    from: &'a str,
    session: bool,
    text: &'a str,
) -> page_rule::Message<'a> {
    page_rule::Message {
        class,
        from,
        has_session: session,
        human: false,
        fire: false,
        title: None,
        condition: None,
        severity: None,
        text,
    }
}

/// A notice went in, or was tried: a hub with no agent refuses it at once (`notice_done`).
fn tried(session: &Session) -> bool {
    let inbox = session.inbox();
    inbox.in_flight.is_some()
        || inbox.refused_at != 0
        || inbox.items.iter().any(|i| i.noticed || i.answered.is_some())
}

fn judged(mut item: Item, folds: &page_rule::Folds, session: bool) -> Item {
    let m = page_msg(item.class, &item.from, session, &item.text);
    item.verdict = page_rule::judge(folds, &m, item.at);
    item
}

#[test]
fn the_coordinator_list_is_the_page_rule_config_by_name_or_host_slash_name() {
    assert!(page_rule::session_names(None).is_empty());
    let rule = crate::config::PageRuleConfig {
        sessions: vec![
            " cosmic-gray/claude-sr2-coord ".into(),
            "interim-coord-2".into(),
            " ".into(),
        ],
    };
    let names = page_rule::session_names(Some(&rule));
    assert!(names.contains("cosmic-gray/claude-sr2-coord"));
    assert!(names.contains("claude-sr2-coord"));
    assert!(names.contains("interim-coord-2"));
    assert!(!names.contains("claude-sr2-coord-old"));
    assert!(!names.contains(""));
}

#[test]
fn a_page_is_a_sessions_block_or_question_or_the_persons_message_and_the_rest_is_held() {
    use page_rule::Verdict::*;
    let folds = page_rule::Folds::default();
    let at = 1_000;
    for class in [PromptClass::Block, PromptClass::Question] {
        let m = page_msg(class, "lane-a", true, "blocked on review of #12");
        assert_eq!(page_rule::judge(&folds, &m, at), Some(Page), "{class:?}");
    }
    for class in [PromptClass::Result, PromptClass::Fyi] {
        let m = page_msg(class, "lane-a", true, "merged #12");
        assert_eq!(page_rule::judge(&folds, &m, at), Some(Hold), "{class:?}");
        let tagged = page_msg(class, "lane-a", true, "[taste] which icon?");
        assert_eq!(page_rule::judge(&folds, &tagged, at), Some(Page), "tagged for Leo");
        let mut human = page_msg(class, "leo", false, "status?");
        human.human = true;
        assert_eq!(page_rule::judge(&folds, &human, at), Some(Page), "from Leo");
    }
    let mut fire = page_msg(PromptClass::Fyi, "now", false, "runner label stalled");
    fire.fire = true;
    assert_eq!(page_rule::judge(&folds, &fire, at), Some(Page), "a first-seen FIRE");
    assert!(page_rule::fire_text("FIRE: base red"));
    assert!(page_rule::fire_text("[FIRE] base red"));
    assert!(!page_rule::fire_text("no fire here"));
}

/// A lane's block wakes the idle coordinator after the debounce.
#[tokio::test]
async fn a_lanes_block_wakes_a_coordinator() {
    let (hub, session) = hub_with_chat("coord-block");
    let folds = page_rule::Folds::default();
    let at = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
    let block = item("b1", "t", "lane-a", PromptClass::Block, at, "blocked on #12");
    let block = judged(block, &folds, true);
    assert_eq!(block.verdict, Some(page_rule::Verdict::Page));
    session.inbox().items.push(block);
    hub.inbox_review(&session);
    assert!(tried(&session), "the block woke it");
}

/// A status is held: no turn, only the flush timer. It goes in with the next notice (a page's),
/// one line with its thread id.
#[tokio::test]
async fn a_status_is_held_and_then_delivered_on_the_next_turn() {
    let (hub, session) = hub_with_chat("coord-status");
    let folds = page_rule::Folds::default();
    let at = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
    // A report from a lane, which wakes a chat without the rule.
    let mut status =
        item("s1", "from:lane-a/pr:9", "lane-a", PromptClass::Result, at, "PR #9 is green");
    status.report = true;
    assert!(wakes(&session.meta(), &status), "it wakes without the rule");
    let status = judged(status, &folds, true);
    assert_eq!(status.verdict, Some(page_rule::Verdict::Hold));
    session.inbox().items.push(status);
    hub.inbox_review(&session);
    assert!(!tried(&session), "held: no turn");
    assert!(session.inbox().timer.is_some(), "the flush is timed");

    let block =
        judged(item("b1", "t2", "lane-b", PromptClass::Block, at, "need a merge"), &folds, true);
    session.inbox().items.push(block);
    {
        let inbox = session.inbox();
        let new: Vec<&Item> = inbox.items.iter().filter(|i| !i.noticed).collect();
        let (text, _) = render(&new);
        assert!(
            text.contains("PR #9 is green (thread from:lane-a/pr:9)"),
            "the held status leads the next notice as one line with its thread id: {text}"
        );
    }
    hub.inbox_review(&session);
    assert!(tried(&session), "the page brings the next turn");
}

/// A held status wakes the chat by itself at the flush, under the 20-minute ceiling.
#[tokio::test]
async fn a_held_status_wakes_the_chat_by_itself_within_twenty_minutes() {
    const { assert!(FLUSH_MS <= 20 * 60 * 1000) };
    let (hub, session) = hub_with_chat("coord-ceiling");
    let folds = page_rule::Folds::default();
    let at = now_ms().saturating_sub(FLUSH_MS + 1);
    let status =
        judged(item("s1", "t", "lane-a", PromptClass::Fyi, at, "still building"), &folds, true);
    assert_eq!(status.verdict, Some(page_rule::Verdict::Hold));
    session.inbox().items.push(status);
    hub.inbox_review(&session);
    assert!(tried(&session), "the ceiling woke it");
}

/// A program's identical FIRE folds: the first pages, repeats fold and count (and start no
/// flush of their own), an hour after the last page it pages again, and changed text is a new
/// page. Six hours unseen, it is forgotten.
#[tokio::test]
async fn an_identical_program_fire_folds_and_repages_after_an_hour() {
    use page_rule::{REPAGE_MS, Verdict::*};
    let mut folds = page_rule::Folds::default();
    let mut fire = page_msg(PromptClass::Block, "lane-cap-watch", false, "FIRE: lane cap reached");
    fire.fire = true;
    let t0 = 10_000_000;
    let at = |t: u64, folds: &mut page_rule::Folds, m: &page_rule::Message<'_>| {
        let v = page_rule::judge(folds, m, t).unwrap();
        page_rule::record(folds, m, v, t);
        v
    };
    assert_eq!(at(t0, &mut folds, &fire), Page, "first seen");
    assert_eq!(at(t0 + 5 * 60_000, &mut folds, &fire), Fold);
    assert_eq!(at(t0 + 30 * 60_000, &mut folds, &fire), Fold);
    assert_eq!(folds.folded(&fire), 2, "repeats count");
    let mut changed =
        page_msg(PromptClass::Block, "lane-cap-watch", false, "FIRE: lane cap reached (12/12)");
    changed.fire = true;
    assert_eq!(at(t0 + 31 * 60_000, &mut folds, &changed), Page, "changed text is a new page");
    assert_eq!(at(t0 + REPAGE_MS, &mut folds, &fire), Page, "hourly repage while it stands");
    assert_eq!(at(t0 + REPAGE_MS + 60_000, &mut folds, &fire), Fold);
    let later = t0 + REPAGE_MS + 60_000 + page_rule::FOLD_MS;
    assert_eq!(at(later, &mut folds, &fire), Page, "six hours unseen: forgotten");
    // A lane's identical block never folds.
    let lane = page_msg(PromptClass::Block, "lane-a", true, "blocked");
    assert_eq!(at(t0, &mut folds, &lane), Page);
    assert_eq!(at(t0 + 1, &mut folds, &lane), Page);

    // In an idle chat, folded repeats alone start no turn and no flush: they go with the next
    // notice.
    let (hub, session) = hub_with_chat("coord-fold");
    let old = now_ms().saturating_sub(FLUSH_MS + 1);
    let mut repeat = item("f2", "now", "now", PromptClass::Block, old, "FIRE: lane cap reached");
    repeat.verdict = Some(Fold);
    session.inbox().items.push(repeat);
    hub.inbox_review(&session);
    assert!(!tried(&session), "a folded repeat wakes no one");
    assert!(session.inbox().timer.is_none(), "nor starts a flush");
    let inbox = session.inbox();
    let new: Vec<&Item> = inbox.items.iter().collect();
    assert!(!render(&new).0.contains("[blocker]"), "a fold is no blocker again");
}

#[test]
fn runner_var_fires_fold_by_condition_and_humans_always_page() {
    use page_rule::Verdict::*;

    let mut folds = page_rule::Folds::default();
    let mut notices = Vec::new();
    for (n, body) in [
        "FIRE: runner cmux-linux-1 is offline",
        "FIRE: runner cmux-linux-2 is offline",
        "FIRE: runner cmux-linux-3 is offline",
        "FIRE: runner cmux-linux-1 still offline (12m)",
        "FIRE: runner cmux-linux-2 still offline (13m)",
    ]
    .into_iter()
    .enumerate()
    {
        let mut message = page_msg(PromptClass::Block, "now_runner_vars", false, body);
        message.fire = true;
        message.title = Some("Dead CI runners");
        message.condition = Some("cmux-linux-1, cmux-linux-2, cmux-linux-3");
        message.severity = Some("fire");
        notices.push(message);
        let message = notices.last().unwrap();
        let verdict = page_rule::judge(&folds, message, 10_000 + n as u64);
        assert_eq!(verdict, Some(if n == 0 { Page } else { Fold }), "{body}");
        page_rule::record(&mut folds, message, verdict.unwrap(), 10_000 + n as u64);
    }

    let mut leo =
        page_msg(PromptClass::Block, "Leo", false, "FIRE: runner cmux-linux-1 is offline");
    leo.fire = true;
    leo.human = true;
    leo.title = Some("Dead CI runners");
    leo.condition = Some("cmux-linux-1, cmux-linux-2, cmux-linux-3");
    leo.severity = Some("fire");
    assert_eq!(page_rule::judge(&folds, &leo, 20_000), Some(Page));
    assert_eq!(page_rule::judge(&folds, &leo, 20_001), Some(Page));
}

#[test]
fn acknowledged_condition_stays_quiet_until_clear_and_return_or_new_cause() {
    use page_rule::Verdict::*;

    let mut fire = page_msg(PromptClass::Block, "now_runner_vars", false, "FIRE: runners offline");
    fire.fire = true;
    fire.title = Some("Dead CI runners");
    fire.condition = Some("cmux-linux-1, cmux-linux-2");
    fire.severity = Some("fire");
    let ack = InboxAck {
        condition: page_rule::condition_key(&fire),
        actor: "coord".into(),
        why: Some("seen and owned".into()),
        at: 1,
        severity: page_rule::severity_rank(&fire),
        causes: page_rule::causes(&fire),
    };

    let (verdict, clear) = page_rule::apply_ack(&ack, &fire, Some(Page));
    assert_eq!(verdict, Some(Fold), "an acknowledged FIRE stays quiet");
    assert!(!clear);

    let mut clear_notice = fire;
    clear_notice.fire = false;
    clear_notice.severity = Some("info");
    let (verdict, clear) = page_rule::apply_ack(&ack, &clear_notice, Some(Hold));
    assert_eq!(verdict, Some(Hold));
    assert!(clear, "a clear removes the acknowledgement");
    assert_eq!(page_rule::judge(&page_rule::Folds::default(), &fire, 10), Some(Page));

    let mut new_cause = fire;
    new_cause.condition = Some("cmux-linux-1, cmux-linux-2, cmux-linux-3");
    let (verdict, clear) = page_rule::apply_ack(&ack, &new_cause, Some(Page));
    assert_eq!(verdict, Some(Page));
    assert!(!clear, "a new dead runner is a new cause");

    let mut raised = fire;
    let warn_ack = InboxAck { severity: 1, ..ack };
    raised.severity = Some("fire");
    let (verdict, clear) = page_rule::apply_ack(&warn_ack, &raised, Some(Page));
    assert_eq!(verdict, Some(Page));
    assert!(!clear, "a severity rise pages again");
}

/// Fail open: what the rule cannot read has no verdict, and wakes as before the rule.
#[tokio::test]
async fn an_unreadable_message_fails_open() {
    let folds = page_rule::Folds::default();
    for (from, text) in [("", "blocked"), ("lane-a", "   ")] {
        let m = page_msg(PromptClass::Block, from, true, text);
        assert_eq!(page_rule::judge(&folds, &m, 1), None, "{from:?} {text:?}");
    }
    let (hub, session) = hub_with_chat("coord-unreadable");
    let at = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
    let block = judged(item("b1", "t", "", PromptClass::Block, at, "blocked"), &folds, true);
    assert_eq!(block.verdict, None);
    session.inbox().items.push(block);
    hub.inbox_review(&session);
    assert!(tried(&session), "delivered as today");
}

/// Deadlines (`hub/inbox.rs` module docs): an idle chat is not woken before a held message's
/// deadline, only by it. A result from a session that neither started it nor gave it work, and
/// an FYI, both 10 minutes old, wait (a timer armed, no turn); once the result is 15 minutes old
/// one notice brings both. Leo, 2026-11-25: "is there a timeout where it can always check again
/// at some point".
#[tokio::test]
async fn an_idle_chat_is_woken_by_a_held_messages_deadline_and_not_before() {
    use crate::prompt_class::{FYI_DEADLINE_MS, RESULT_DEADLINE_MS};
    let (hub, session) = hub_with_chat("lane-deadline");
    let ten = now_ms().saturating_sub(10 * 60 * 1000);
    session.inbox().items.push(item("f1", "t", "tool", PromptClass::Fyi, ten, "fyi"));
    session.inbox().items.push(item("r1", "t", "other", PromptClass::Result, ten, "done"));
    hub.inbox_review(&session);
    assert!(!tried(&session), "before the deadline: no turn");
    assert!(session.inbox().timer.is_some(), "the deadline is timed");
    session.inbox().items[1].at = now_ms().saturating_sub(RESULT_DEADLINE_MS + 1);
    hub.inbox_review(&session);
    assert_eq!(
        carried(&session),
        Some(vec!["f1".to_owned(), "r1".to_owned()]),
        "the result's deadline wakes it, and one notice brings both"
    );

    // An FYI alone waits its 60 minutes, and `--within` tightens that.
    let (hub, session) = hub_with_chat("lane-deadline-fyi");
    let mut fyi =
        item("f2", "t", "tool", PromptClass::Fyi, now_ms().saturating_sub(FLUSH_MS + 1), "fyi");
    session.inbox().items.push(item(
        "f3",
        "t",
        "tool",
        PromptClass::Fyi,
        now_ms().saturating_sub(FYI_DEADLINE_MS - 60_000),
        "fyi",
    ));
    hub.inbox_review(&session);
    assert!(!tried(&session), "59 minutes is inside an FYI's deadline");
    fyi.within = Some(5 * 60 * 1000);
    session.inbox().items.push(fyi);
    hub.inbox_review(&session);
    assert!(tried(&session), "a --within 5m FYI 15 minutes old is past its deadline");
}

/// The receiver sits idle on a background wait that never ends (a hung CI wait, nothing to end
/// its turn or start one): the held result is still delivered by the timer the inbox armed for
/// its deadline, with no review, send or turn to prompt it.
#[tokio::test]
async fn a_held_result_is_delivered_at_its_deadline_while_the_receivers_wait_hangs() {
    use crate::prompt_class::RESULT_DEADLINE_MS;
    let (hub, session) = hub_with_chat("lane-hung-wait");
    // Due 300 ms from now.
    let at = now_ms().saturating_sub(RESULT_DEADLINE_MS - 300);
    session.inbox().items.push(item("r1", "t", "other", PromptClass::Result, at, "PR #1 green"));
    session.inbox().items.push(item("f1", "t", "tool", PromptClass::Fyi, now_ms(), "fyi"));
    hub.inbox_review(&session);
    assert!(!tried(&session), "not yet due");
    let hung_wait = std::future::pending::<()>();
    let delivered = async {
        loop {
            if let Some(ids) = carried(&session) {
                assert_eq!(ids, ["f1", "r1"], "one notice carries both");
                break;
            }
            if tried(&session) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    };
    tokio::select! {
        () = hung_wait => unreachable!(),
        () = delivered => {}
        () = tokio::time::sleep(std::time::Duration::from_secs(5)) => {
            panic!("the deadline timer never delivered the held result")
        }
    }
}

// ---- inbox_fold.rs: the fold, the archive, and a thread read at 10k threads ----

fn notice_text(src: &str, level: &str, body: &str) -> String {
    format!("[notice from {src} on cmux16 \u{b7} {level}] {body}")
}

/// One `ws-check-coverage` FIRE names eight PRs; it opened a thread per first PR it named.
/// Same source and kind is one thread now, whichever PR leads its first line.
#[test]
fn a_notice_of_one_source_and_kind_is_one_thread_whatever_pull_request_it_names() {
    let a =
        notice_text("ws-check-coverage", "FIRE", "8 open PR head(s): #9423 7ace (62 min), #10349");
    let b = notice_text("ws-check-coverage", "FIRE", "8 open PR head(s): #9898 ca09 (60 min)");
    let warn = notice_text("ws-check-coverage", "WARN", "#9898 slow");
    let key = |t: &str| thread_key(None, "cmux16/ws-check-coverage", t);
    assert_eq!(key(&a), "from:cmux16/ws-check-coverage/fire");
    assert_eq!(key(&a), key(&b));
    assert_ne!(key(&a), key(&warn), "another kind is another thread");
    // A message that is no notice keeps its pull request thread.
    assert_eq!(key("merged #27133"), "from:cmux16/ws-check-coverage/pr:27133");
    // A thread journaled before the fold reads as the new one.
    assert_eq!(
        fold::refolded("from:cmux16/ws-check-coverage/pr:9423".into(), &a),
        "from:cmux16/ws-check-coverage/fire"
    );
    assert_eq!(fold::refolded("pr:7".into(), &a), "pr:7");
    assert_eq!(fold::refolded("from:lane-a/pr:7".into(), "plain words #7"), "from:lane-a/pr:7");
}

#[test]
fn a_new_notice_folds_the_older_ones_of_its_thread_and_the_thread_counts_them() {
    let thread = "from:src/fire";
    let mut inbox = Inbox::default();
    for n in 0..6u64 {
        inbox.items.push(item(
            &format!("n-{n}"),
            thread,
            "src",
            PromptClass::Fyi,
            100 + n,
            &notice_text("src", "FIRE", &format!("state {n}")),
        ));
    }
    // A person's message, a carried notice and a waited-on notice in the same thread stay.
    inbox.items.push(item("person", thread, "leo", PromptClass::Result, 50, "do this"));
    inbox.items[1].asker = Some("someone".into());
    inbox.in_flight = Some(("notice".into(), vec!["n-2".into()]));
    inbox.items.push(item("other", "from:x", "x", PromptClass::Fyi, 1, "keep"));
    let gone = fold::fold_thread(&mut inbox, thread);
    let left: Vec<&str> = inbox.items.iter().map(|i| i.prompt_id.as_str()).collect();
    assert_eq!(left, ["n-1", "n-2", "n-5", "person", "other"]);
    assert_eq!(gone, 3);
    assert_eq!(inbox.folded.get(thread), Some(&3));
    assert!(inbox.trimmed.contains("n-0"), "a resend of a folded one answers from the log");
    // The restore's pass folds the same.
    let mut again = Inbox::default();
    for n in 0..6u64 {
        again.items.push(item(
            &format!("n-{n}"),
            thread,
            "src",
            PromptClass::Fyi,
            100 + n,
            &notice_text("src", "FIRE", "s"),
        ));
    }
    assert_eq!(fold::fold_all(&mut again), 5);
    assert_eq!(again.items.len(), 1);
    assert_eq!(again.items[0].prompt_id, "n-5");
}

#[test]
fn a_read_message_past_the_cutoff_goes_to_the_archive_and_a_thread_read_finds_it() {
    let dir = tempfile::tempdir().unwrap();
    let day = 24 * 60 * 60 * 1000u64;
    let now = 100 * day;
    let mut inbox = Inbox::default();
    let mut old_read = item("old-read", "t-old", "a", PromptClass::Fyi, now - 10 * day, "old");
    (old_read.read, old_read.noticed) = (true, true);
    let mut old_unread =
        item("old-unread", "t-old", "a", PromptClass::Fyi, now - 10 * day, "unread");
    old_unread.noticed = true;
    let mut old_person =
        item("old-fire", "t-fire", "a", PromptClass::Block, now - 10 * day, "your call");
    (old_person.read, old_person.noticed) = (true, true);
    let mut young = item("young", "t-old", "a", PromptClass::Fyi, now - day, "young");
    (young.read, young.noticed) = (true, true);
    inbox.items = vec![old_read, old_unread, old_person, young];
    let n = fold::age_out(&mut inbox, now, fold::ARCHIVE_AGE_MS);
    let left: Vec<&str> = inbox.items.iter().map(|i| i.prompt_id.as_str()).collect();
    assert_eq!(n, 1, "only the read, aged one with no person behind it");
    assert!(left.contains(&"old-unread") && left.contains(&"young") && left.contains(&"old-fire"));
    assert!(inbox.archived_threads.contains("t-old"));
    let lines = std::mem::take(&mut inbox.archive_pending);
    fold::append_archive(dir.path(), &lines).unwrap();
    fold::append_archive(dir.path(), &lines).unwrap(); // idempotent by prompt id
    let read = fold::archived_thread(dir.path(), "t-old");
    assert_eq!(read.len(), 1);
    assert_eq!(read[0]["promptId"], "old-read");
    assert_eq!(read[0]["text"], "old");
    assert!(fold::archived_thread(dir.path(), "t-none").is_empty());
}

/// A coordinator's inbox at 10k threads: the list and one thread read stay under 200 ms.
#[tokio::test]
async fn a_thread_read_at_ten_thousand_threads_takes_under_200_ms() {
    let (hub, session) = hub_with_chat("ten-k");
    {
        let mut inbox = session.inbox();
        for n in 0..10_000u64 {
            for m in 0..2u64 {
                let mut i = item(
                    &format!("m-{n}-{m}"),
                    &format!("from:src-{n}/pr:{n}"),
                    "src",
                    PromptClass::Fyi,
                    1_000 + n * 2 + m,
                    &format!("message {n} {m}"),
                );
                (i.noticed, i.read) = (true, m == 0);
                inbox.items.push(i);
            }
        }
    }
    let t = std::time::Instant::now();
    let thread = hub.inbox_thread_whole(&session, "from:src-777/pr:777", false).unwrap();
    let read_ms = t.elapsed().as_millis();
    assert_eq!(thread["messages"].as_array().unwrap().len(), 2);
    let t = std::time::Instant::now();
    let whole = hub.inbox_threads(&session);
    let whole_ms = t.elapsed().as_millis();
    assert_eq!(whole["threads"].as_array().unwrap().len(), 10_000);
    let t = std::time::Instant::now();
    let list = hub.inbox_threads_page(&session, Some(50), None);
    let list_ms = t.elapsed().as_millis();
    assert_eq!(list["threads"].as_array().unwrap().len(), 50);
    assert_eq!(list["total"], 10_000);
    let cursor = list["more"].as_u64().expect("a full page names the next");
    let next = hub.inbox_threads_page(&session, Some(50), Some(cursor));
    assert_eq!(next["threads"].as_array().unwrap().len(), 50);
    assert!(next["threads"][0]["newestAt"].as_u64().unwrap() < cursor);
    eprintln!(
        "INBOX10K after: thread read {read_ms} ms, whole list {whole_ms} ms, list page {list_ms} ms"
    );
    assert!(read_ms < 200, "thread read {read_ms} ms");
    assert!(list_ms < 200, "list page {list_ms} ms");
}

/// A notice relayed as text (the lane-gh broker, no notice provenance) is read in Rust
/// (`notice_read.rs`): its thread part names the detector, its severity and its title, and
/// counts the repeats of its condition, "×2, last …" (Leo, 2026-11-25: "how can we improve this?").
#[test]
fn a_relayed_notice_reads_as_its_detector_and_counts_its_condition() {
    let relayed = |n: &str, queued: u32| {
        format!(
            "[message {n}x from cmux-cp-1/now (an agent, not Leo), relayed by the lane-gh broker; its text ends at \"[end of message {n}x]\"]\n\
             [notice from now on cmux-cp-1 · FIRE] Runner label stalled: trusted xcode-26.6, {queued} queued\n\
             [end of message {n}x]"
        )
    };
    let notice = |id: &str, at: u64, text: &str| {
        let mut i = item(id, "topic:host/cmux-cp-1", "cmux-cp-1", PromptClass::Result, at, text);
        i.tool_notice = notice_of(None, text);
        i
    };
    let other = "[notice from now on cmux-cp-1 · WARN] Disk 91% on vm-3";
    let items = [
        notice("a", 1_000, &relayed("aaaa", 9)),
        notice("b", 2_000, other),
        notice("c", 3_000, &relayed("cccc", 12)),
    ];
    assert_eq!(items[0].tool_notice.as_ref().unwrap()["severity"], "fire");
    let refs: Vec<&Item> = items.iter().collect();
    let (_, parts) = render(&refs);
    let part = &parts[0];
    assert_eq!(part["notice"]["sender"], "now", "{part}");
    assert_eq!(part["notice"]["severity"], "fire");
    assert_eq!(part["notice"]["title"], "Runner label stalled: trusted xcode-26.6, 12 queued");
    assert_eq!(part["notice"]["host"], "cmux-cp-1");
    assert_eq!(part["notice"]["repeats"], 2, "the disk notice is another condition");
    assert_eq!(part["notice"]["lastAt"], 3_000);
    // A plain message reads no notice.
    assert_eq!(notice_of(None, "merged #12"), None);
    let plain = item("m", "from:lane-a", "lane-a", PromptClass::Result, 1, "merged");
    let (_, parts) = render(&[&plain]);
    assert!(parts[0].get("notice").is_none());
}

/// A repeat of one condition folds whatever its counts say now; another condition pages.
#[test]
fn a_notice_repeat_folds_by_its_condition() {
    use page_rule::Verdict::*;
    let mut folds = page_rule::Folds::default();
    let msg = |title: &'static str| {
        let mut m = page_msg(PromptClass::Result, "cmux-cp-1", false, title);
        m.fire = true;
        m.title = Some(title);
        m
    };
    let t0 = 10_000_000;
    let mut at = |t: u64, m: &page_rule::Message<'_>| {
        let v = page_rule::judge(&folds, m, t).unwrap();
        page_rule::record(&mut folds, m, v, t);
        v
    };
    assert_eq!(at(t0, &msg("Runner label stalled: trusted xcode-26.6, 9 queued")), Page);
    assert_eq!(at(t0 + 60_000, &msg("Runner label stalled: trusted xcode-26.6, 12 queued")), Fold);
    assert_eq!(at(t0 + 120_000, &msg("Runner label stalled: trusted linux-x64, 3 queued")), Page);
}

#[test]
fn the_ls_row_counts_new_messages_past_their_deadline_and_names_the_soonest() {
    let min = 60 * 1000;
    let fyi = item("p1", "t", "a", PromptClass::Fyi, 0, "x");
    let mut seen = item("p2", "t", "a", PromptClass::Result, 0, "x");
    seen.noticed = true;
    let result = item("p3", "t", "a", PromptClass::Result, 50 * min, "x");
    let soonest = fyi.due().min(result.due());
    let items = vec![fyi, seen, result];
    // At 61 min: the fyi (60 min) is past due, the result sent at 50 min (15 min) is not, and
    // the noticed one counts for neither.
    let (overdue, due_at) = deadline_counts(&items, 61 * min, |_| false);
    assert_eq!(overdue, 1);
    assert_eq!(due_at, Some(soonest));
    assert_eq!(deadline_counts(&[], 61 * min, |_| false), (0, None));
}

/// A warm idle chat holds a report for [`WARM_HOLD_MS`] so what else comes goes in with it as one
/// turn; a blocker, a fire notice and a message from its delegator still wake after the 2 s
/// burst window, and a held report wakes the chat once it is [`WARM_HOLD_MS`] old. Leo,
/// 2026-11-26: "us not getting swamped by our own wake-ups, our own tool calls".
#[tokio::test]
async fn a_warm_idle_chat_holds_a_report_for_company_and_blockers_still_wake() {
    let burst = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
    let (hub, session) = hub_with_chat("lane-warm-hold");
    let mut report = item("r1", "pr:9", "lane-a", PromptClass::Result, burst, "PR #9 merged");
    report.report = true;
    report.from_session = Some("lane-a".into());
    assert!(wakes(&session.meta(), &report) && holds_wake(&session.meta(), &report));
    session.inbox().items.push(report);
    hub.inbox_review(&session);
    assert!(!tried(&session), "a report past the burst window waits for company");
    assert!(session.inbox().timer.is_some(), "its hold is timed");
    // A second report meanwhile joins it; once the oldest is WARM_HOLD_MS old one notice brings both.
    let mut second = item("r2", "pr:10", "lane-b", PromptClass::Result, now_ms(), "PR #10 merged");
    second.report = true;
    session.inbox().items.push(second);
    session.inbox().items[0].at = now_ms().saturating_sub(WARM_HOLD_MS + 1);
    hub.inbox_review(&session);
    assert_eq!(
        carried(&session),
        Some(vec!["r1".to_owned(), "r2".to_owned()]),
        "one turn for both"
    );

    // A blocker beside a held report brings it after the burst window.
    let (hub, session) = hub_with_chat("lane-warm-hold-blocker");
    let mut report = item("r3", "pr:11", "lane-a", PromptClass::Result, burst, "PR #11 merged");
    report.report = true;
    session.inbox().items.push(report);
    session.inbox().items.push(item("b1", "t", "lane-c", PromptClass::Block, burst, "blocked"));
    hub.inbox_review(&session);
    assert!(tried(&session), "a blocker wakes at once, the report with it");

    // The hold ends by the prompt cache's expiry: a small chat whose cache already lapsed (no
    // cold batch under `MIN_BATCH_TOKENS`) wakes after the burst window, as before.
    let (hub, session) = hub_with_chat("lane-warm-hold-expired");
    session.meta.lock().unwrap().usage = Some(
        json!({"sessionUpdate": "usage_update", "used": 1_000,
        "size": 1_000_000, "_meta": {"acpmux": {"cacheExpiresAt": now_ms().saturating_sub(1_000)}}}),
    );
    let mut report = item("r4", "pr:12", "lane-a", PromptClass::Result, burst, "PR #12 merged");
    report.report = true;
    session.inbox().items.push(report);
    hub.inbox_review(&session);
    assert!(tried(&session), "no hold past the cache's expiry");

    // The delegator's message is the chat's next step: no hold.
    let (hub, session) = hub_with_chat("lane-warm-hold-delegator");
    session.meta.lock().unwrap().delegator = Some("coord".into());
    let mut next = item("d1", "t", "coord", PromptClass::Result, burst, "do this next");
    next.from_session = Some("coord".into());
    assert!(!holds_wake(&session.meta(), &next));
    session.inbox().items.push(next);
    hub.inbox_review(&session);
    assert!(tried(&session), "the delegator's message wakes after the burst window");
}

#[test]
fn only_a_result_that_is_no_next_step_holds() {
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s", "name": "lane", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    meta.turn_count = 3;
    let report_item = || {
        let mut r = item("p", "t", "x", PromptClass::Result, 0, "");
        r.report = true;
        r
    };
    let report = report_item();
    assert!(holds_wake(&meta, &report), "a report");
    let mut fire = report_item();
    fire.fire = true;
    assert!(!holds_wake(&meta, &fire), "a fire notice");
    let mut waited = report_item();
    waited.waited = true;
    assert!(!holds_wake(&meta, &waited), "a message that waited for this machine");
    let mut paged = report_item();
    paged.verdict = Some(page_rule::Verdict::Page);
    assert!(!holds_wake(&meta, &paged), "a coordinator's page");
    for class in [PromptClass::Block, PromptClass::Question, PromptClass::Fyi] {
        let mut other = report_item();
        other.class = class;
        assert!(!holds_wake(&meta, &other), "{class:?}");
    }
    meta.turn_count = 0;
    assert!(!holds_wake(&meta, &report), "a chat's first work");
}

#[tokio::test]
async fn explicit_gather_fyi_preserves_off_warm_ordinary_and_urgent_handling() {
    let now = now_ms();
    for (name, enabled, warm, gather) in [
        ("gather-off", false, false, true),
        ("gather-warm", true, true, true),
        ("ordinary-fyi", true, false, false),
        ("gather-urgent", true, false, true),
    ] {
        super::cold_wake::KNOBS_FOR_TEST.with(|k| {
            k.set(Some(super::cold_wake::Knobs {
                enabled,
                compact: false,
                compact_above: super::cold_wake::DEFAULT_COMPACT_ABOVE_TOKENS,
            }))
        });
        let (hub, session) = hub_with_chat(name);
        {
            let mut meta = session.meta.lock().unwrap();
            let expires = if warm { now + 60 * 60_000 } else { now - 40 * 60_000 };
            meta.usage = Some(json!({"used": 200_000,
                "_meta": {"acpmux": {"cacheExpiresAt": expires}}}));
            meta.last_turn = Some(json!({"turnId": "previous", "endedAt": expires - 300_000}));
        }
        let mut fyi = item("fyi", "bridge", "slack-listen", PromptClass::Fyi, now, "update");
        fyi.gather = gather;
        session.inbox().items.push(fyi);
        hub.inbox_review(&session);
        assert!(!tried(&session));
        if name == "gather-urgent" {
            assert!(session.cold_batch.lock().unwrap().is_some());
            session.inbox().items.push(item(
                "urgent",
                "bridge",
                "agent-forum",
                PromptClass::Question,
                now.saturating_sub(WAKE_DEBOUNCE_MS + 1),
                "which?",
            ));
            hub.inbox_review(&session);
            assert_eq!(carried(&session), Some(vec!["fyi".into(), "urgent".into()]));
        } else {
            assert!(session.cold_batch.lock().unwrap().is_none(), "{name}");
            assert!(session.inbox().timer.is_some(), "ordinary deadline remains armed: {name}");
        }
    }
    super::cold_wake::KNOBS_FOR_TEST.with(|k| k.set(None));
}

#[tokio::test]
async fn gathered_fyi_keeps_open_deadline_after_compaction_warms_metadata() {
    super::cold_wake::KNOBS_FOR_TEST.with(|k| {
        k.set(Some(super::cold_wake::Knobs {
            enabled: true,
            compact: false,
            compact_above: super::cold_wake::DEFAULT_COMPACT_ABOVE_TOKENS,
        }))
    });
    let (hub, session) = hub_with_chat("gather-compacted");
    let now = now_ms();
    {
        let mut meta = session.meta.lock().unwrap();
        meta.usage = Some(json!({"used": 200_000,
            "_meta": {"acpmux": {"cacheExpiresAt": now - 40 * 60_000}}}));
        meta.last_turn = Some(json!({"endedAt": now - 45 * 60_000}));
    }
    let mut fyi = item("gather", "bridge", "slack-listen", PromptClass::Fyi, now, "update");
    fyi.gather = true;
    session.inbox().items.push(fyi);
    hub.inbox_review(&session);
    let due = session.cold_batch.lock().unwrap().expect("open batch").due;
    // Even at the deadline, no notice may steer into the batch's own compaction.
    let compact_prompt = format!("{}test", super::cold_wake::COMPACT_ID_PREFIX);
    *session.turn.lock().unwrap() = Some(TurnInfo::prompted(
        "test",
        "/compact",
        "compact-turn",
        &compact_prompt,
        Control::Local,
    ));
    session.steering.store(true, Ordering::SeqCst);
    hub.cold_batch_turn_started(&session);
    session.cold_batch.lock().unwrap().as_mut().unwrap().due = now_ms().saturating_sub(1);
    hub.inbox_review(&session);
    assert!(!tried(&session), "the compaction must complete before gathered delivery");
    assert!(session.cold_batch.lock().unwrap().is_some(), "compaction retains the batch");
    *session.turn.lock().unwrap() = None;
    session.cold_batch.lock().unwrap().as_mut().unwrap().due = due;
    // Completing compaction updates last_turn and makes cache_expires_at warm.
    session.meta.lock().unwrap().last_turn = Some(json!({"endedAt": now_ms()}));
    assert!(super::cold_wake::coldness(&session.meta(), now_ms()).is_none());
    hub.inbox_review(&session);
    assert_eq!(session.cold_batch.lock().unwrap().unwrap().due, due);
    assert!(!tried(&session), "compaction cannot flush the pending FYI early");
    session.cold_batch.lock().unwrap().as_mut().unwrap().due = now_ms().saturating_sub(1);
    hub.inbox_review(&session);
    assert_eq!(
        carried(&session),
        Some(vec!["gather".into()]),
        "newly warm metadata cannot strand an open batch at the ordinary FYI deadline"
    );
    super::cold_wake::KNOBS_FOR_TEST.with(|k| k.set(None));
}

#[tokio::test]
async fn gathered_fyi_keeps_page_and_surge_holds() {
    super::cold_wake::KNOBS_FOR_TEST.with(|k| {
        k.set(Some(super::cold_wake::Knobs {
            enabled: true,
            compact: false,
            compact_above: super::cold_wake::DEFAULT_COMPACT_ABOVE_TOKENS,
        }))
    });
    for (name, verdict, surge) in [
        ("gather-page-hold", Some(page_rule::Verdict::Hold), false),
        ("gather-page-fold", Some(page_rule::Verdict::Fold), false),
        ("gather-surge-hold", None, true),
    ] {
        let (hub, session) = hub_with_chat(name);
        let now = now_ms();
        {
            let mut meta = session.meta.lock().unwrap();
            meta.usage = Some(json!({"used": 200_000,
                "_meta": {"acpmux": {"cacheExpiresAt": now - 40 * 60_000}}}));
            meta.last_turn = Some(json!({"endedAt": now - 45 * 60_000}));
        }
        let mut fyi = item("held", "bridge", "agent-forum", PromptClass::Fyi, now, "update");
        fyi.gather = true;
        fyi.verdict = verdict;
        fyi.surge_held = surge;
        session.inbox().items.push(fyi);
        hub.inbox_review(&session);
        assert!(session.cold_batch.lock().unwrap().is_none(), "{name}");
        assert!(!tried(&session), "{name}");
    }
    super::cold_wake::KNOBS_FOR_TEST.with(|k| k.set(None));
}

/// An FYI its sender named (`--class fyi`) wakes nobody even when a peer's outbox resent it or
/// an ssh carry brought it (`notice_waited`): before, every such resend was marked waited and
/// woke the idle chat, 124 of 252 co-owner notes a day on one lane host. An unclassed message
/// that waited still wakes (#55196).
#[tokio::test]
async fn a_named_fyi_that_waited_does_not_wake_an_idle_chat() {
    let (hub, session) = hub_with_chat("fyi-waited");
    for (id, given, wakes_expected) in [("named-fyi", true, false), ("unclassed", false, true)] {
        let blocks = [json!({"type": "text", "text": id})];
        let mut provenance = crate::prompt_provenance::named_sender("lane-co-owner", &session.id);
        provenance.set(crate::prompt_provenance::WAITED, json!(true));
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut accept = |notice| tx.send(notice).unwrap();
        let prompt = hub.inbox_accept(
            &session,
            &blocks,
            "test",
            id,
            "lane-co-owner",
            PromptClass::Fyi,
            given,
            None,
            None,
            Some(&provenance),
            false,
            false,
            None,
            &mut accept,
        );
        tokio::pin!(prompt);
        tokio::select! {
            result = &mut prompt => { result.expect("delivered"); }
            ack = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv()) => {
                assert_eq!(ack.expect("bounded acceptance").expect("accepted")["promptId"], id);
            }
        }
        let meta = session.meta();
        let inbox = session.inbox();
        let item = inbox.items.iter().find(|i| i.prompt_id == id).expect("in the inbox");
        assert_eq!(item.waited, wakes_expected, "{id}: waited");
        assert_eq!(wakes(&meta, item), wakes_expected, "{id}: wakes");
    }
    assert!(!notice_waited(PromptClass::Fyi, true, Some(&json!({"waited": true}))));
    assert!(notice_waited(PromptClass::Fyi, false, Some(&json!({"waited": true}))));
    assert!(notice_waited(PromptClass::Question, true, Some(&json!({"waited": true}))));
    assert!(!notice_waited(PromptClass::Fyi, false, None));
}

/// A program's FYI the lane-gh broker relayed with no class rides along even when a peer's
/// outbox resent it (`ride_along::program_fyi_waits_quiet`): before, `notice_waited` took the
/// resend for a possible question and woke the idle chat at once, 120 of 224 program FYIs in a
/// day on one lane VM. An agent's unclassed message that waited still wakes (#55196), and so does
/// a program's question.
#[tokio::test]
async fn a_programs_unclassed_fyi_that_waited_rides_along() {
    let (hub, session) = hub_with_chat("program-waited");
    for (id, from_name, class, wakes_expected) in [
        ("program-fyi", "coord-host/coord-successor", PromptClass::Fyi, false),
        ("agent-fyi", "vm-5/desk-b", PromptClass::Fyi, true),
        ("program-question", "coord-host/coord-successor", PromptClass::Question, true),
    ] {
        let blocks = [json!({"type": "text", "text": id})];
        let mut provenance = crate::prompt_provenance::named_sender(from_name, &session.id);
        provenance
            .set("fromRelay", json!({"by": "lane-gh", "machine": "vm-5", "session": "desk-b"}));
        provenance.set(crate::prompt_provenance::WAITED, json!(true));
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut accept = |notice| tx.send(notice).unwrap();
        let given = class != PromptClass::Fyi;
        let prompt = hub.inbox_accept(
            &session,
            &blocks,
            "test",
            id,
            from_name,
            class,
            given,
            None,
            None,
            Some(&provenance),
            false,
            false,
            None,
            &mut accept,
        );
        tokio::pin!(prompt);
        tokio::select! {
            result = &mut prompt => { result.expect("delivered"); }
            ack = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv()) => {
                assert_eq!(ack.expect("bounded acceptance").expect("accepted")["promptId"], id);
            }
        }
        let meta = session.meta();
        let inbox = session.inbox();
        let item = inbox.items.iter().find(|i| i.prompt_id == id).expect("in the inbox");
        assert_eq!(wakes(&meta, item), wakes_expected, "{id}: wakes");
        if id == "program-fyi" {
            assert!(item.rides_along(), "a program's waited FYI rides along");
        }
    }
}

#[path = "inbox_cold_restart_tests.rs"]
mod cold_restart;

/// Notices refused in a row wait longer each time: 30 s, 60 s, 120 s ... up to an hour, and none
/// waits once one went in. A lane VM, 2026-11-29: a chat whose agent could not start took
/// a failed notice turn every 30 s, 1,066 in all.
#[test]
fn notices_refused_in_a_row_back_off_to_an_hour() {
    let mut inbox = Inbox::default();
    assert_eq!(admit::refused_retry_at(&inbox), 0, "nothing refused: no wait");
    inbox.refused_at = 1_000;
    let mut waits = Vec::new();
    for refusals in 1..=10 {
        inbox.refusals = refusals;
        waits.push(admit::refused_retry_at(&inbox) - 1_000);
    }
    assert_eq!(&waits[..4], &[30_000, 60_000, 120_000, 240_000]);
    assert_eq!(waits[9], admit::REFUSED_RETRY_MAX_MS, "{waits:?}");
    inbox.refusals = u32::MAX;
    assert_eq!(admit::refused_retry_at(&inbox), 1_000 + admit::REFUSED_RETRY_MAX_MS);
}

/// A notice its agent answers `unknown session` (the agent lost the chat's conversation) is not
/// answered: its messages wait again on the refused backoff. Any other error still answers them.
#[tokio::test]
async fn a_notice_the_agent_lost_its_conversation_for_waits_again() {
    for (error, lost) in [
        (RpcError::new(-32602, "unknown session 01a25234-3441"), true),
        (RpcError::internal("the agent died"), false),
    ] {
        let (hub, session) = hub_with_chat(if lost { "lost-conv" } else { "died-conv" });
        let notice = "inbox-notice-lost";
        {
            let mut inbox = session.inbox();
            let mut it = item("p1", "t", "other", PromptClass::Result, now_ms(), "please review");
            it.noticed = true;
            inbox.items.push(it);
            inbox.written.push(notice.to_owned());
        }
        assert_eq!(agent_lost_conversation(&Err(error.clone())), lost);
        hub.notice_done(&session, notice, &["p1".to_owned()], Err(error));
        let inbox = session.inbox();
        let p1 = inbox.items.iter().find(|i| i.prompt_id == "p1").expect("kept");
        assert_eq!(p1.answered.is_none(), lost, "lost: {lost}");
        assert_eq!(!p1.noticed, lost, "lost: {lost}");
        assert_eq!(inbox.refusals, u32::from(lost));
    }
}
