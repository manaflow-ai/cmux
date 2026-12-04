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
  cloudV2PickerEntries,
  cloudV2StartHeld,
  cloudV2StartPush,
  cloudV2Summary,
  cloudV2Terminal,
  isCloudV2Chat,
} from "./cloudV2";
import { modelIdName } from "./defaultChoice";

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
  const v2: { harness: string; hostKind: "local" | "cloud"; host: string; model: string } = {
    harness: CLOUD_V2_HARNESS,
    hostKind: "local",
    host: "My Mac",
    model: "claude/claude-opus-5-5",
  };
  expect(cloudV2Summary(v2, "Cloud")).toEqual({ ...v2, hostKind: "cloud", host: "Cloud" });
  expect(isCloudV2Chat(v2)).toBe(true);
  expect(isCloudV2Chat(local)).toBe(false);
});

test("the model chip names the model, not the bridge's `<agent>/<model>` id", () => {
  const t = ((key: string, vars?: { name?: string }) => `${key}:${vars?.name ?? ""}`) as never;
  expect(modelIdName("claude/claude-opus-5-5", t)).toBe("Opus 5.5");
  expect(modelIdName("claude-haiku-4-5-20251001", t)).toBe("Haiku 4.5");
  expect(modelIdName("codex/gpt-5", t)).toBe("codex/gpt-5");
  expect(cloudV2Agent("claude/claude-opus-5-5")).toBe("claude");
  expect(cloudV2Agent("claude")).toBeUndefined();
  expect(cloudV2Agent("gemini/pro")).toBeUndefined();
  expect(cloudV2ModelId("codex/gpt-5")).toBe("gpt-5");
  expect(cloudV2ModelId("opus")).toBe("opus");
});

test("the model picker never lists the bridge as an agent: a new chat hides it, a v2 chat shows its agent's name", () => {
  const entries = [
    { id: "claude", name: "Claude Code" },
    { id: "codex", name: "Codex" },
    { id: CLOUD_V2_HARNESS, name: "Cloud v2" },
  ];
  const names: Record<string, string> = { claude: "Claude Code", codex: "Codex" };
  const name = (agent: string) => names[agent];
  expect(cloudV2PickerEntries(entries, { harness: "claude" }, name).map((e) => e.id)).toEqual(["claude", "codex"]);
  expect(cloudV2PickerEntries(entries, undefined, name).map((e) => e.id)).toEqual(["claude", "codex"]);
  expect(cloudV2PickerEntries(entries, { harness: CLOUD_V2_HARNESS, model: "codex/default" }, name)).toEqual([
    { id: CLOUD_V2_HARNESS, name: "Codex" },
  ]);
  // An agent the page cannot name keeps the entry's own name.
  expect(cloudV2PickerEntries(entries, { harness: CLOUD_V2_HARNESS }, name)).toEqual([
    { id: CLOUD_V2_HARNESS, name: "Cloud v2" },
  ]);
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
