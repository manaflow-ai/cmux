import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { CloudStart, CloudStartAnswer } from "./cloudRun";
import {
  CLOUD_V2_HARNESS,
  cloudV2BrowserOpen,
  cloudV2Meta,
  cloudV2Model,
  cloudV2On,
  cloudV2Start,
  cloudV2StartMode,
  type CloudV2Browser,
  type CloudV2Port,
} from "./cloudV2";

type Opened = Parameters<CloudV2Port["open"]>;

function port(over: Partial<CloudV2Port> & { catalog?: string[] } = {}) {
  const opened: Opened[] = [];
  const sent: { text: string; chips: number }[] = [];
  const catalog = over.catalog ?? ["claude", CLOUD_V2_HARNESS];
  const value: CloudV2Port = {
    on: () => cloudV2On(catalog.map((id) => ({ id }))),
    family: (harness) => (harness === "claude-sr" ? "claude" : undefined),
    open: async (...args) => {
      opened.push(args);
      return { sessionId: "s1" };
    },
    ...over,
  };
  // The prompt goes with the open (the switch holds it and sends it to the chat it opened).
  const open = value.open;
  value.open = (harness, folder, picks, prompt) => {
    const answer = open(harness, folder, picks, prompt);
    void answer.then(
      (result) => "sessionId" in result && sent.push({ text: prompt.text, chips: prompt.attachments.length }),
      () => undefined,
    );
    return answer;
  };
  return { value, opened, sent };
}

function host() {
  const starts: CloudStart[] = [];
  const start = (request: CloudStart): Promise<CloudStartAnswer> => {
    starts.push(request);
    return Promise.resolve({ ok: true });
  };
  return { start, starts };
}

test("off (acpmux lists no cloud-v2 harness): the start is the host's, untouched", async () => {
  const classic = host();
  const v2 = port({ catalog: ["claude", "codex"] });
  const start = cloudV2Start(classic.start, v2.value);
  const request: CloudStart = {
    task: "fix it",
    cwd: "/Users/me/paint",
    harness: "claude",
    model: "sonnet",
    size: "md",
  };
  expect(await start(request, "k1")).toEqual({ ok: true });
  expect(classic.starts).toEqual([request]);
  expect(v2.opened).toEqual([]);
  expect(v2.sent).toEqual([]);
  expect(cloudV2On(undefined)).toBe(false);
  expect(cloudV2On([])).toBe(false);
});

test("on: a Cloud send opens a chat on the bridge harness with the picks, then sends the prompt there", async () => {
  const classic = host();
  const v2 = port();
  const start = cloudV2Start(classic.start, v2.value);
  const answer = await start(
    {
      task: "fix it",
      cwd: "/Users/me/paint",
      harness: "codex",
      model: "gpt-x",
      mode: "plan",
      effort: "high",
      size: "lg",
    },
    "k1",
  );
  expect(answer).toEqual({ ok: true });
  expect(classic.starts).toEqual([]);
  expect(v2.opened).toEqual([
    [
      CLOUD_V2_HARNESS,
      "/Users/me/paint",
      { model: "codex/gpt-x", mode: "plan", options: { effort: "high", cloud_machine_size: "lg" } },
      { text: "fix it", attachments: [] },
    ],
  ]);
  expect(v2.sent).toEqual([{ text: "fix it", chips: 0 }]);
});

test("on: a start with no folder, or a repository with no folder on this Mac, opens in no folder", async () => {
  const v2 = port();
  const start = cloudV2Start(host().start, v2.value);
  await start({ task: "a", home: true });
  await start({ task: "b", cwd: "github:acme/paint" });
  expect(v2.opened.map((call) => call[1])).toEqual([null, null]);
  // No pick names nothing: the bridge's own agent, model, effort and size start. No folder is said outright, so the
  // bridge does not bring the folder acpmux opened the chat in.
  // No option says "no folder": the port opens such a chat in no project (App.tsx `noProject`).
  expect(v2.opened[0]?.[2]).toEqual({ options: {} });
});

test("on: a chat that does not open fails the start in the switch's words and sends nothing", async () => {
  const v2 = port({ open: async () => ({ error: "Cloud v2 is not reachable at http://127.0.0.1:4780" }) });
  const classic = host();
  const answer = await cloudV2Start(classic.start, v2.value)({ task: "fix it", home: true });
  expect(answer).toEqual({
    ok: false,
    code: "cloud_start_failed",
    message: "Cloud v2 is not reachable at http://127.0.0.1:4780",
    retryable: true,
  });
  expect(v2.sent).toEqual([]);
  expect(classic.starts).toEqual([]);
  const thrown = port({
    open: async () => {
      throw new Error("no link");
    },
  });
  expect(await cloudV2Start(classic.start, thrown.value)({ task: "x", home: true })).toEqual({
    ok: false,
    code: "cloud_start_failed",
    message: "no link",
    retryable: true,
  });
});

