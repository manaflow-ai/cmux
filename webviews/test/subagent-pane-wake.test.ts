// A subagent's pane (subagents/subagentPanes.ts) is a tab on its chat's session that the app opens
// with a one-time `subagent:<id>` reveal. When its hidden page lets go (the person leaves the
// workspace) or the app quits, the page built again gets no reveal: the wake state carries the
// subagent the pane showed (App.tsx `subagentPaneNow`), and the page reads it back, so the pane never
// comes back as the chat's own (pane/paneSnapshot.ts).
import { expect, test } from "bun:test";
import { readWake } from "../src/agent-session/acpmux/pane/wake";
import { paneReveal } from "../src/agent-session/acpmux/subagents/subagentPanes";

test("a wake state hands back the subagent its pane showed", () => {
  expect(readWake({ subagentPane: "agent-1" })?.subagentPane).toBe("agent-1");
  expect(readWake({ subagentPane: "cmux:background-tasks" })?.subagentPane).toBe("cmux:background-tasks");
});

// A page built again while it shows (a crash, a reload: no release, so no wake state) opens on the
// subagent the host says this tab's last page showed (handshake `subagentPane`,
// AgentPaneShownSubagent.swift), never on the chat.
test("a fresh page opens on the app's reveal, else the woken subagent, else the host's", () => {
  expect(paneReveal("subagent:agent-1", { woken: "agent-2", shown: "agent-3" })).toBe("subagent:agent-1");
  expect(paneReveal(undefined, { woken: "agent-2", shown: "agent-3" })).toBe("subagent:agent-2");
  expect(paneReveal(undefined, { shown: "agent-3" })).toBe("subagent:agent-3");
  expect(paneReveal("turn-12", { shown: "agent-3" })).toBe("subagent:agent-3");
});

test("a reconnect, a chat's own pane or a malformed value opens on no subagent", () => {
  // A reconnect keeps what its mounted page shows: the caller hands no fresh-page state.
  expect(paneReveal(undefined, undefined)).toBeUndefined();
  expect(paneReveal(undefined, {})).toBeUndefined();
  expect(paneReveal("turn-12", undefined)).toBeUndefined();
  expect(paneReveal("subagent:", undefined)).toBeUndefined();
  expect(paneReveal(undefined, { shown: 7 })).toBeUndefined();
  expect(paneReveal(undefined, { shown: "" })).toBeUndefined();
});

test("a chat's own pane, or a malformed value, names no subagent", () => {
  expect(readWake({ atLatest: true })?.subagentPane).toBeUndefined();
  expect(readWake({ subagentPane: "" })?.subagentPane).toBeUndefined();
  expect(readWake({ subagentPane: 7 })?.subagentPane).toBeUndefined();
});
