// cmux#66062: a chat started with `cmux agents chat new --harness claude-pool` in a folder Claude
// trusts showed "Do you trust this folder?". The pane keyed the folder's level by the chat's own
// family (`claude-pool`), which reads the stricter of Claude's and Codex's levels, while the agent is
// Claude Code. acpmux now names the agent its gate reads for the chat (`family` on a read made with
// the chat's sessionId), and the pane takes it. A trust refusal that named no folder was also taken
// for the chat's own folder whatever its read said: a read that says trusted outranks it now.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const React = await import("react");
const { act } = React;
const { createRoot } = await import("react-dom/client");
const { useFolderTrustAsk } = await import("../src/agent-session/acpmux/useFolderTrustAsk");
const { readTrust, sessionTrust } = await import("../src/agent-session/acpmux/folderTrust");
type TrustSource = import("../src/agent-session/acpmux/folderTrust").TrustSource;

const host = dom.window.document.getElementById("root")!;
const root = createRoot(host);
afterAll(async () => {
  act(() => root.unmount());
  window.localStorage.clear();
  await teardownDom(saved, { window: dom.window, scope });
});

const folder = "/Users/you/src/atlas";
/// Claude Code trusts the folder, Codex knows nothing of it, no one answered in cmux.
const claudeOnly = {
  cwd: folder,
  level: "unknown",
  decided: false,
  harnesses: { claude: "trusted", codex: "unknown" },
};

function reads(reply: Record<string, unknown>) {
  const sets: [string, string][] = [];
  const source: TrustSource = {
    get: () => Promise.resolve(reply),
    set: (cwd, level) => {
      sets.push([cwd, level]);
      return Promise.resolve({ cwd, level });
    },
  };
  return { source, sets };
}

let latest: ReturnType<typeof useFolderTrustAsk> | undefined;
function Chat(props: { trust: TrustSource; sessionId: string; family: string }) {
  latest = useFolderTrustAsk(props.trust, {
    sessionId: props.sessionId,
    cwd: folder,
    family: props.family,
    prompts: 0,
  });
  return null;
}
const open = (trust: TrustSource, sessionId: string, family: string) =>
  act(async () => root.render(<Chat key={sessionId} trust={trust} sessionId={sessionId} family={family} />));
const settle = () => act(async () => {});

test("the agent acpmux names for the chat decides its level", () => {
  const read = readTrust({ ...claudeOnly, family: "claude" })!;
  expect(read.family).toBe("claude");
  expect(sessionTrust(read, "claude-pool")).toBe("trusted");
  // An older acpmux names none: the chat's own family, the stricter of both for an alias.
  expect(sessionTrust(readTrust(claudeOnly)!, "claude-pool")).toBe("unknown");
  expect(sessionTrust(readTrust({ ...claudeOnly, family: "codex" })!, "claude-pool")).toBe("unknown");
});

test("a claude-pool chat in a folder Claude trusts is not asked", async () => {
  window.localStorage.clear();
  const { source } = reads({ ...claudeOnly, family: "claude" });
  await open(source, "pool-chat", "claude-pool");
  await settle();
  expect(latest!.ask).toBeUndefined();
  expect(latest!.trusted).toBe(true);
  // The chat's agent is never kept for the folder: another agent's chat there reads its own.
  const kept = window.localStorage.getItem("cmux.agentPane.folderTrust.v1") ?? "";
  expect(kept).toContain(folder);
  expect(kept).not.toContain('"family"');
});

test("a Codex chat in the same folder is still asked", async () => {
  window.localStorage.clear();
  const { source } = reads({ ...claudeOnly, family: "codex" });
  await open(source, "codex-chat", "codex");
  await settle();
  expect(latest!.ask).toMatchObject({ cwd: folder, state: "ask" });
});

test("a refusal naming no folder does not ask about a folder that reads trusted", async () => {
  window.localStorage.clear();
  const trusted = { cwd: folder, level: "trusted", decided: false, harnesses: { claude: "trusted", codex: "trusted" } };
  const { source } = reads(trusted);
  await open(source, "prewarmed-chat", "claude-pool");
  await settle();
  expect(latest!.ask).toBeUndefined();
  await act(async () => {
    expect(latest!.refused({ reason: "trust.pending" })).toBe(true);
  });
  await settle();
  expect(latest!.ask).toBeUndefined();
  expect(latest!.trusted).toBe(true);
  // One that names the folder still asks: acpmux's gate is the authority there.
  await act(async () => {
    expect(latest!.refused({ reason: "trust.pending", cwd: folder })).toBe(true);
  });
  await settle();
  expect(latest!.ask).toMatchObject({ cwd: folder, state: "ask" });
});
