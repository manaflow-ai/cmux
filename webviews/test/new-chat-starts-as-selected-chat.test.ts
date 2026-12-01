// l10n-allow-file: test fixtures, not shipped UI.
// Cmd+N, Cmd+D and Cmd+Shift+D open a New Tab page that starts as the chat the person is on, else the
// chat they were on last (Austin 2026-12-01: Cmd+N from a chat on Fable 5.2 opened on Opus 5.5, New
// Tab's own last pick, because a pick in a started chat was never remembered after #63966).
import { beforeEach, expect, test } from "bun:test";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { importWithDom } from "./support/importWithDom";

const { lastPick, rememberPick } = await importWithDom(() => import("../src/agent-session/acpmux/lastPick"));
const { cloudLastPick } = await importWithDom(() => import("../src/agent-session/acpmux/cloudLastPick"));
const { lastNewChatPlace } = await importWithDom(() => import("../src/agent-session/acpmux/lastNewChatPlace"));
const { newTabStart } = await importWithDom(() => import("../src/agent-session/acpmux/newtab/chipDefaults"));
const { noteSelectedChat, selectedChatPlace } = await importWithDom(
  () => import("../src/agent-session/acpmux/selectedChatPick"),
);

const store = new Map<string, string>();
(globalThis as Record<string, unknown>).localStorage = {
  getItem: (key: string) => store.get(key) ?? null,
  setItem: (key: string, value: string) => void store.set(key, value),
  removeItem: (key: string) => void store.delete(key),
};
const sent: Record<string, unknown>[] = [];
(globalThis as Record<string, unknown>).window = {
  cmuxAcpmuxActions: {
    "newTab.remember": async (params: Record<string, unknown>) => void sent.push(params),
  },
};

beforeEach(() => {
  store.clear();
  sent.length = 0;
});

const models = [
  { id: "claude-opus-5-5", name: "Opus 5.5" },
  { id: "claude-fable-5-2", name: "Fable 5.2" },
];
const catalogWith = (start?: unknown) =>
  [
    { id: "claude", name: "Claude Code", models, ...(start ? { start } : {}) },
    { id: "claude-sr2", name: "Claude (sr2)", models },
  ] as unknown as AcpmuxSnapshot["catalog"];
const snapshotWith = (catalog: AcpmuxSnapshot["catalog"]) =>
  ({
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
  }) as unknown as AcpmuxSnapshot;
const FOLDER = "/Users/you/src/app";

/// The agent and model a New Tab page in `folder` starts on.
function nextNewTab(folder: string | undefined = FOLDER, catalog = catalogWith()) {
  const shown = newTabStart(
    snapshotWith(catalog),
    catalog.map(({ id, name }) => ({ id, name })),
    undefined,
    folder,
    lastPick(folder),
    true,
  );
  return { harness: shown.harness, model: shown.snapshot.summary?.model };
}

test("Cmd+N from a chat on Fable starts on Fable, not New Tab's last pick", () => {
  // New Tab last started a chat on Opus; the person is now on a chat that runs Fable.
  rememberPick({ harness: "claude-sr2", model: "claude-opus-5-5" }, FOLDER);
  noteSelectedChat({ harness: "claude-sr2", model: "claude-fable-5-2", folder: FOLDER, place: { kind: "local" } });
  expect(nextNewTab()).toEqual({ harness: "claude-sr2", model: "claude-fable-5-2" });
  // The app keeps it for the next launch and for pages it seeds.
  expect(sent.at(-1)).toEqual({ agent: "claude-sr2", model: "claude-fable-5-2", folder: FOLDER });
  expect(lastNewChatPlace()).toEqual({ kind: "local" });
});

test("a New Tab opened from no chat starts as the chat the person was on last", () => {
  noteSelectedChat({ harness: "claude", model: "claude-opus-5-5", folder: "/a", place: { kind: "local" } });
  noteSelectedChat({ harness: "claude-sr2", model: "claude-fable-5-2", folder: "/b", place: { kind: "local" } });
  // A terminal's page in another folder, or one with no folder.
  expect(nextNewTab("/elsewhere")).toEqual({ harness: "claude-sr2", model: "claude-fable-5-2" });
  expect(nextNewTab(undefined)).toEqual({ harness: "claude-sr2", model: "claude-fable-5-2" });
});

