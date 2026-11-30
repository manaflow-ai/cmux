//! A merge notice the chat already saw folds at delivery (`inbox_seen_merge.rs`).

use super::super::*;
use super::*;

const URL: &str = "https://github.com/manaflow-ai/cmux/pull/66334";

fn notice(id: &str, at: u64, pr: &str) -> Item {
    let mut item = Item::carried(id, "glaeda-land", &format!("glaeda land: {pr} merged at abc123"));
    item.class = PromptClass::Result;
    item.tool_notice =
        Some(json!({"sender": "glaeda-land", "severity": "info", "title": "merged"}));
    item.at = at;
    item.noticed = false;
    item
}

fn inbox(items: Vec<Item>) -> Inbox {
    let mut inbox = Inbox::default();
    inbox.items = items;
    inbox
}

fn verdicts(inbox: &Inbox) -> Vec<Option<page_rule::Verdict>> {
    inbox.items.iter().map(|i| i.verdict).collect()
}

#[test]
fn seen_merge_refs_say_merged_only() {
    assert_eq!(
        merged_refs("manaflow-ai/cmux#66334 merged at 1a2b"),
        vec![(Some("manaflow-ai/cmux".into()), 66334)]
    );
    assert_eq!(
        merged_refs(&format!("{URL} is merged")),
        vec![(Some("manaflow-ai/cmux".into()), 66334)]
    );
    assert_eq!(
        merged_refs("cmux#66334 merged; hq#41843 merged"),
        vec![(None, 66334), (None, 41843)]
    );
    assert!(merged_refs("#66334 will be merged once CI passes").is_empty());
    assert!(merged_refs("#66334 is not merged yet").is_empty());
    assert!(merged_refs("#66334 queued to land").is_empty());
    assert!(merged_refs("\"merged\": false, \"number\": 66334").is_empty());
}

#[test]
fn seen_merge_tool_output_counts() {
    let s = "seen-merge-tool";
    let update = json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1",
        "status": "completed",
        "rawOutput": {"number": 66334, "state": "MERGED", "url": URL}});
    observe_update(s, &update, 1_000_000);
    let mut inbox = inbox(vec![notice("n1", 1_100_000, URL)]);
    let folded = fold_seen(s, &mut inbox);
    assert_eq!(folded, vec![("n1".into(), "manaflow-ai/cmux#66334".into(), "seen")]);
    assert_eq!(verdicts(&inbox), vec![Some(page_rule::Verdict::Fold)]);
    // Folded once: a second review logs nothing more.
    assert!(fold_seen(s, &mut inbox).is_empty());
}

#[test]
fn seen_merge_recap_counts_and_window_ends() {
    let s = "seen-merge-recap";
    observe_text(s, "Done: manaflow-ai/cmux#66334 merged at 7b55823c.", 1_000_000);
    // Within the window: folded.
    let mut near = inbox(vec![notice("n1", 1_000_000 + SEEN_WINDOW_MS, URL)]);
    assert_eq!(fold_seen(s, &mut near).len(), 1);
    // Past it, or another repo's PR of the same number: wakes as before.
    let other = "https://github.com/manaflow-ai/other/pull/66334";
    let mut far =
        inbox(vec![notice("n2", 1_000_001 + SEEN_WINDOW_MS, URL), notice("n3", 1_000_000, other)]);
    assert!(fold_seen(s, &mut far).is_empty());
    assert_eq!(verdicts(&far), vec![None, None]);
}

#[test]
fn seen_merge_repeat_notice_folds_unseen_one_wakes() {
    let s = "seen-merge-repeat";
    let mut first = notice("n1", 1_000, URL);
    first.noticed = true;
    let hq = "https://github.com/manaflow-ai/cmuxterm-hq/pull/41793";
    let mut inbox = inbox(vec![first, notice("n2", 2_000, URL), notice("n3", 2_000, hq)]);
    let folded = fold_seen(s, &mut inbox);
    assert_eq!(folded, vec![("n2".into(), "manaflow-ai/cmux#66334".into(), "told")]);
    assert_eq!(verdicts(&inbox), vec![None, Some(page_rule::Verdict::Fold), None]);
}

#[test]
fn seen_merge_other_senders_untouched() {
    let s = "seen-merge-sender";
    observe_text(s, "#66334 merged", 1_000);
    let mut item = notice("n1", 2_000, URL);
    item.tool_notice = None;
    item.from = "someone".into();
    let mut inbox = inbox(vec![item]);
    assert!(fold_seen(s, &mut inbox).is_empty());
}
