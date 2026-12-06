/// The browser host runs on the Cloud machine itself, so every one of its tools runs there:
/// the image bake's agent tools probe calls browser_repl_eval from an agent chat on a Cloud
/// machine, and 13 bakes in a row failed while the scope refused it (cloud.not_available).
#[test]
fn every_browser_host_tool_runs_on_a_cloud_machine() {
    let tools = super::super::browser_tools::tools();
    assert!(tools.iter().any(|t| t.name == "browser_repl_eval"));
    for tool in tools {
        assert_eq!(
            super::super::super::cloud_scope::mcp_refusal(&tool.name),
            None,
            "{}",
            tool.name
        );
        assert_eq!(super::cloud_refusal(&tool.name, &[]), None, "{}", tool.name);
    }
}
