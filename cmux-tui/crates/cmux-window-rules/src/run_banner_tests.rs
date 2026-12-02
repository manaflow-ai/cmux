use super::*;

fn run_labels() -> RunLabels {
    RunLabels {
        succeeded: "Run finished".into(),
        failed: "Run failed".into(),
        timed_out: "Run timed out".into(),
        cancelled: "Run cancelled".into(),
    }
}

fn labels() -> HandoffLabels {
    HandoffLabels {
        untitled: "Cloud task".into(),
        needs_you: "Needs you".into(),
        done: "Done".into(),
        failed: "Failed".into(),
    }
}

#[test]
fn the_run_banner_reads_the_tasks_first_line_and_the_outcome() {
    let text = run_text("\n  Fix the flaky test  \nthen push", Outcome::Succeeded, &run_labels());
    assert_eq!((text.title.as_str(), text.body.as_str()), ("Fix the flaky test", "Run finished"));
    assert_eq!(run_text("x", Outcome::Failed, &run_labels()).body, "Run failed");
    assert_eq!(run_text("x", Outcome::TimedOut, &run_labels()).body, "Run timed out");
    assert_eq!(run_text("x", Outcome::Cancelled, &run_labels()).body, "Run cancelled");
    assert_eq!(run_text("x", Outcome::NeedsYou, &run_labels()).body, "Run failed");
    let long = run_text(&"a".repeat(300), Outcome::Succeeded, &run_labels()).title;
    assert!(long.chars().count() == 120 && long.ends_with('…'));
}

#[test]
fn a_title_of_exactly_the_limit_is_kept() {
    let line = "b".repeat(120);
    assert_eq!(clip_title(&line), line);
}

#[test]
fn the_handoff_banner_names_the_chat_then_what_happened() {
    let summary = handoff_summary(r#"{"handoff":{"summary":"Fixed the flaky test"}}"#);
    assert_eq!(summary.as_deref(), Some("Fixed the flaky test"));
    let named =
        handoff_text(summary.as_deref(), "", Outcome::Succeeded, Some("Flaky test"), &labels());
    assert_eq!(named.title, "Flaky test");
    assert_eq!(named.body, "Done\nFixed the flaky test");
    // No chat title: the summary's first line is the title.
    let unnamed = handoff_text(summary.as_deref(), "", Outcome::Succeeded, None, &labels());
    assert_eq!(unnamed.title, "Fixed the flaky test");
    assert_eq!(unnamed.body, "Done");
    let waiting = handoff_text(None, "", Outcome::NeedsYou, None, &labels());
    assert_eq!((waiting.title.as_str(), waiting.body.as_str()), ("Cloud task", "Needs you"));
    assert_eq!(
        handoff_text(None, "", Outcome::NeedsYou, Some("  "), &labels()).title,
        "Cloud task"
    );
}

#[test]
fn the_summary_falls_back_to_the_task_and_is_cut() {
    let text = handoff_text(None, "Ship it", Outcome::Failed, Some("Chat"), &labels());
    assert_eq!((text.title.as_str(), text.body.as_str()), ("Chat", "Failed\nShip it"));
    let long = "z".repeat(500);
    let text = handoff_text(Some(&long), "", Outcome::Succeeded, Some("Chat"), &labels());
    assert_eq!(text.body.chars().count(), "Done\n".len() + 240);
}

#[test]
fn the_summary_is_read_only_when_a_string() {
    assert_eq!(handoff_summary(r#"{"handoff":{"summary":null}}"#), None);
    assert_eq!(handoff_summary(r#"{"handoff":{}}"#), None);
    assert_eq!(handoff_summary("not json"), None);
}
