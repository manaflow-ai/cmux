//! Every subagent is told how to list, read and stop the background tasks it started itself.
//! On 2026-12-03 a subagent could not stop its duplicate CI waiters (`bg-…` daemon tasks):
//! Claude Code's TaskStop does not know them and its tools had no `bg_stop`. The acpmux CLI is
//! in every subagent's shell and reaches only the caller's own tasks.

use chief_kernel::prompt::{Tools, subagent_system_text};

#[test]
fn every_subagent_prompt_says_how_to_stop_its_own_background_tasks() {
    for tools in [
        Tools::Mcp,
        Tools::Cli("/h/optchat/bin/chief".into()),
        Tools::Cloud(vec![]),
    ] {
        let text = subagent_system_text(None, &tools)
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        for call in [
            "`acpmux bg list`",
            "`acpmux bg output ID`",
            "`acpmux bg stop ID`",
        ] {
            assert!(text.contains(call), "subagent {tools:?} lacks {call}");
        }
        assert!(
            text.contains("TaskStop does not know it"),
            "subagent {tools:?}"
        );
    }
}
