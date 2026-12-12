// A Cloud v2 chat on the page (cloudV2.ts): it draws as a Cloud chat running the agent the person picked, never as
// a local chat on an agent called "Cloud v2". The start itself is cloudV2.test.ts.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  CLOUD_V2_HARNESS,
  cloudV2Agent,
  cloudV2Meta,
  cloudV2ModelId,
  cloudV2OwnModels,
  cloudV2PickerEntries,
  cloudV2StartHeld,
  cloudV2StartPush,
  cloudV2Summary,
  cloudV2Terminal,
  isCloudV2Chat,
  cloudV2Icon,
  cloudV2ModelName,
  cloudV2PickerCatalog,
  cloudV2Sessions,
} from "./cloudV2";
import { modelIdName } from "./defaultChoice";
import { chatMachine, chatOnThisMac } from "./chatMachine";
import { headerState, resetHeaderStateForTests, setHeaderState, setPagePlace } from "./header/headerState";
import { machineWhere } from "./machine/machineChipModel";

test("the start reads the catalog the pane fetched, never the client's own snapshot (which carries none)", () => {
  // The bug: `on` read `snapshotRef.current.catalog`, always empty, so in the app a Cloud send never reached v2
  // and the current Cloud's "Connect Claude" card blocked it.
  const source = readFileSync(join(import.meta.dir, "App.tsx"), "utf8");
  expect(source).toMatch(/on: \(\) => cloudV2On\(catalogRef\.current\),/);
  expect(source).toMatch(/family: \(harness\) => catalogRef\.current\.find\(/);
  expect(source).not.toMatch(/cloudV2On\(snapshotRef\.current/);
});

test("a v2 chat's summary is a Cloud chat's; any other chat's summary is the same object", () => {
  const local = { harness: "claude", hostKind: "local" as const, host: "My Mac" };
  expect(cloudV2Summary(local, "Cloud")).toBe(local);
  expect(cloudV2Summary(undefined, "Cloud")).toBeUndefined();
  const v2: { harness: string; hostKind: "local" | "cloud"; host: string; model: string; family?: string } = {
    harness: CLOUD_V2_HARNESS,
    hostKind: "local",
    host: "My Mac",
    model: "claude/claude-opus-5-5",
  };
  // Its family is the agent it runs, so its mark, mode menu and model rows are Claude Code's.
  expect(cloudV2Summary(v2, "Cloud")).toEqual({ ...v2, hostKind: "cloud", host: "Cloud", family: "claude" });
  // An agent not known yet: Cloud all the same.
  expect(cloudV2Summary({ ...v2, model: "default" }, "Cloud")).toEqual({
    ...v2,
    model: "default",
    hostKind: "cloud",
    host: "Cloud",
  });
  expect(isCloudV2Chat(v2)).toBe(true);
  expect(isCloudV2Chat(local)).toBe(false);
});

test("the model chip names the model, not the bridge's `<agent>/<model>` id", () => {
  const t = ((key: string, vars?: { name?: string }) => `${key}:${vars?.name ?? ""}`) as never;
  expect(modelIdName("claude/claude-opus-5-5", t)).toBe("Opus 5.5");
  expect(modelIdName("claude-haiku-4-5-20251001", t)).toBe("Haiku 4.5");
  expect(modelIdName("claude/claude-opus-5-5[1m]", t)).toBe("model.wideContext:Opus 5.5");
  expect(modelIdName("codex/gpt-5", t)).toBe("gpt-5");
  expect(modelIdName("openrouter/gpt-5", t)).toBe("openrouter/gpt-5");
  expect(cloudV2Agent("claude/claude-opus-5-5")).toBe("claude");
  expect(cloudV2Agent("claude")).toBeUndefined();
  expect(cloudV2Agent("gemini/pro")).toBeUndefined();
  expect(cloudV2ModelId("codex/gpt-5")).toBe("gpt-5");
  expect(cloudV2ModelId("opus")).toBe("opus");
});

test("the model picker never lists the bridge as an agent: a new chat hides it, a v2 chat shows its agent's name", () => {
  const entries: { id: string; name: string; mark?: string }[] = [
    { id: "claude", name: "Claude Code" },
    { id: "codex", name: "Codex" },
    { id: CLOUD_V2_HARNESS, name: "Cloud v2" },
  ];
  const names: Record<string, string> = { claude: "Claude Code", codex: "Codex" };
  const name = (agent: string) => names[agent];
  expect(cloudV2PickerEntries(entries, { harness: "claude" }, name).map((e) => e.id)).toEqual(["claude", "codex"]);
  expect(cloudV2PickerEntries(entries, undefined, name).map((e) => e.id)).toEqual(["claude", "codex"]);
  // The entry's mark is the agent's: its rail tab and the account's corner never draw the bridge's "CV".
  expect(cloudV2PickerEntries(entries, { harness: CLOUD_V2_HARNESS, model: "codex/default" }, name)).toEqual([
    { id: CLOUD_V2_HARNESS, name: "Codex", mark: "codex" },
  ]);
  // An entry with a family takes the agent's, so the picker draws the agent's mark.
  expect(
    cloudV2PickerEntries(
      [
        { id: CLOUD_V2_HARNESS, name: "Cloud v2", family: CLOUD_V2_HARNESS } as {
          id: string;
          name: string;
          family: string;
          mark?: string;
        },
      ],
      { harness: CLOUD_V2_HARNESS, model: "claude/claude-opus-5-5" },
      name,
    ),
  ).toEqual([{ id: CLOUD_V2_HARNESS, name: "Claude Code", family: "claude", mark: "claude" }]);
  // A chat that has said no model yet: the agent it last showed, if the caller knows one.
  expect(cloudV2PickerEntries(entries, { harness: CLOUD_V2_HARNESS }, name, "claude")).toEqual([
    { id: CLOUD_V2_HARNESS, name: "Claude Code", mark: "claude" },
  ]);
  // No agent known: the caller's word for the place, else the entry's own name.
  expect(
    cloudV2PickerEntries(entries, { harness: CLOUD_V2_HARNESS }, (agent) => (agent ? names[agent] : "Cloud")),
  ).toEqual([{ id: CLOUD_V2_HARNESS, name: "Cloud" }]);
  expect(cloudV2PickerEntries(entries, { harness: CLOUD_V2_HARNESS }, name)).toEqual([
    { id: CLOUD_V2_HARNESS, name: "Cloud v2" },
  ]);
});

// The person's screenshot (2026-12-05): a running Claude chat on Cloud v2 listed "Codex default" among its models.
test("a v2 chat's picker lists its own agent's models only", () => {
  const listed = [
    { id: "claude/claude-opus-5-5", name: "Opus 5.5" },
    { id: "claude/claude-fable-5-2", name: "Fable 5.2" },
    { id: "codex/default", name: "Codex default" },
  ];
  expect(cloudV2OwnModels(listed, "claude").map((model) => model.id)).toEqual([
    "claude/claude-opus-5-5",
    "claude/claude-fable-5-2",
  ]);
  expect(cloudV2OwnModels(listed, "codex").map((model) => model.id)).toEqual(["codex/default"]);
  // An agent Cloud v2 starts no chat on is still another agent ("Gemini CLI default" in a Claude chat, 2026-12-06).
  const others = [
    ...listed,
    { id: "gemini/default", name: "Gemini CLI default" },
    { id: "pi/default", name: "Pi default" },
  ];
  expect(cloudV2OwnModels(others, "claude").map((model) => model.id)).toEqual([
    "claude/claude-opus-5-5",
    "claude/claude-fable-5-2",
  ]);
  // No agent known, or a list of bare ids (a configured list): as given.
  expect(cloudV2OwnModels(listed, undefined)).toBe(listed);
  const bare = [{ id: "opus" }, { id: "sonnet" }];
  expect(cloudV2OwnModels(bare, "claude")).toBe(bare);
  // The entry a v2 chat's picker lists carries only those.
  const [entry] = cloudV2PickerEntries(
    [{ id: CLOUD_V2_HARNESS, name: "Cloud v2", models: listed }],
    { harness: CLOUD_V2_HARNESS, model: "claude/claude-opus-5-5" },
    () => "Claude Code",
  );
  expect(entry?.models.map((model) => model.id)).toEqual(["claude/claude-opus-5-5", "claude/claude-fable-5-2"]);
});

test("with Cloud v2 off the picker's entries are the ones given", () => {
  const entries = [
    { id: "claude", name: "Claude Code" },
    { id: "codex", name: "Codex" },
  ];
  expect(cloudV2PickerEntries(entries, { harness: "claude" }, () => undefined)).toEqual(entries);
});

test("what the bridge says about a thread: only a v2 `cmux.cloud` meta, nulls dropped", () => {
  expect(cloudV2Meta(undefined)).toBeUndefined();
  expect(cloudV2Meta({ acpmux: {} })).toBeUndefined();
  expect(cloudV2Meta({ "cmux.cloud": { backend: "v1", threadId: "x" } })).toBeUndefined();
  expect(
    cloudV2Meta({
      "cmux.cloud": {
        backend: "v2",
        threadId: "th_1",
        machineId: null,
        stage: "clone",
        status: "starting",
        terminal: null,
        marks: {},
      },
    }),
  ).toEqual({ threadId: "th_1", stage: "clone", status: "starting" });
});

test("the start card follows the thread's start stages and stays until the agent runs", () => {
  expect(cloudV2StartPush("k", { stage: "machine" })).toEqual({ key: "k", step: "machine" });
  expect(cloudV2StartPush("k", { stage: "clone" })).toEqual({ key: "k", step: "folder" });
  expect(cloudV2StartPush("k", { stage: "folder" })).toEqual({ key: "k", step: "folder" });
  expect(cloudV2StartPush("k", { stage: "setup" })).toEqual({ key: "k", step: "folder" });
  expect(cloudV2StartPush("k", { stage: "harness" })).toEqual({ key: "k", step: "opening" });
  expect(cloudV2StartPush("k", { status: "running" })).toEqual({ key: "k", step: "opening", initialized: true });
  expect(cloudV2StartPush("k", { status: "starting" })).toBeUndefined();

  const chat = (cloudV2?: Parameters<typeof cloudV2StartPush>[1]) => ({ harness: CLOUD_V2_HARNESS, cloudV2 });
  // The prompt row draws at once, long before the machine is up: the card is held while the thread starts.
  expect(cloudV2StartHeld(chat(), true)).toBe(true);
  expect(cloudV2StartHeld(chat({ status: "starting", stage: "machine" }), true)).toBe(true);
  expect(cloudV2StartHeld(chat({ status: "running" }), true)).toBe(false);
  expect(cloudV2StartHeld(chat({ status: "starting" }), false)).toBe(false);
  // Any other chat is never held.
  expect(cloudV2StartHeld({ harness: "claude" }, true)).toBe(false);
});

test("the terminal button opens the machine's shell only for a v2 chat whose bridge named the command", () => {
  const command = "env X=1 term --thread th_1";
  expect(cloudV2Terminal({ harness: CLOUD_V2_HARNESS, cloudV2: { terminal: command } })).toBe(command);
  expect(cloudV2Terminal({ harness: CLOUD_V2_HARNESS, cloudV2: {} })).toBeUndefined();
  expect(cloudV2Terminal({ harness: "claude", cloudV2: { terminal: "x" } })).toBeUndefined();
  expect(cloudV2Terminal(undefined)).toBeUndefined();
});

const say = ((key: string, vars?: { name?: string }) =>
  key === "model.wideContext" ? `${vars?.name} 1M` : key) as never;

test("the model chip and picker name a v2 model as its agent's, with the agent's levels", () => {
  const row = (id: string, name: string, extra: Record<string, unknown> = {}) => ({
    id,
    name,
    shortName: name,
    efforts: [] as string[],
    searchText: id,
    ...extra,
  });
  const catalog = {
    provisional: false,
    harnesses: [
      {
        id: "claude",
        family: "claude",
        acpmuxHarness: "claude",
        models: [
          row("claude-opus-5-5", "Opus 5.5", {
            shortName: "Opus",
            efforts: ["low", "medium", "high"],
            defaultEffort: "medium",
          }),
        ],
      },
      {
        id: CLOUD_V2_HARNESS,
        family: CLOUD_V2_HARNESS,
        acpmuxHarness: CLOUD_V2_HARNESS,
        models: [
          // The names the bridge reported: the id again, the bare id, a real name.
          row("claude/claude-opus-5-5", "claude/claude-opus-5-5"),
          row("claude/claude-sonnet-5", "claude-sonnet-5"),
          row("codex/gpt-6", "GPT-6"),
        ],
      },
    ],
  };
  const shown = cloudV2PickerCatalog(catalog, (bare) => modelIdName(bare, say));
  const models = shown.harnesses[1]!.models;
  expect(models.map((model) => [model.id, model.name])).toEqual([
    ["claude/claude-opus-5-5", "Opus 5.5"],
    ["claude/claude-sonnet-5", "Sonnet 5"],
    ["codex/gpt-6", "GPT-6"],
  ]);
  // The agent's own row lends its levels and short name; the id stays the bridge's.
  expect(models[0]).toMatchObject({ shortName: "Opus", efforts: ["low", "medium", "high"], defaultEffort: "medium" });
  // The person's screenshot (2026-12-06): "Opus 5.5 claude/opus" and "Opus 5.5 claude/claude-opus-5-5" in one
  // list. The machine listed the short id, the bridge added the chat's own release id: one model, one row, and
  // the chat's own id is the one kept so its row is the checked one.
  const twice = {
    ...catalog,
    harnesses: [
      {
        ...catalog.harnesses[0]!,
        // The agent's own list: the short id's row (it says its release) and the release's own row.
        models: [
          row("opus", "Opus 5.5", { release: "claude-opus-5-5" }),
          row("sonnet", "Sonnet 5.5"),
          row("claude-opus-5-5", "Opus 5.5"),
        ],
      },
      {
        ...catalog.harnesses[1]!,
        models: [
          row("claude/opus", "Opus"),
          row("claude/sonnet", "Sonnet"),
          row("claude/claude-opus-5-5", "claude-opus-5-5"),
        ],
      },
    ],
  };
  const namedTwice = (current?: string) =>
    cloudV2PickerCatalog(twice, (bare) => modelIdName(bare, say), "claude", current).harnesses[1]!.models.map(
      (model) => [model.id, model.name],
    );
  expect(namedTwice("claude/claude-opus-5-5")).toEqual([
    ["claude/sonnet", "Sonnet 5.5"],
    ["claude/claude-opus-5-5", "Opus 5.5"],
  ]);
  expect(namedTwice("claude/sonnet")).toEqual([
    ["claude/opus", "Opus 5.5"],
    ["claude/sonnet", "Sonnet 5.5"],
  ]);
  // The other harnesses are the same objects; a catalog with no bridge is the same catalog.
  expect(shown.harnesses[0]).toBe(catalog.harnesses[0]);
  const plain = { provisional: false, harnesses: [catalog.harnesses[0]!] };
  expect(cloudV2PickerCatalog(plain, (bare) => bare)).toBe(plain);

  expect(
    cloudV2ModelName("claude/claude-opus-5-5", "claude/claude-opus-5-5", undefined, (b) => modelIdName(b, say)),
  ).toBe("Opus 5.5");
  expect(cloudV2ModelName("codex/gpt-6", "GPT-6", undefined, (b) => b)).toBe("GPT-6");
  expect(cloudV2ModelName("codex/gpt-6", "GPT-6", { name: "GPT 6" }, (b) => b)).toBe("GPT 6");
});

test("the chat list reads each v2 chat as Cloud and its agent; other rows and an unchanged list keep their identity", () => {
  type Entry = {
    sessionId: string;
    harness: string;
    hostKind?: "local" | "cloud";
    host?: string;
    model?: string;
    family?: string;
  };
  const local: Entry = { sessionId: "a", harness: "claude", hostKind: "local" };
  const v2: Entry = { sessionId: "b", harness: CLOUD_V2_HARNESS, hostKind: "local", model: "codex/gpt-6" };
  const plain = [local];
  expect(cloudV2Sessions(plain, "Cloud")).toBe(plain);
  const shown = cloudV2Sessions([local, v2], "Cloud");
  expect(shown[0]).toBe(local);
  expect(shown[1]).toEqual({ ...v2, hostKind: "cloud", host: "Cloud", family: "codex" });
  expect(cloudV2Sessions([local, v2], "Cloud")[1]).toBe(shown[1]);
});

test("the footer chip, Session Info and every 'on this Mac' check read a v2 chat as Cloud", () => {
  const summary = cloudV2Summary(
    { sessionId: "s", harness: CLOUD_V2_HARNESS, hostKind: "local" as const, model: "claude/claude-opus-5-5" },
    "Cloud",
  );
  expect(chatMachine(summary, "My Mac")).toMatchObject({ kind: "cloud", icon: "cloud" });
  expect(chatOnThisMac(summary)).toBe(false);
});

test("the App's place says This Mac for a v2 chat (a bridge session here): the page's place wins while it shows one", () => {
  try {
    // The bug: the chip read "This Mac" with a green dot, from the App's `place` (`at: local`).
    const app = {
      place: { mode: "local", at: "local" },
      moveTargets: [{ id: "m1", label: "big", kind: "cloud" }],
      version: 1,
    };
    setHeaderState(app);
    expect(headerState().place?.at).toBe("local");
    setPagePlace(true);
    expect(headerState().place).toBeUndefined();
    expect(headerState().moveTargets).toEqual([]);
    expect(machineWhere(headerState().place, { kind: "cloud" })).toEqual({ kind: "cloud" });
    // A push while the page holds the place: kept, not shown.
    setHeaderState({ ...app, place: { mode: "auto", at: "local" }, pinned: true, version: 2 });
    expect(headerState().place).toBeUndefined();
    expect(headerState().pinned).toBe(true);
    // Another chat in the pane: the App's latest place again.
    setPagePlace(false);
    expect(headerState().place?.mode).toBe("auto");
    expect(headerState().moveTargets.map((target) => target.id)).toEqual(["m1"]);
    // Another view is untouched.
    setPagePlace(true, "other");
    expect(headerState().place?.mode).toBe("auto");
  } finally {
    resetHeaderStateForTests();
  }
});

test("a v2 chat takes its agent's mark once, so the tab and its card draw Claude or Codex, never the bridge's", () => {
  expect(cloudV2Icon({ harness: CLOUD_V2_HARNESS, model: "claude/claude-opus-5-5" })).toBe("claude");
  expect(cloudV2Icon({ harness: CLOUD_V2_HARNESS, model: "codex/default" })).toBe("codex");
  // The agent unknown yet, a mark already set (the person's or this one), any other chat: nothing.
  expect(cloudV2Icon({ harness: CLOUD_V2_HARNESS, model: "default" })).toBeUndefined();
  expect(cloudV2Icon({ harness: CLOUD_V2_HARNESS, model: "claude/x", icon: { kind: "emoji" } })).toBeUndefined();
  expect(cloudV2Icon({ harness: "claude", model: "claude/x" })).toBeUndefined();
  const source = readFileSync(join(import.meta.dir, "App.tsx"), "utf8");
  expect(source).toMatch(/directClient\.current\?\.setSessionIcon\(cloudV2IconChat, cloudV2IconFor\)/);
  expect(source).toMatch(/useLayoutEffect\(\(\) => setPagePlace\(cloudV2Placed, paneView\)/);
});
