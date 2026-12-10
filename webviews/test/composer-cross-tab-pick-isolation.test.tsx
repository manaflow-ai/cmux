// l10n-allow-file: test fixtures.
// Regression tests for cross-tab composer pick isolation:
// An open New Tab / pre-send composer must never switch its model, harness, or permission mode
// when another tab writes to shared localStorage (neither via `storage` events nor on subsequent
// re-renders like typing). A parked spare adopted by Cmd+T / Cmd+N / Cmd+D refreshes cleanly from
// storage at adoption time, even when `sameNewTabScreen` keeps the screen mounted.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useState } from "react";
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
  "Event",
  "CustomEvent",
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
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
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
  (await import("../src/agent-session/acpmux/newChatMode")).resetNewChatModesForTests();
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

/// Simulates another WebView/tab writing `key` into shared localStorage and firing `storage`.
function otherTabWrites(key: string, value: unknown) {
  dom.window.localStorage.setItem(key, JSON.stringify(value));
  const event = new dom.window.Event("storage");
  Object.assign(event, { key });
  dom.window.dispatchEvent(event);
}

const FOLDER_A = "/Users/dev/repo-a";
const FOLDER_B = "/Users/dev/repo-b";

test("an open composer using useChipPick/useLastPick stays on Opus 5.5 when another tab writes Gemini 4 Neon", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useChipPick, useLastPick, rememberPick, refreshLastPickForAdoption } =
    await import("../src/agent-session/acpmux/lastPick");

  dom.window.localStorage.setItem(
    "cmux.acpmux.lastPick",
    JSON.stringify({
      global: { harness: "claude-sr2", model: "claude-opus-5-5" },
      folders: {
        [FOLDER_A]: { harness: "claude-sr2", model: "claude-opus-5-5" },
        [FOLDER_B]: { harness: "codex", model: "gpt-6.2-sol" },
      },
      harnesses: { "claude-sr2": "claude-opus-5-5", codex: "gpt-6.2-sol" },
      picked: true,
      seq: 5,
    }),
  );

  let rerender!: () => void;
  let setFolder!: (folder: string) => void;
  function Probe() {
    const [, bump] = useState(0);
    const [folder, changeFolder] = useState(FOLDER_A);
    rerender = () => bump((n) => n + 1);
    setFolder = changeFolder;
    const chip = useChipPick(folder);
    const last = useLastPick(folder);
    return <p>{`${chip?.harness}:${chip?.model}|${last?.harness}:${last?.model}`}</p>;
  }

  root = createRoot(host);
  await act(async () => root!.render(<Probe />));
  expect(host.textContent).toBe("claude-sr2:claude-opus-5-5|claude-sr2:claude-opus-5-5");

  // Another tab writes Gemini 4 Neon for both global and FOLDER_A, advancing localStorage seq.
  await act(async () => {
    otherTabWrites("cmux.acpmux.lastPick", {
      global: { harness: "antigravity", model: "gemini-4-neon" },
      folders: { [FOLDER_A]: { harness: "antigravity", model: "gemini-4-neon" } },
      harnesses: { antigravity: "gemini-4-neon" },
      picked: true,
      seq: 99,
    });
  });
  expect(host.textContent).toBe("claude-sr2:claude-opus-5-5|claude-sr2:claude-opus-5-5");

  // Typing / re-rendering in this open composer must still not pull in the other tab's write.
  await act(async () => rerender());
  expect(host.textContent).toBe("claude-sr2:claude-opus-5-5|claude-sr2:claude-opus-5-5");

  // Switching folders on this page reads this page's own snapshotted folder pick (not Gemini 4 Neon).
  await act(async () => setFolder(FOLDER_B));
  expect(host.textContent).toBe("codex:gpt-6.2-sol|codex:gpt-6.2-sol");

  // A pick made on THIS page updates immediately and sticks across folder switches.
  await act(async () => {
    rememberPick({ harness: "claude-sr2", model: "claude-sonnet-5-5" }, FOLDER_B, async () => undefined);
  });
  expect(host.textContent).toBe("claude-sr2:claude-sonnet-5-5|claude-sr2:claude-sonnet-5-5");
  await act(async () => setFolder(FOLDER_A));
  expect(host.textContent).toBe("claude-sr2:claude-sonnet-5-5|claude-sr2:claude-opus-5-5");

  // Adopting a parked spare refreshes from storage and resets seqAtOpen cleanly.
  await act(async () => {
    otherTabWrites("cmux.acpmux.lastPick", {
      global: { harness: "antigravity", model: "gemini-4-neon" },
      folders: {
        [FOLDER_A]: { harness: "antigravity", model: "gemini-4-neon" },
        [FOLDER_B]: { harness: "codex", model: "gpt-6.2-sol" },
      },
      harnesses: { antigravity: "gemini-4-neon", codex: "gpt-6.2-sol" },
      picked: true,
      seq: 105,
    });
    refreshLastPickForAdoption();
  });
  expect(host.textContent).toBe("antigravity:gemini-4-neon|antigravity:gemini-4-neon");
  // After adoption resets seqAtOpen, switching folders before picking uses the folder's own pick again.
  await act(async () => setFolder(FOLDER_B));
  expect(host.textContent).toBe("codex:gpt-6.2-sol|codex:gpt-6.2-sol");
});

