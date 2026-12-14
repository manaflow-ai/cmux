//! Open Port in Browser (`terminal.openPort`): the port the tab's terminal printed and still
//! listens on (the tab's port mark) opens in a browser tab of the terminal's own computer. One
//! registered action serves the palette, `cmux terminal <term> open-port` and MCP; the pointer
//! path is the port mark on the tab.
use cmux_action_catalog::model::PALETTE;
use cmux_action_catalog::{Decision, find, strings};

#[test]
fn open_port_is_a_palette_cli_and_mcp_row_on_the_tab() {
    let action = find("terminal.openPort").expect("Open Port in Browser");
    assert_eq!(strings::resolve(&action.title, 0), "Open Port in Browser");
    assert_ne!(action.surfaces & PALETTE, 0, "the palette finds it");
    assert_eq!(action.surface_plan.cli, Some(Decision::Offered), "the CLI and MCP offer it");
    assert_eq!(action.surface_plan.mcp_exemption, None, "MCP follows the CLI");
    assert_eq!(action.targets, ["tab"], "it acts on the tab's terminal");
    assert_eq!(action.cli_name, "terminal open-port");
    assert!(action.arguments.is_empty(), "the tab's port mark names the port");
    assert_ne!(
        action.category, "terminal",
        "step A lands before the App handler; a terminal row needs it first (HandlerCoverage)"
    );
    for word in ["port", "localhost", "server", "browser"] {
        assert!(action.keywords.contains(&word), "a search for {word:?} finds it");
    }
}
