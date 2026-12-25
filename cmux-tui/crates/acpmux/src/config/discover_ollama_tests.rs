use super::*;

fn on_path(names: &'static [&'static str]) -> impl Fn(&str) -> Option<String> {
    move |name| names.contains(&name).then(|| format!("/opt/bin/{name}"))
}

fn this() -> Option<Vec<String>> {
    Some(vec!["/app/cmux-tui".into(), "acp".into()])
}

/// Ollama runs OpenCode through the bundled launcher, and rules that read what a profile runs
/// (a Web start refuses OpenCode) still see OpenCode.
#[test]
fn ollama_runs_the_persons_opencode_through_the_launcher() {
    let mut found = discover_harnesses_from(None, &on_path(&["opencode"]));
    add_ollama(&mut found, this(), true);
    let ollama = found.get("ollama").expect("OpenCode and Ollama are here");
    assert_eq!(ollama.kind, HarnessKind::Acp);
    assert_eq!(
        ollama.argv,
        ["/app/cmux-tui", "acp", "ollama-agent", "--", "/opt/bin/opencode", "acp"]
    );
    assert_eq!(crate::config::derive_family("ollama", ollama), "ollama");
    assert_eq!(crate::config::base_agent("ollama", ollama), "opencode");
    assert!(discoverable("ollama"));
}

/// Without OpenCode or any way to Ollama there is nothing to run: the picker offers Install.
#[test]
fn ollama_needs_opencode_and_a_way_to_ollama() {
    let mut no_opencode = discover_harnesses_from(None, &on_path(&[]));
    add_ollama(&mut no_opencode, this(), true);
    assert!(!no_opencode.contains_key("ollama"));
    let mut no_ollama = discover_harnesses_from(None, &on_path(&["opencode"]));
    add_ollama(&mut no_ollama, this(), false);
    assert!(!no_ollama.contains_key("ollama"));
}

#[test]
fn an_imported_ollama_stays_the_persons() {
    let acpx = r#"{"agents": {"ollama": {"argv": ["/Users/me/bin/my-ollama"]}}}"#;
    let mut found = discover_harnesses_from(Some(acpx), &on_path(&["opencode"]));
    add_ollama(&mut found, this(), true);
    assert_eq!(found["ollama"].argv, ["/Users/me/bin/my-ollama"]);
}
