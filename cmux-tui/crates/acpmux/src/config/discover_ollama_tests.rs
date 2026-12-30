use super::*;

fn on_path(names: &'static [&'static str]) -> impl Fn(&str) -> Option<String> {
    move |name| names.contains(&name).then(|| format!("/opt/bin/{name}"))
}

fn this() -> Option<Vec<String>> {
    Some(vec!["/app/cmux-tui".into(), "acp".into()])
}

/// The agent ships in this binary: Ollama alone is enough, with no other agent installed.
#[test]
fn ollama_needs_only_ollama() {
    let mut found = discover_harnesses_from(None, &on_path(&[]));
    add_ollama(&mut found, this(), false);
    assert!(!found.contains_key("ollama"), "the picker offers Install");
    add_ollama(&mut found, this(), true);
    let ollama = &found["ollama"];
    assert_eq!(ollama.kind, HarnessKind::Acp);
    assert_eq!(ollama.argv, ["/app/cmux-tui", "acp", "ollama-agent"]);
    assert_eq!(crate::config::derive_family("ollama", ollama), "ollama");
    assert_eq!(crate::config::base_agent("ollama", ollama), "ollama");
    assert!(discoverable("ollama"));
}

#[test]
fn an_imported_ollama_stays_the_persons() {
    let acpx = r#"{"agents": {"ollama": {"argv": ["/Users/me/bin/my-ollama"]}}}"#;
    let mut found = discover_harnesses_from(Some(acpx), &on_path(&[]));
    add_ollama(&mut found, this(), true);
    assert_eq!(found["ollama"].argv, ["/Users/me/bin/my-ollama"]);
}
