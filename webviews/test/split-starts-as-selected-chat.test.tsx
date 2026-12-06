// l10n-allow-file: test fixtures.
// Cmd+D and Cmd+Shift+D from a chat open the New Tab page on that chat's agent, model and place, a Cloud chat's
// with Cloud picked as it launched (chatStartPick.ts; Austin, 2026-12-02: "it should open the gui chat with
// whatever is selected's settings"). Cmd+N and Cmd+T keep the last pick: nothing a split carries is remembered.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "localStorage",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { url: "https://cmux.test/" });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: dom.window.Node,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  (await import("../src/agent-session/acpmux/cloudLastPick")).clearCloudLastPick();
  (await import("../src/agent-session/acpmux/cloudAgentPick")).clearCloudAgentPick();
  (await import("../src/agent-session/acpmux/lastPick")).refreshLastPickForAdoption();
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

type Route = Pick<AcpmuxSnapshot, "summary" | "origin" | "ownerCloud" | "peerKinds">;
const summary = (fields: Partial<NonNullable<AcpmuxSnapshot["summary"]>>) =>
  ({ sessionId: "s1", turnCount: 2, ...fields }) as NonNullable<AcpmuxSnapshot["summary"]>;

test("a chat sends its agent, model and place; a Cloud chat its level too", async () => {
  const { chatStartPick } = await import("../src/agent-session/acpmux/chatStartPick");
  const local: Route = { summary: summary({ harness: "claude-sr2", model: "claude-opus-5-5" }) };
  expect(chatStartPick({ harness: "claude-sr2", model: "claude-opus-5-5", effort: "high" }, local)).toEqual({
    harness: "claude-sr2",
    model: "claude-opus-5-5",
    place: "local",
  });
  // A Mac tab showing a Cloud chat in place reaches it over the app's wire to the person's own machine.
  const cloud: Route = { summary: summary({ harness: "codex" }), origin: "remote", ownerCloud: true };
  expect(chatStartPick({ harness: "codex", model: "gpt-6.2-sol", effort: "xhigh" }, cloud)).toEqual({
    harness: "codex",
    model: "gpt-6.2-sol",
    effort: "xhigh",
    place: "cloud",
  });
  const peer: Route = { summary: summary({ harness: "codex", peer: "studio" }) };
  expect(chatStartPick({ harness: "codex", model: "default" }, peer)).toEqual({
    harness: "codex",
    place: "machine",
    peer: "studio",
  });
  expect(chatStartPick({ model: "gpt-6.2-sol" }, local)).toBeUndefined();
});

test("the page sends the pick when it changes and never clears it with nothing", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useChatStartPick } = await import("../src/agent-session/acpmux/chatStartPick");
  const sent: Record<string, unknown>[] = [];
  const post = async (method: string, params: Record<string, unknown>) => {
    expect(method).toBe("chat.startPick");
    sent.push(params);
  };
  function Probe({ pick }: { pick?: { harness: string; model?: string } }) {
    useChatStartPick(pick, post);
    return null;
  }
  root = createRoot(host);
  await act(async () => root!.render(<Probe pick={{ harness: "codex", model: "gpt-6.2-sol" }} />));
  await act(async () => root!.render(<Probe pick={{ harness: "codex", model: "gpt-6.2-sol" }} />));
  await act(async () => root!.render(<Probe />));
  await act(async () => root!.render(<Probe pick={{ harness: "claude-sr2" }} />));
  expect(sent).toEqual([{ harness: "codex", model: "gpt-6.2-sol" }, { harness: "claude-sr2" }]);
});

test("a split's New Tab context carries the chat; Cmd+N's and Cmd+T's carry none", async () => {
  const { newTabHost } = await import("../src/agent-session/acpmux/newTabModel");
  const split = newTabHost({
    newTab: { kind: "agent", startAs: { harness: "codex", model: "gpt-6.2-sol", effort: "high", place: "cloud" } },
  });
  expect(split?.startAs).toEqual({ harness: "codex", model: "gpt-6.2-sol", effort: "high", place: "cloud" });
  expect(newTabHost({ newTab: { kind: "agent" } })?.startAs).toBeUndefined();
  // Values the app would never send are dropped, and a machine names its peer.
  expect(newTabHost({ newTab: { startAs: { place: "machine" } } })?.startAs).toBeUndefined();
  expect(newTabHost({ newTab: { startAs: { place: "machine", peer: "studio" } } })?.startAs).toEqual({
    place: "machine",
    peer: "studio",
  });
  expect(newTabHost({ newTab: { startAs: { harness: "x".repeat(200) } } })?.startAs).toBeUndefined();
});

test("the chips start on the split's chat until a pick here; without it they read the last pick", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useChipPick, rememberPick, refreshLastPickForAdoption } =
    await import("../src/agent-session/acpmux/lastPick");
  dom.window.localStorage.setItem(
    "cmux.acpmux.lastPick",
    JSON.stringify({
      global: { harness: "claude-sr2", model: "claude-opus-5-5" },
      folders: {},
      harnesses: { "claude-sr2": "claude-opus-5-5" },
      picked: true,
      seq: 3,
    }),
  );
  refreshLastPickForAdoption();
  function Probe({ startAs }: { startAs?: { harness: string; model: string } }) {
    const chip = useChipPick("/Users/dev/repo", startAs);
    return <p>{`${chip?.harness}:${chip?.model}`}</p>;
  }
  root = createRoot(host);
  // Cmd+N / Cmd+T: the last pick.
  await act(async () => root!.render(<Probe />));
  expect(host.textContent).toBe("claude-sr2:claude-opus-5-5");
  // Cmd+D from a Codex chat: that chat, and the last pick is not changed by it.
  await act(async () => root!.render(<Probe startAs={{ harness: "codex", model: "gpt-6.2-sol" }} />));
  expect(host.textContent).toBe("codex:gpt-6.2-sol");
  expect(JSON.parse(dom.window.localStorage.getItem("cmux.acpmux.lastPick")!).global).toEqual({
    harness: "claude-sr2",
    model: "claude-opus-5-5",
  });
  // The person's own pick on the page wins.
  await act(async () => {
    rememberPick({ harness: "claude-sr2", model: "claude-sonnet-5-5" }, "/Users/dev/repo", async () => undefined);
  });
  expect(host.textContent).toBe("claude-sr2:claude-sonnet-5-5");
});

test("a Cloud chat's agent is held for the page's Cloud start without becoming Cloud's last pick", async () => {
  const { cloudAgentPick, holdCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  const { cloudLastPick } = await import("../src/agent-session/acpmux/cloudLastPick");
  holdCloudAgentPick({ harness: "codex", model: "gpt-6.2-sol", effort: "xhigh", handed: true }, { remember: false });
  expect(cloudAgentPick()).toEqual({ harness: "codex", model: "gpt-6.2-sol", effort: "xhigh", handed: true });
  expect(cloudLastPick()).toBeUndefined();
  // A person's Cloud pick is still remembered, as the agent the machine runs: this Mac's sr2 profile of
  // Claude Code is Claude Code there (targetAvailability.ts).
  holdCloudAgentPick({ harness: "claude-sr2", model: "claude-opus-5-5" });
  expect(cloudLastPick()).toEqual({ harness: "claude", model: "claude-opus-5-5" });
});