test("newTabStart honors the page's snapshotted remembered model rather than re-reading live localStorage", async () => {
  const { newTabStart } = await import("../src/agent-session/acpmux/newtab/chipDefaults");
  const catalog = [
    {
      id: "claude-sr2",
      name: "Claude (sr2)",
      models: [
        { id: "claude-opus-5-5", name: "Opus 5.5" },
        { id: "claude-sonnet-5-5", name: "Sonnet 5.5" },
      ],
    },
  ];
  const snapshot = {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
  } as never;

  // Another tab overwrites localStorage with Sonnet 5.5 for the same harness and folder.
  dom.window.localStorage.setItem(
    "cmux.acpmux.lastPick",
    JSON.stringify({
      global: { harness: "claude-sr2", model: "claude-sonnet-5-5" },
      folders: { [FOLDER_A]: { harness: "claude-sr2", model: "claude-sonnet-5-5" } },
      harnesses: { "claude-sr2": "claude-sonnet-5-5" },
      picked: true,
      seq: 10,
    }),
  );

  // This open page's snapshotted `remembered` is still Opus 5.5; even with `harnessesListed = true`,
  // `newTabStart` must keep Opus 5.5 instead of re-reading Sonnet 5.5 from localStorage.
  const shown = newTabStart(
    snapshot,
    [{ id: "claude-sr2", name: "Claude (sr2)" }],
    undefined,
    FOLDER_A,
    { harness: "claude-sr2", model: "claude-opus-5-5" },
    true,
  );
  expect(shown.harness).toBe("claude-sr2");
  expect(shown.snapshot.summary?.model).toBe("claude-opus-5-5");
});

test("an open Cloud composer stays on its model when another tab writes cloudLastPick, until spare adoption", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useCloudLastPick, refreshCloudLastPickForAdoption } =
    await import("../src/agent-session/acpmux/cloudLastPick");

  dom.window.localStorage.setItem(
    "cmux.acpmux.cloudLastPick",
    JSON.stringify({ pick: { harness: "claude", model: "claude-opus-5-5", effort: "high" }, picked: true }),
  );

  let rerender!: () => void;
  function Probe() {
    const [, bump] = useState(0);
    rerender = () => bump((n) => n + 1);
    const pick = useCloudLastPick();
    return <p>{`${pick?.harness ?? ""}:${pick?.model ?? ""}:${pick?.effort ?? ""}`}</p>;
  }

  root = createRoot(host);
  await act(async () => root!.render(<Probe />));
  expect(host.textContent).toBe("claude:claude-opus-5-5:high");

  await act(async () => {
    otherTabWrites("cmux.acpmux.cloudLastPick", {
      pick: { harness: "antigravity", model: "gemini-4-neon", effort: "medium" },
      picked: true,
    });
  });
  expect(host.textContent).toBe("claude:claude-opus-5-5:high");

  await act(async () => rerender());
  expect(host.textContent).toBe("claude:claude-opus-5-5:high");

  await act(async () => refreshCloudLastPickForAdoption());
  expect(host.textContent).toBe("antigravity:gemini-4-neon:medium");
});

test("an open composer keeps its permission mode when another tab writes newChatMode, until spare adoption", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useNewChatMode, refreshNewChatModesForAdoption } = await import("../src/agent-session/acpmux/newChatMode");

  dom.window.localStorage.setItem(
    "cmux.agentPane.newChatMode.v1",
    JSON.stringify({ local: { claude: "bypassPermissions" } }),
  );

  let rerender!: () => void;
  function Probe() {
    const [, bump] = useState(0);
    rerender = () => bump((n) => n + 1);
    const mode = useNewChatMode("local", "claude");
    return <p>{mode ?? "none"}</p>;
  }

  root = createRoot(host);
  await act(async () => root!.render(<Probe />));
  expect(host.textContent).toBe("bypassPermissions");

  await act(async () => {
    otherTabWrites("cmux.agentPane.newChatMode.v1", { local: { claude: "default" } });
  });
  expect(host.textContent).toBe("bypassPermissions");

  await act(async () => rerender());
  expect(host.textContent).toBe("bypassPermissions");

  await act(async () => refreshNewChatModesForAdoption());
  expect(host.textContent).toBe("default");
});

