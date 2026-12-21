use super::super::{McpServer, materialize};
use super::*;

fn server(name: &str) -> McpServer {
    McpServer { name: name.into(), command: "/bin/true".into(), args: vec![], env: vec![] }
}

/// Codex is told about the cmux skills whose tools it has, at their paths in the session
/// plugin, and never about `cmux-chat`, whose rules its guidance already carries.
#[test]
fn the_index_lists_the_skills_the_sessions_tools_serve() {
    let state = tempfile::tempdir().unwrap();
    let plugin = materialize(state.path(), |_| true).unwrap();
    let full = AgentTools {
        servers: vec![
            server("cmux"),
            server(crate::computer_use::mcp::SERVER_NAME),
            server(crate::secret_mcp::SERVER_NAME),
        ],
        plugin_dir: Some(plugin.clone()),
        ..Default::default()
    };
    let names = |tools: &AgentTools| -> Vec<String> {
        tools.skill_index().into_iter().map(|s| s.name).collect()
    };
    assert_eq!(
        names(&full),
        [
            "cmux-browser",
            "cmux-computer-use",
            "cmux-customization",
            "cmux-iphone-use",
            "cmux-live",
            "cmux-ui-preview",
            "cmux-native-pane",
            "cmux-rich-output",
            "agents",
            "cmux-quota",
            "cmux-sudo"
        ]
    );
    for skill in full.skill_index() {
        assert_eq!(skill.dir, plugin.join("skills").join(&skill.name));
        assert!(skill.dir.join("SKILL.md").is_file(), "{skill:?}");
        assert!(!skill.description.is_empty() && !skill.description.starts_with('"'));
    }
    let bare = AgentTools { servers: vec![server("cmux")], ..full.clone() };
    assert_eq!(
        names(&bare),
        [
            "cmux-browser",
            "cmux-customization",
            "cmux-iphone-use",
            "cmux-live",
            "cmux-ui-preview",
            "cmux-native-pane",
            "cmux-rich-output",
            "agents",
            "cmux-quota"
        ],
        "no computer use or secrets server, no cmux-computer-use or cmux-sudo"
    );
    assert!(AgentTools { plugin_dir: None, ..full }.skill_index().is_empty());
}

#[test]
fn a_session_without_tools_gets_no_index() {
    assert!(for_new_session(true, &BTreeMap::new()).is_empty(), "remote origin");
    let off = BTreeMap::from([(super::super::SWITCH_ENV.to_owned(), "0".to_owned())]);
    assert!(for_new_session(false, &off).is_empty(), "ACPMUX_AGENT_TOOLS=0");
}

#[test]
fn bundled_agents_skill_contains_cli_mechanics_not_chat_policy() {
    let text = super::super::SKILL_FILES
        .iter()
        .find_map(|(path, text)| (*path == "agents/SKILL.md").then_some(*text))
        .expect("bundled agents skill");
    assert!(!text.contains("Never ask the user to allow"), "chat policy leaked into the CLI skill");
    assert!(
        !text.contains("Ask only about product taste"),
        "chat policy leaked into the CLI skill"
    );
    assert!(text.contains("cmux agent guide"), "CLI guide content disappeared");
}
