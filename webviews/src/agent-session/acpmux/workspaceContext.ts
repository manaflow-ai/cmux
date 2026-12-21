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
This chat is docked beside a cmux workspace opened with Cmd-I. Use \`cmux_exec\` (\`workspace: "current"\`) or \`cmux app identify --json\` to inspect this workspace's terminals, tabs, and browser panes.
</cmux-workspace-context>`;