test("on: one start at a time; another Return during it starts nothing", async () => {
  let release!: (value: { sessionId: string }) => void;
  const v2 = port({ open: () => new Promise((resolve) => (release = resolve)) });
  const start = cloudV2Start(host().start, v2.value);
  const first = start({ task: "one", home: true });
  expect(start({ task: "two", home: true })).toBeUndefined();
  release({ sessionId: "s1" });
  expect(await first).toEqual({ ok: true });
  expect(v2.sent).toEqual([{ text: "one", chips: 0 }]);
  expect(start({ task: "three", home: true })).toBeDefined();
});

test("the bridge's model id names the agent the Cloud pick shows", () => {
  expect(cloudV2Model("claude", undefined, "sonnet")).toBe("claude/sonnet");
  expect(cloudV2Model("claude-sr", "claude", "opus")).toBe("claude/opus");
  expect(cloudV2Model("codex", "codex", undefined)).toBe("codex/default");
  // An agent Cloud v2 does not run, or no pick: the bridge's default.
  expect(cloudV2Model("gemini", "gemini", "gemini-pro")).toBeUndefined();
  expect(cloudV2Model(undefined, undefined, "sonnet")).toBeUndefined();
});

test("the pane puts Cloud v2 in front of its Cloud start and reserves no machine of the current Cloud for it", () => {
  const source = readFileSync(join(import.meta.dir, "App.tsx"), "utf8");
  expect(source).toMatch(/const \[startCloudOrV2\] = useState\(\(\) =>\s*cloudV2Start\(startCloud, \{/);
  expect(source).toMatch(/startCloud: startCloudOrV2,/);
  expect(source).toMatch(/cloudPicked && cloudOfferable && !cloudV2On\(snapshot\.catalog\)/);
  expect(source).toMatch(/mode === "cloud" && cloudOffered && !cloudV2On\(snapshot\.catalog\)/);
});

test("on: a start that picked no mode goes in the mode the Mode chip showed, never this Mac's start mode", async () => {
  // The start names the mode the chip reads (harnessModes.ts `cloudStartMode`), so the two cannot differ. Since
  // cmux#73194 Cloud's start mode for Claude Code is Bypass permissions (before: Auto), and v2 follows it.
  const v2 = port();
  const start = cloudV2Start(host().start, v2.value);
  await start({ task: "a", cwd: "/Users/me/paint", harness: "claude", model: "claude-opus-5-5" });
  await start({ task: "b", cwd: "/Users/me/paint", harness: "codex" });
  await start({ task: "c", cwd: "/Users/me/paint", harness: "claude", mode: "default" });
  expect(v2.opened.map((call) => call[2].mode)).toEqual(["bypassPermissions", "agent-full-access", "default"]);
  expect(cloudV2StartMode("claude/default")).toBe("bypassPermissions");
  // An agent the page has no menu for, or no agent: the machine decides.
  expect(cloudV2StartMode(undefined)).toBeUndefined();
  expect(cloudV2StartMode("opus")).toBeUndefined();
});

describe("a v2 chat's Cloud browser", () => {
  const route: CloudV2Browser = {
    machine: "m_1",
    host: "127.0.0.1",
    port: 41000,
    username: "v2-ab",
    password: "s".repeat(64),
  };

  test("the bridge's route is read only when it is a local proxy with a full secret", () => {
    expect(cloudV2Meta({ "cmux.cloud": { backend: "v2", browser: route } })?.browser).toEqual(route);
    for (const bad of [
      { ...route, host: "10.0.0.1" },
      { ...route, port: 0 },
      { ...route, port: 70000 },
      { ...route, password: "short" },
      { ...route, machine: "" },
      null,
    ])
      expect(cloudV2Meta({ "cmux.cloud": { backend: "v2", browser: bad } })?.browser).toBeUndefined();
  });

  test("Browser opens a tab beside the chat that names the machine and its proxy", () => {
    const open = cloudV2BrowserOpen({ harness: "cloud-v2", cloudV2: { browser: route } }, "Cloud");
    expect(open).toEqual({
      kind: "browser",
      text: "",
      beside: true,
      machine: {
        id: "m_1",
        name: "Cloud",
        proxy: { host: "127.0.0.1", port: 41000, username: "v2-ab", password: "s".repeat(64) },
      },
    });
  });

  test("a v2 chat with no route yet opens nothing; any other chat keeps the app's own Browser", () => {
    expect(cloudV2BrowserOpen({ harness: "cloud-v2", cloudV2: {} }, "Cloud")).toBe("starting");
    expect(cloudV2BrowserOpen({ harness: "cloud-v2" }, "Cloud")).toBe("starting");
    expect(cloudV2BrowserOpen({ harness: "claude" }, "Cloud")).toBeUndefined();
    expect(cloudV2BrowserOpen(undefined, "Cloud")).toBeUndefined();
  });
});
