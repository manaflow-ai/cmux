use super::*;

fn ids(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| (*s).to_string()).collect()
}

fn item(id: &str, chat: &str) -> FeedStackItem {
    FeedStackItem {
        id: id.into(),
        mac_id: None,
        workspace_id: "w".into(),
        tab_id: Some(chat.into()),
        keeps_own_row: false,
    }
}

fn a(id: &str) -> FeedStackItem {
    item(id, "a")
}

/// The row ids the Swift FeedStacksTests compared: events by id, a fold line as `fold:<head>`.
fn row_ids(items: &[FeedStackItem], s: &FeedStacking) -> Vec<String> {
    s.rows
        .iter()
        .map(|r| match r {
            FeedStackRow::Event { index } => items[*index as usize].id.clone(),
            FeedStackRow::Fold { head, .. } => format!("fold:{}", items[*head as usize].id),
        })
        .collect()
}

fn stack(items: &[FeedStackItem], expanded: &[&str], open: &[&str]) -> (Vec<String>, FeedStacking) {
    let s = feed_stacking(items.to_vec(), ids(expanded), ids(open));
    (row_ids(items, &s), s)
}

#[test]
fn a_run_from_one_chat_folds_under_its_newest_event() {
    let items = [item("b1", "b"), a("a4"), a("a3"), a("a2"), a("a1"), item("b0", "b")];
    let (rows, s) = stack(&items, &[], &[]);
    assert_eq!(rows, ["b1", "a4", "fold:a4", "b0"]);
    assert_eq!(s.rows[2], FeedStackRow::Fold { head: 1, count: 3, expanded: false });
    assert_eq!(s.heads, ["a4"]);
    assert_eq!(s.hidden, ["a3", "a2", "a1"]);
}

#[test]
fn another_chats_event_between_them_ends_the_run() {
    let items = [a("a3"), item("b1", "b"), a("a2"), a("a1")];
    let (rows, s) = stack(&items, &[], &[]);
    assert_eq!(rows, ["a3", "b1", "a2", "fold:a2"]);
    assert_eq!(s.rows[3], FeedStackRow::Fold { head: 2, count: 1, expanded: false });
}

#[test]
fn the_same_tab_in_another_workspace_or_on_another_mac_is_another_chat() {
    let mut other_ws = a("a2");
    other_ws.workspace_id = "w2".into();
    let mut other_mac = a("a1");
    other_mac.mac_id = Some("mac-2".into());
    let items = [a("a3"), other_ws, other_mac];
    let (rows, s) = stack(&items, &[], &[]);
    assert_eq!(rows, ["a3", "a2", "a1"]);
    assert!(s.heads.is_empty());
}

#[test]
fn an_open_stack_shows_its_older_events_under_the_fold_line() {
    let items = [a("a3"), a("a2"), a("a1"), item("b1", "b")];
    let (rows, s) = stack(&items, &["a3"], &[]);
    assert_eq!(rows, ["a3", "fold:a3", "a2", "a1", "b1"]);
    assert_eq!(s.rows[1], FeedStackRow::Fold { head: 0, count: 2, expanded: true });
    assert!(s.hidden.is_empty());
    assert_eq!(s.expanded, ["a3"]);
}

#[test]
fn a_row_that_needs_you_is_never_folded_and_leads_no_stack() {
    let mut ask = a("ask");
    ask.keeps_own_row = true;
    let items = [a("a4"), a("a3"), ask.clone(), a("a2"), a("a1")];
    assert_eq!(stack(&items, &[], &[]).0, ["a4", "fold:a4", "ask", "a2", "fold:a2"]);
    // An ask first (the Feed pins them): the chat's later events are not folded under it.
    let pinned = [ask, a("a2"), a("a1")];
    assert_eq!(stack(&pinned, &[], &[]).0, ["ask", "a2", "fold:a2"]);
    // An answer on its way or a refused answer stays in sight too.
    let mut refused = a("a2");
    refused.keeps_own_row = true;
    let mut sending = a("a1");
    sending.keeps_own_row = true;
    assert_eq!(stack(&[a("a3"), refused, sending], &[], &[]).0, ["a3", "a2", "a1"]);
}

#[test]
fn a_row_with_an_open_reply_is_never_folded_but_may_lead_a_stack() {
    let items = [a("a3"), a("a2"), a("a1")];
    assert_eq!(stack(&items, &[], &["a2"]).0, ["a3", "a2", "fold:a2"]);
    assert_eq!(stack(&items, &[], &["a3"]).0, ["a3", "fold:a3"]);
}

#[test]
fn an_open_stack_stays_open_when_its_chat_posts_again() {
    let items = [a("a4"), a("a3"), a("a2"), a("a1")];
    let (rows, s) = stack(&items, &["a3"], &[]);
    assert_eq!(s.expanded, ["a4"]);
    assert_eq!(rows, ["a4", "fold:a4", "a3", "a2", "a1"]);
}

#[test]
fn a_stack_that_is_gone_forgets_it_was_open() {
    let items = [item("b1", "b"), a("a2"), a("a1")];
    let (rows, s) = stack(&items, &["a3", "gone"], &[]);
    assert!(s.expanded.is_empty());
    assert_eq!(rows, ["b1", "a2", "fold:a2"]);
}

#[test]
fn a_live_insert_is_an_edit_not_a_rebuild() {
    let edit =
        feed_snapshot_edit(ids(&["a", "b", "c"]), ids(&["n1", "n2", "a", "b", "x", "c", "z"])).unwrap();
    assert!(edit.removed.is_empty());
    assert_eq!(
        edit.groups,
        [
            FeedInsertGroup { before: "a".into(), ids: ids(&["n1", "n2"]) },
            FeedInsertGroup { before: "c".into(), ids: ids(&["x"]) },
        ]
    );
    assert_eq!(edit.tail, ["z"]);
}

#[test]
fn a_removal_is_an_edit() {
    let edit = feed_snapshot_edit(ids(&["a", "b", "c"]), ids(&["a", "c"])).unwrap();
    assert_eq!(edit.removed, ["b"]);
    assert!(edit.groups.is_empty() && edit.tail.is_empty());
}

#[test]
fn a_re_sort_rebuilds() {
    assert_eq!(feed_snapshot_edit(ids(&["a", "b", "c"]), ids(&["b", "a", "c"])), None);
}
