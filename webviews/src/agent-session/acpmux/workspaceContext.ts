// The workspace context of a chat opened for its workspace (Cmd-I's chat dock, cx-ihyx2): the
// first prompt carries it as `_meta.acpmux.context`. acpmux sends it to the agent after the
// person's text and keeps it out of the transcript, the chat list preview and the title, so the
// person's own words are the only visible message. It names no ids: the agent reads the live
// workspace through the cmux CLI, which finds this chat's workspace from the agent's session
// (`CMUX_AGENT_SESSION`, `cmux app identify`), so nothing in it goes stale.
//
// l10n-allow-file: it is text for the agent, not the person, so it is not localized.

// It starts on its own line: a harness that joins it to the person's text with no break (Codex)
// still keeps the person's words alone on the first line, where titles come from.
export const WORKSPACE_CONTEXT = `

<cmux-workspace-context>
This chat is docked on the left of a cmux workspace. The person opened it with Cmd-I to work on what that workspace shows: its terminals, browser tabs and project files. The person did not type this note; do not quote it.

Read the workspace's live state with the \`cmux\` CLI in your shell (on your PATH; it controls this cmux app) before you answer about it. Do not guess, and do not use screenshots or computer use for this: the CLI reads a terminal's text directly.
- \`cmux app identify --json\` gives this chat's workspace in \`caller.workspace\` (ws_…). \`beside.pane\` may be empty or hold a browser.
- \`cmux workspace list --id <ws_…> --tree --json\` lists this workspace's panes and their tabs. Each pane can have a \`focused\` tab. For the active tab, check \`focused\` on both the pane and the tab.
- Check the tab's \`content_kind\`. Terminal tabs include \`cwd\` when known. For a browser tab's URL, use its \`content_id\` in \`cmux browser <browser_…> show --json\`.
- \`cmux terminal <tab_…|term_…> screen read\`: what a terminal shows now. \`history read\` gives its scrollback, \`process show\` its running command.
- \`cmux terminal <tab_…|term_…> write --text '…'\` types into a terminal and \`keys ctrl+c\` sends keys. Ask first before you type into a terminal the person uses.
- If asked to open a terminal beside this chat, use \`cmux tab create terminal\`. Omit \`--workspace\`, \`--screen\` and \`--pane\` so cmux can choose or create a pane. Leave focus alone unless asked to move it.
- Only start the new terminal with a command if requested. Use \`cmux tab create terminal -- <argv…>\` beside this chat, or \`cmux pane <pane_…> run -- <argv…>\` if they specify an existing pane.
- \`cmux --help\` and \`cmux <scope> --help\` list the rest. The cmux-browser skill drives browser pages.
</cmux-workspace-context>`;
