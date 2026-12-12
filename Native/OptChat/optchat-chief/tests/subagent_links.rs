//! `workspaces::link_subagents`: every mention of a known subagent becomes its
//! link, wherever it sits in the Markdown (bold, headings, list items, tables).

use optchat_chief::workspaces::link_subagents;

const PARENT: &str = "optchat-chief:0123abcd";

fn link(text: &str) -> String {
    link_subagents(text, PARENT, |id| match id {
        "a81" => Some("s-81".to_owned()),
        "a82" => Some("s-82".to_owned()),
        _ => None,
    })
}

const A81: &str = "[a81](cmux://chief/0123abcd/session/s-81)";

#[test]
fn an_id_inside_bold_is_linked() {
    assert_eq!(
        link("- **a81: focus after dropping a file.** Next."),
        format!("- **{A81}: focus after dropping a file.** Next.")
    );
}

#[test]
fn an_id_inside_a_heading_is_linked() {
    assert_eq!(link("## a81 status"), format!("## {A81} status"));
    assert_eq!(link("### **a81**"), format!("### **{A81}**"));
}

#[test]
fn an_id_inside_italic_and_a_table_cell_is_linked() {
    assert_eq!(link("_a81_ done"), format!("_{A81}_ done"));
    assert_eq!(link("| a81 | ok |"), format!("| {A81} | ok |"));
}

#[test]
fn unknown_ids_code_and_existing_links_stay_as_written() {
    assert_eq!(link("a99 and `a81`"), "a99 and `a81`");
    assert_eq!(link("foo_a81 and a81_x"), "foo_a81 and a81_x");
    assert_eq!(
        link("__a82__"),
        "__[a82](cmux://chief/0123abcd/session/s-82)__"
    );
    assert_eq!(link(A81), A81);
}

#[test]
fn link_subagents_named_prefers_workspace_and_tab_title_links() {
    use optchat_chief::workspaces::{SubagentTarget, link_subagents_named};

    let linked = link_subagents_named(
        "a1544 (New Tab layout shift) fixed it; also [a12](cmux://chief/0123abcd/session/s-12) and a9.",
        PARENT,
        |id| match id {
            "a1544" => Some(SubagentTarget {
                title: "New Tab layout shift".into(),
                ws_id: Some("ws_42".into()),
                tab_id: None,
                session_id: Some("s-1544".into()),
            }),
            "a12" => Some(SubagentTarget {
                title: "Sidebar badge polish".into(),
                ws_id: None,
                tab_id: Some("tab_7".into()),
                session_id: Some("s-12".into()),
            }),
            "a9" => Some(SubagentTarget {
                title: "Auth refresh".into(),
                ws_id: None,
                tab_id: None,
                session_id: Some("s-9".into()),
            }),
            "a10" => Some(SubagentTarget {
                title: "Fix auth (OAuth)".into(),
                ws_id: Some("ws_10".into()),
                tab_id: None,
                session_id: Some("s-10".into()),
            }),
            _ => None,
        },
    );
    assert_eq!(
        linked,
        "[New Tab layout shift](cmux://workspace/ws_42) fixed it; also [Sidebar badge polish](cmux://tab/tab_7) and Auth refresh."
    );
    assert!(!linked.contains("a1544"));
    assert!(!linked.contains("a12"));
    assert!(!linked.contains("cmux://chief/"));

    // Edge cases: unclosed links must not panic; nested links stay intact;
    // non-link brackets rewrite aN; [aN](cmux://workspace/...) replaces aN;
    // nested parens collapse cleanly.
    let target = |id: &str| match id {
        "a12" => Some(SubagentTarget {
            title: "Sidebar badge polish".into(),
            ws_id: Some("ws_42".into()),
            tab_id: None,
            session_id: Some("s-12".into()),
        }),
        "a10" => Some(SubagentTarget {
            title: "Fix auth (OAuth)".into(),
            ws_id: Some("ws_10".into()),
            tab_id: None,
            session_id: Some("s-10".into()),
        }),
        _ => None,
    };
    assert_eq!(link_subagents_named("[foo](bar", PARENT, target), "[foo](bar");
    assert_eq!(
        link_subagents_named("[a12](", PARENT, target),
        "[Sidebar badge polish](cmux://workspace/ws_42)("
    );
    assert_eq!(
        link_subagents_named("[Fix [iOS] a12 crash](https://example.com)", PARENT, target),
        "[Fix [iOS] a12 crash](https://example.com)"
    );
    assert_eq!(
        link_subagents_named("[status: a12 done]", PARENT, target),
        "[status: [Sidebar badge polish](cmux://workspace/ws_42) done]"
    );
    assert_eq!(
        link_subagents_named("[a12](cmux://workspace/ws_42)", PARENT, target),
        "[Sidebar badge polish](cmux://workspace/ws_42)"
    );
    assert_eq!(
        link_subagents_named("a10 (Fix auth (OAuth)) is done", PARENT, target),
        "[Fix auth (OAuth)](cmux://workspace/ws_10) is done"
    );
}