test("a model saved by a chat pick does not override the chat the person is on", () => {
  // acpmux saved Opus from an earlier chat's pick; it is the catalog's own model too, so New Tab's
  // own start (`start.newTab`) names Opus from the catalog, which is no Settings choice.
  const catalog = catalogWith({
    model: "claude-opus-5-5",
    modelSource: "saved",
    newTab: { model: "claude-opus-5-5", modelSource: "catalog" },
  });
  noteSelectedChat({ harness: "claude", model: "claude-fable-5-2", folder: FOLDER, place: { kind: "local" } });
  expect(nextNewTab(FOLDER, catalog)).toEqual({ harness: "claude", model: "claude-fable-5-2" });
});

test("focusing the same chat again remembers nothing new", () => {
  const chat = { harness: "claude", model: "claude-fable-5-2", folder: FOLDER, place: { kind: "local" as const } };
  noteSelectedChat(chat);
  const before = store.get("cmux.acpmux.lastPick");
  noteSelectedChat(chat);
  expect(sent).toHaveLength(1);
  expect(store.get("cmux.acpmux.lastPick")).toBe(before);
});

test("a Cloud chat makes the next new chat a Cloud chat on its agent, model and level", () => {
  rememberPick({ harness: "claude", model: "claude-opus-5-5" }, FOLDER);
  sent.length = 0;
  noteSelectedChat({
    harness: "codex",
    model: "gpt-6.2-sol",
    effort: "high",
    folder: "/home/cmux/work/app-123abc",
    place: { kind: "cloud" },
  });
  expect(cloudLastPick()).toEqual({ harness: "codex", model: "gpt-6.2-sol", effort: "high" });
  expect(lastNewChatPlace()).toEqual({ kind: "cloud" });
  expect(sent).toEqual([{ agent: "codex", model: "gpt-6.2-sol", effort: "high", place: "cloud" }]);
  // This Mac's own last pick stays: Cloud and This Mac keep their own buckets.
  expect(lastPick(FOLDER)).toEqual({ harness: "claude", model: "claude-opus-5-5" });
});

test("a chat on another machine names that machine as the place and no model of this Mac's", () => {
  rememberPick({ harness: "claude", model: "claude-opus-5-5" }, FOLDER);
  sent.length = 0;
  noteSelectedChat({ harness: "codex", model: "gpt-6.2-sol", folder: FOLDER, place: { kind: "machine", peer: "box" } });
  expect(lastNewChatPlace()).toEqual({ kind: "machine", peer: "box" });
  expect(lastPick(FOLDER)).toEqual({ harness: "claude", model: "claude-opus-5-5" });
  expect(sent).toEqual([]);
});

test("where a started chat runs", () => {
  const summary = (fields: Record<string, unknown>) =>
    ({ sessionId: "s", turnCount: 1, harness: "claude", ...fields }) as AcpmuxSnapshot["summary"];
  expect(selectedChatPlace({ summary: summary({}) })).toEqual({ kind: "local" });
  expect(selectedChatPlace({ summary: summary({ host: "this-mac", hostKind: "local" }) })).toEqual({ kind: "local" });
  expect(selectedChatPlace({ summary: summary({ host: "vm-1", hostKind: "cloud" }) })).toEqual({ kind: "cloud" });
  expect(selectedChatPlace({ summary: summary({}), origin: "remote", ownerCloud: true })).toEqual({ kind: "cloud" });
  expect(selectedChatPlace({ summary: summary({ peer: "box" }) })).toEqual({ kind: "machine", peer: "box" });
  expect(selectedChatPlace({ summary: summary({ peer: "vm" }), peerKinds: { vm: "cloud" } })).toEqual({
    kind: "cloud",
  });
  // The app's wire to another machine's acpmux (an SSH workspace): no place this Mac's New Tab names.
  expect(selectedChatPlace({ summary: summary({}), origin: "remote" })).toBeUndefined();
});
