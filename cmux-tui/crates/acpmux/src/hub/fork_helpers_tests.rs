use super::*;

fn work(helpers: &[&str], tasks: &[&str]) -> ParentWork {
    ParentWork {
        helpers: helpers.iter().map(|s| s.to_string()).collect(),
        tasks: tasks.iter().map(|s| s.to_string()).collect(),
    }
}

#[test]
fn the_note_names_the_parent_the_fork_and_what_stays() {
    let n = note("lead", "sid-1", "lead-fork", &work(&["reviewer (a1)"], &["bg-9 cargo test"]))
        .unwrap();
    for want in ["lead-fork", "lead (sid-1)", "reviewer (a1)", "bg-9 cargo test", "never to you"] {
        assert!(n.contains(want), "{want}: {n}");
    }
}

#[test]
fn a_parent_with_nothing_running_adds_no_note() {
    assert!(note("lead", "sid-1", "lead-fork", &work(&[], &[])).is_none());
}

#[test]
fn the_note_replaces_an_earlier_one_and_a_delivered_context_is_not_sent_again() {
    let part = |t: &str| ContextPart {
        id: SOURCE.into(),
        source: SOURCE.into(),
        label: "x".into(),
        tokens: 1,
        included: true,
        editable: false,
        measurement: "estimated".into(),
        source_bytes: None,
        channel: None,
        text: Some(t.to_owned().into()),
    };
    let other = ContextPart { id: "o".into(), source: "rules".into(), ..part("r") };
    let sent = with_part(Some(vec![other.clone(), part("old")]), false, part("new"));
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1].text.as_deref().map(|t| t.as_ref()), Some("new"));
    let delivered = with_part(Some(vec![other]), true, part("new"));
    assert_eq!(delivered.len(), 1);
}

#[test]
fn a_fork_name_is_never_its_parents() {
    let name = super::super::new_request::unique_name_among(
        &Default::default(),
        &["lead-fork".to_owned()],
        "lead-fork",
    );
    assert_eq!(name, "lead-fork-1");
    assert_ne!(name, "lead");
}