test("newTabStart fallback harness stays isolated from another tab's write when given rememberedModelFor", async () => {
  const { newTabStart } = await import("../src/agent-session/acpmux/newtab/chipDefaults");
  const snapshot = {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog: [
      {
        id: "claude",
        name: "Claude Code",
        models: [
          { id: "claude-opus-5-5", name: "Opus 5.5" },
          { id: "claude-sonnet-5-5", name: "Sonnet 5.5" },
        ],
      },
    ],
  } as unknown as AcpmuxSnapshot;

  // Another tab writes a pick for the fallback harness `claude` in localStorage.
  dom.window.localStorage.setItem(
    "cmux.acpmux.lastPick",
    JSON.stringify({
      global: { harness: "claude", model: "claude-sonnet-5-5" },
      folders: { [FOLDER_A]: { harness: "claude", model: "claude-sonnet-5-5" } },
      harnesses: { claude: "claude-sonnet-5-5" },
      picked: true,
      seq: 11,
    }),
  );

  // This open page had no pick for `claude` when mounted (its remembered harness `removed-agent` is
  // not in catalog, so `newTabStart` falls back to `claude`). Passing the page's isolated lookup
  // keeps `claude` on its catalog first model instead of leaking Sonnet 5.5 from localStorage.
  const shown = newTabStart(
    snapshot,
    [{ id: "claude", name: "Claude Code" }],
    undefined,
    FOLDER_A,
    { harness: "removed-agent", model: "other" },
    true,
    () => undefined,
  );
  expect(shown.harness).toBe("claude");
  expect(shown.snapshot.summary?.model).toBe("claude-opus-5-5");
});

test("Cloud send helpers honor page-scoped snapshots instead of re-reading another tab's localStorage", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useCloudLastPick } = await import("../src/agent-session/acpmux/cloudLastPick");
  const { useNewChatModes } = await import("../src/agent-session/acpmux/newChatMode");
  const { cloudStartPick, clearCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  const { cloudSendAgent, clearCloudModePick } = await import("../src/agent-session/acpmux/cloudModePick");

  clearCloudAgentPick();
  clearCloudModePick();

  dom.window.localStorage.setItem(
    "cmux.acpmux.cloudLastPick",
    JSON.stringify({ pick: { harness: "claude", model: "claude-opus-5-5", effort: "high" }, picked: true }),
  );
  dom.window.localStorage.setItem(
    "cmux.agentPane.newChatMode.v1",
    JSON.stringify({ cloud: { claude: "bypassPermissions" } }),
  );

  let readSend!: () => { harness?: string; model?: string; mode?: string; cloudOnly?: true };
  function Probe() {
    const cloudLast = useCloudLastPick();
    const modeFor = useNewChatModes();
    readSend = () => {
      const pick = cloudStartPick({ harness: "claude" }, cloudLast ?? null);
      return cloudSendAgent("claude", pick.harness, pick.model, true, modeFor("cloud", pick.harness) ?? null);
    };
    return <p>{cloudLast?.model ?? "none"}</p>;
  }

  root = createRoot(host);
  await act(async () => root!.render(<Probe />));

  // Another tab overwrites both Cloud last pick and Cloud permission mode.
  await act(async () => {
    otherTabWrites("cmux.acpmux.cloudLastPick", {
      pick: { harness: "antigravity", model: "gemini-4-neon", effort: "low" },
      picked: true,
    });
    otherTabWrites("cmux.agentPane.newChatMode.v1", {
      cloud: { claude: "default", antigravity: "default" },
    });
  });

  // This already-open composer still sends with its own snapshotted Cloud agent, model, and mode.
  expect(readSend()).toEqual({
    harness: "claude",
    model: "claude-opus-5-5",
    mode: "bypassPermissions",
    cloudOnly: true,
  });
});

test("cloudStartPick and cloudPickShown with an explicit null snapshot do not fall back to another tab's cloudLastPick", async () => {
  const { cloudPickShown, cloudStartPick, clearCloudAgentPick } =
    await import("../src/agent-session/acpmux/cloudAgentPick");

  clearCloudAgentPick();
  // Another tab writes a Cloud pick to localStorage after this page mounted with no Cloud pick.
  dom.window.localStorage.setItem(
    "cmux.acpmux.cloudLastPick",
    JSON.stringify({ pick: { harness: "antigravity", model: "gemini-4-neon" }, picked: true }),
  );

  expect(cloudStartPick({ harness: "claude", model: "claude-opus-5-5" }, null)).toEqual({
    harness: "claude",
    model: "claude-opus-5-5",
  });
  expect(cloudPickShown({ harness: "claude", model: "claude-opus-5-5" }, undefined, null)).toEqual({
    harness: "claude",
    model: "claude-opus-5-5",
  });
});
