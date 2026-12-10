import { describe, expect, test } from "bun:test";
import { AUTO_ENVIRONMENT } from "./cloudEnvironmentChoice";
import {
  refreshCloudEnvironments,
  resetCloudEnvironmentCacheForTest,
  resolveCloudEnvironmentForStart,
} from "./cloudOptions/envQuick";
import { environmentRows } from "./cloudTeamEnvironments";
import type { CloudEnvironment } from "../../pages/cloud/environmentModel";
import { CLOUD_V2_OPTION } from "./cloudV2Moves";
import {
  cloudV2Machine,
  cloudV2PendingChip,
  CLOUD_V2_HARNESS,
  cloudV2BrowserOpen,
  cloudV2TerminalName,
  cloudV2TerminalOpen,
  cloudV2Meta,
  cloudV2Model,
  cloudV2On,
  cloudV2RefusalAnswer,
  cloudV2RepositoryWords,
  cloudV2Start,
  cloudV2StartMode,
  type CloudV2Browser,
  type CloudV2Port,
  cloudV2ModelUnnamed,
  cloudV2ToolCommand,
  cloudV2Stage,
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

test("a build with no bridge (acpmux lists no cloud-v2 harness) has no Cloud: the start fails, and opens nothing", async () => {
  const v2 = port({ catalog: ["claude", "codex"] });
  const start = cloudV2Start(v2.value);
  expect(await start({ task: "fix it", cwd: "/Users/me/paint", harness: "claude" }, "k1")).toEqual({
    ok: false,
    code: "cloud_start_failed",
  });
  expect(v2.opened).toEqual([]);
  expect(v2.sent).toEqual([]);
  expect(cloudV2On(undefined)).toBe(false);
  expect(cloudV2On([])).toBe(false);
});

test("on: a Cloud send opens a chat on the bridge harness with the picks, then sends the prompt there", async () => {
  const v2 = port();
  const start = cloudV2Start(v2.value);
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
  expect(v2.opened).toEqual([
    [
      CLOUD_V2_HARNESS,
      "/Users/me/paint",
      {
        model: "codex/gpt-x",
        mode: "plan",
        options: { effort: "high", cloud_machine_size: "lg" },
      },
      { text: "fix it", attachments: [] },
    ],
  ]);
  expect(v2.sent).toEqual([{ text: "fix it", chips: 0 }]);
});

test("on: a Cloud v2 start uses the selected team's matching environment or the explicitly picked Default", async () => {
  resetCloudEnvironmentCacheForTest();
  const environments = [
    {
      id: "env_default",
      scope: "personal" as const,
      name: "Default",
      is_default: true,
      setup_script: null,
      env_vars: [],
      secrets: [],
      network: { mode: "full" as const, package_managers: true, domains: [] },
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
      updated_by: "u1",
    },
    {
      id: "env_hq",
      scope: "personal" as const,
      name: "cmuxterm-hq",
      is_default: false,
      setup_script: null,
      env_vars: [{ name: "APP_MODE", value: "preview" }],
      secrets: [],
      network: { mode: "full" as const, package_managers: true, domains: [] },
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
      updated_by: "u1",
    },
  ];
  const reply = Promise.withResolvers<CloudEnvironment[]>();
  const reads: unknown[] = [];
  const call = async (method: string, params: Record<string, unknown>) => {
    reads.push([method, params]);
    return reply.promise;
  };
  // Switching teams starts this read in the picker. An immediate Auto send shares it before opening the bridge.
  const team = "team_00000000000000000042";
  const pickerRead = refreshCloudEnvironments(call, 10_000, team);
  const v2 = port({
    resolveEnvironment: async (cwd, repo, selectedTeam) =>
      resolveCloudEnvironmentForStart(await refreshCloudEnvironments(call, 10_000, selectedTeam), cwd, repo),
  });
  const start = cloudV2Start(v2.value);
  const match = start({ task: "check env", cwd: "/Users/cmux/manaflow/cmuxterm-hq", harness: "claude", team }, "k1");
  expect(v2.opened).toEqual([]);
  reply.resolve(environments);
  expect(environmentRows(await pickerRead, "Auto")).toEqual([
    { id: AUTO_ENVIRONMENT, name: "Auto" },
    { id: "env_hq", name: "cmuxterm-hq" },
    { id: "env_default", name: "Default" },
  ]);
  await match;
  expect(reads).toEqual([["cloud.environment.list", { team }]]);
  expect(v2.opened[0]![2].options[CLOUD_V2_OPTION.environment]).toBe("env_hq");

  // Unmatched folder with an empty Default sends no unnecessary cloud_environment override.
  await start({ task: "plain", cwd: "/Users/cmux/manaflow/other-repo", harness: "claude", team }, "k2");
  expect(v2.opened[1]![2].options[CLOUD_V2_OPTION.environment]).toBeUndefined();

  // Explicit environment always wins over folder auto-match.
  await start(
    {
      task: "explicit",
      cwd: "/Users/cmux/manaflow/cmuxterm-hq",
      environment: "env_default",
      harness: "claude",
      team,
    },
    "k3",
  );
  expect(v2.opened[2]![2].options[CLOUD_V2_OPTION.environment]).toBe("env_default");

  // Configured Default (vars/secrets/script/limited network) IS sent when no project-specific env matches.
  const withDefaultVars = [{ ...environments[0]!, env_vars: [{ name: "GLOBAL_FLAG", value: "1" }] }, environments[1]!];
  expect(resolveCloudEnvironmentForStart(withDefaultVars, "/Users/cmux/manaflow/other-repo")).toBe("env_default");
});

test("on: a start with no folder, or a repository with no folder on this Mac, opens in no folder", async () => {
  const v2 = port();
  const start = cloudV2Start(v2.value);
  await start({ task: "a", home: true });
  await start({ task: "b", cwd: "github:acme/paint" });
  expect(v2.opened.map((call) => call[1])).toEqual([null, null]);
  // No pick names nothing: the bridge's own agent, model, effort and size start. No folder is said outright, so the
  // bridge does not bring the folder acpmux opened the chat in.
  // No option says "no folder": the port opens such a chat in no project (App.tsx `noProject`).
  expect(v2.opened[0]?.[2]).toEqual({ options: {} });
});

test("on: a chat that does not open fails the start in the switch's words and sends nothing", async () => {
  const v2 = port({
    open: async () => ({ error: "Cloud v2 is not reachable at http://127.0.0.1:4780" }),
  });
  const answer = await cloudV2Start(v2.value)({ task: "fix it", home: true });
  expect(answer).toEqual({
    ok: false,
    code: "cloud_start_failed",
    message: "Cloud v2 is not reachable at http://127.0.0.1:4780",
    retryable: true,
  });
  expect(v2.sent).toEqual([]);
  const thrown = port({
    open: async () => {
      throw new Error("no link");
    },
  });
  expect(await cloudV2Start(thrown.value)({ task: "x", home: true })).toEqual({
    ok: false,
    code: "cloud_start_failed",
    message: "no link",
    retryable: true,
  });
});

test("on: one start at a time; another Return during it starts nothing", async () => {
  let release!: (value: { sessionId: string }) => void;
  const v2 = port({ open: () => new Promise((resolve) => (release = resolve)) });
  const start = cloudV2Start(v2.value);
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

test("on: a start that picked no mode goes in the mode the Mode chip showed, never this Mac's start mode", async () => {
  // The start names the mode the chip reads (harnessModes.ts `cloudStartMode`), so the two cannot differ. Since
  // cmux#73194 Cloud's start mode for Claude Code is Bypass permissions (before: Auto), and v2 follows it.
  const v2 = port();
  const start = cloudV2Start(v2.value);
  await start({ task: "a", cwd: "/Users/me/paint", harness: "claude", model: "claude-opus-5-5" });
  await start({ task: "b", cwd: "/Users/me/paint", harness: "codex" });
  await start({
    task: "c",
    cwd: "/Users/me/paint",
    harness: "claude",
    mode: "default",
  });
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
        proxy: {
          host: "127.0.0.1",
          port: 41000,
          username: "v2-ab",
          password: "s".repeat(64),
        },
      },
    });
  });

  test("a route that carries every host says so to the app, and only a literal true does", () => {
    const every = { ...route, egress: true as const };
    expect(cloudV2Meta({ "cmux.cloud": { backend: "v2", browser: every } })?.browser).toEqual(every);
    expect(cloudV2Meta({ "cmux.cloud": { backend: "v2", browser: { ...route, egress: "yes" } } })?.browser).toEqual(
      route,
    );
    const open = cloudV2BrowserOpen({ harness: "cloud-v2", cloudV2: { browser: every } }, "Cloud");
    expect(typeof open === "object" && open.machine.proxy).toEqual({
      host: "127.0.0.1",
      port: 41000,
      username: "v2-ab",
      password: "s".repeat(64),
      egress: true,
    });
  });

  test("a v2 chat with no route yet opens nothing; any other chat keeps the app's own Browser", () => {
    expect(cloudV2BrowserOpen({ harness: "cloud-v2", cloudV2: {} }, "Cloud")).toBe("starting");
    expect(cloudV2BrowserOpen({ harness: "cloud-v2" }, "Cloud")).toBe("starting");
    expect(cloudV2BrowserOpen({ harness: "claude" }, "Cloud")).toBeUndefined();
    expect(cloudV2BrowserOpen(undefined, "Cloud")).toBeUndefined();
  });
});

test("a pending v2 start's model chip names the picked agent's model, never the bridge profile", () => {
  const entries = [
    { id: "cloud-v2", name: "Cloud V2" },
    { id: "claude-sr2", name: "Claude Code", family: "claude" },
    { id: "codex", name: "Codex", family: "codex" },
  ];
  const named = (bare: string) => (bare === "claude-opus-5-5" ? "Opus 5.5" : undefined);
  const starting = (agent: string) =>
    agent === "claude-sr2" ? { id: "claude-opus-5-5", name: "Opus 5.5" } : undefined;
  // Not a v2 chat, or a v2 chat whose session reports: the chip draws what it always drew.
  expect(cloudV2PendingChip({ harness: "claude", model: "opus" }, true, entries, named, starting)).toBeUndefined();
  expect(
    cloudV2PendingChip({ harness: "cloud-v2", model: "claude/claude-opus-5-5" }, false, entries, named, starting),
  ).toBeUndefined();
  // A picked model is named as its agent names it, with the agent's mark.
  expect(
    cloudV2PendingChip({ harness: "cloud-v2", model: "claude/claude-opus-5-5" }, true, entries, named, starting),
  ).toEqual({ id: "claude-opus-5-5", name: "Opus 5.5", mark: "claude" });
  // No model picked (`claude/default`): the model a new chat on that agent starts on, found by its family.
  expect(cloudV2PendingChip({ harness: "cloud-v2", model: "claude/default" }, true, entries, named, starting)).toEqual({
    id: "claude-opus-5-5",
    name: "Opus 5.5",
    mark: "claude",
  });
  // No starting model known: the agent by name. No agent known: nothing of the bridge's, the chip reads "Model".
  expect(cloudV2PendingChip({ harness: "cloud-v2", model: "codex/default" }, true, entries, named, starting)).toEqual({
    name: "Codex",
    mark: "codex",
  });
  expect(cloudV2PendingChip({ harness: "cloud-v2" }, true, entries, named, starting)).toEqual({});
  // A session that is open and has said no model (a moved or reopened chat): still never the bridge's. The model
  // this chat last showed, else the last Cloud v2 chat's here, names it.
  expect(cloudV2PendingChip({ harness: "cloud-v2" }, false, entries, named, starting)).toEqual({});
  expect(
    cloudV2PendingChip({ harness: "cloud-v2" }, false, entries, named, starting, [undefined, "claude/claude-opus-5-5"]),
  ).toEqual({ id: "claude-opus-5-5", name: "Opus 5.5", mark: "claude" });
  expect(
    cloudV2PendingChip({ harness: "cloud-v2" }, false, entries, named, starting, ["codex/default", "claude/x"]),
  ).toEqual({ name: "Codex", mark: "codex" });
});

test("a v2 chat whose session is open but names no model draws its agent's, never the bridge profile", () => {
  // The bridge answers `<agent>/default` (or, an older one, no model at all) while no machine is awake to list the
  // agent's models: the chip read "CV Cloud V2" with no model to pick.
  expect(cloudV2ModelUnnamed(undefined)).toBe(true);
  expect(cloudV2ModelUnnamed("claude/default")).toBe(true);
  expect(cloudV2ModelUnnamed("codex/default")).toBe(true);
  // A real model, and an agent the page has no name or mark for, draw as the session reports them.
  expect(cloudV2ModelUnnamed("claude/claude-opus-5-5")).toBe(false);
  expect(cloudV2ModelUnnamed("pi/default")).toBe(false);
  const entries = [{ id: "claude-sr2", name: "Claude Code", family: "claude" }];
  const starting = (agent: string) =>
    agent === "claude-sr2" ? { id: "claude-opus-5-5", name: "Opus 5.5" } : undefined;
  // What the composer hands the chip for such a chat (ComposerPickers `v2Chip`).
  expect(
    cloudV2PendingChip(
      { harness: "cloud-v2", model: "claude/default" },
      cloudV2ModelUnnamed("claude/default"),
      entries,
      () => undefined,
      starting,
    ),
  ).toEqual({ id: "claude-opus-5-5", name: "Opus 5.5", mark: "claude" });
});

test("a v2 chat's machine reads as a machine record: its size by name and numbers, and its state", () => {
  const t = (key: string) => ({ "cloudV2.machine.size.md": "Medium" })[key] ?? key;
  expect(cloudV2Machine({ harness: "claude" }, t as never, "Cloud")).toBeUndefined();
  const meta = cloudV2Meta({
    "cmux.cloud": {
      backend: "v2",
      threadId: "th_1",
      machineId: "m_1",
      status: "idle",
      size: { id: "md", vcpu: 4, memGiB: 8, diskGiB: 32, extra: "x" },
    },
  });
  expect(meta?.size).toEqual({ id: "md", vcpu: 4, memGiB: 8, diskGiB: 32 });
  expect(cloudV2Machine({ harness: "cloud-v2", cloudV2: meta }, t as never, "Cloud")).toEqual({
    id: "m_1",
    name: "Medium",
    stage: "ready",
    size: { cpu: 4, memoryMb: 8192, diskMb: 32768 },
  });
  // Paused, starting, and a bridge that says no size (an older one): the chip's word, no numbers.
  const stage = (status?: string, stageName?: string) =>
    cloudV2Machine(
      {
        harness: "cloud-v2",
        cloudV2: {
          ...(status ? { status } : {}),
          ...(stageName ? { stage: stageName } : {}),
        },
      },
      t as never,
      "Cloud",
    );
  expect(stage("paused")).toEqual({ id: "", name: "Cloud", stage: "paused" });
  expect(stage("starting")?.stage).toBe("creating");
  expect(stage(undefined, "machine")?.stage).toBe("creating");
  expect(stage()?.stage).toBe("");
  // A size the page has no word for reads as the bridge spells it.
  expect(
    cloudV2Machine({ harness: "cloud-v2", cloudV2: { size: { id: "4xl", vcpu: 64 } } }, t as never, "Cloud"),
  ).toEqual({ id: "", name: "4xl", stage: "", size: { cpu: 64 } });
});

// https://github.com/manaflow-ai/cmux/issues/76198: Session Info read Waking for a chat whose machine ran. The control
// plane's thread statuses are starting, ready, working, idle and error (protocol ThreadInfo); ready and working were
// unknown here, and a start's stage outlived the start.
test("a v2 machine's state follows the thread's real statuses: ready, working and idle are awake, never Waking", () => {
  expect(cloudV2Stage({ status: "ready" })).toBe("ready");
  expect(cloudV2Stage({ status: "working" })).toBe("ready");
  expect(cloudV2Stage({ status: "idle" })).toBe("ready");
  // A stage left over from the start never makes a running thread's machine read as waking.
  expect(cloudV2Stage({ status: "working", stage: "harness" })).toBe("ready");
  expect(cloudV2Stage({ status: "ready", stage: "machine" })).toBe("ready");
  expect(cloudV2Stage({ status: "error" })).toBe("failed");
  // Starting: on its way up only while the start gets the machine; past that the machine is awake.
  expect(cloudV2Stage({ status: "starting", stage: "machine" })).toBe("creating");
  expect(cloudV2Stage({ status: "starting", stage: "clone" })).toBe("ready");
  expect(cloudV2Stage({ status: "starting", stage: "harness" })).toBe("ready");
  expect(cloudV2Stage({ status: "starting" })).toBe("creating");
  expect(cloudV2Stage({ status: "starting" }, "ready")).toBe("ready");
  // The listed machine says when it paused under an idle thread; a working thread's machine is up whatever it says.
  expect(cloudV2Stage({ status: "idle" }, "paused")).toBe("paused");
  expect(cloudV2Stage({ status: "working" }, "paused")).toBe("ready");
  expect(cloudV2Stage(undefined, "paused")).toBe("paused");
});

test("a v2 chat's machine is named by the account's list: its real name and state, its size from the bridge", () => {
  const t = (key: string) => ({ "cloudV2.machine.size.sm": "Small" })[key] ?? key;
  const summary = {
    harness: "cloud-v2",
    cloudV2: {
      machineId: "m_7",
      status: "idle",
      size: { id: "sm", vcpu: 2, memGiB: 4, diskGiB: 20 },
    },
  };
  const listed = [
    { id: "m_1", name: "machine-1", stage: "ready" },
    {
      id: "m_7",
      name: "machine-3",
      stage: "paused",
      size: { cpu: 2, memoryMb: 4096, diskMb: 20480 },
    },
  ];
  expect(cloudV2Machine(summary, t as never, "Cloud", listed)).toEqual({
    id: "m_7",
    name: "machine-3",
    stage: "paused",
    size: { cpu: 2, memoryMb: 4096, diskMb: 20480 },
  });
  // Not listed (yet): the size's word names it, and the thread's status says its state.
  expect(cloudV2Machine(summary, t as never, "Cloud", [listed[0]!])).toMatchObject({
    name: "Small",
    stage: "ready",
  });
});

test("a command typed for a v2 chat's terminal rides to the bridge as --run, in the argv and in the typed line", () => {
  const cloudV2 = {
    machineId: "m_1",
    terminal: "/bridge term --thread th_1",
    terminalArgv: ["/bridge", "term", "--thread", "th_1"],
  };
  expect(cloudV2TerminalOpen({ harness: "cloud-v2", cloudV2 }, "Cloud", " echo it's | wc ")).toEqual({
    kind: "terminal",
    text: "clear; exec /bridge term --thread th_1 --run 'echo it'\\''s | wc'",
    run: true,
    machine: {
      id: "m_1",
      name: "Cloud",
      argv: ["/bridge", "term", "--thread", "th_1", "--run", "echo it's | wc"],
    },
  });
  // Nothing typed: the terminal as before.
  expect(cloudV2TerminalOpen({ harness: "cloud-v2", cloudV2 }, "Cloud", "  ")?.machine.argv).toEqual(
    cloudV2.terminalArgv,
  );
  // The App's command names it after the chat; a `|` in it is the command's own.
  expect(cloudV2ToolCommand("cloudTool:terminal|s-1|ls -la | head")).toEqual({
    tool: "terminal",
    sessionId: "s-1",
    run: "ls -la | head",
  });
  expect(cloudV2ToolCommand("cloudTool:terminal|s-1")).toEqual({
    tool: "terminal",
    sessionId: "s-1",
  });
  expect(cloudV2ToolCommand("cloudTool:browser|s-1|ls")).toEqual({
    tool: "browser",
    sessionId: "s-1",
  });
});

test("a v2 chat's Terminal opens its machine's shell as a Cloud terminal: named, cleared, and the shell itself", () => {
  const summary = {
    harness: "cloud-v2",
    cloudV2: {
      machineId: "m_9b6049a826fee2fce0e3",
      terminal: "'/Users/me/.cmux/cloud-v2/term' --thread th_1",
    },
  };
  expect(cloudV2TerminalOpen(summary, "Cloud")).toEqual({
    kind: "terminal",
    text: "clear; exec '/Users/me/.cmux/cloud-v2/term' --thread th_1",
    run: true,
    machine: { id: "m_9b6049a826fee2fce0e3", name: "Cloud" },
  });
  // No machine id yet: the mark still names a machine, so the tab is never a plain terminal of this Mac.
  expect(
    cloudV2TerminalOpen({ harness: "cloud-v2", cloudV2: { terminal: "term --thread th_1" } }, "Cloud")?.machine,
  ).toEqual({
    id: "cloud",
    name: "Cloud",
  });
  // The bridge's argv rides with the machine: the App runs it as the tab's program and types nothing.
  const meta = cloudV2Meta({
    "cmux.cloud": {
      backend: "v2",
      machineId: "m_1",
      terminal: "env A='b c' /bridge term --clear --thread th_1",
      terminalArgv: ["/usr/bin/env", "A=b c", "/bridge", "term", "--thread", "th_1"],
    },
  });
  expect(cloudV2TerminalOpen({ harness: "cloud-v2", cloudV2: meta }, "machine-9")).toEqual({
    kind: "terminal",
    text: "clear; exec env A='b c' /bridge term --clear --thread th_1",
    run: true,
    machine: {
      id: "m_1",
      name: "machine-9",
      argv: ["/usr/bin/env", "A=b c", "/bridge", "term", "--thread", "th_1"],
    },
  });
  // An argv that is not a list of strings is dropped: the typed command still opens the terminal.
  expect(
    cloudV2Meta({ "cmux.cloud": { backend: "v2", terminal: "t", terminalArgv: ["/bridge", 1] } })?.terminalArgv,
  ).toBeUndefined();
  // No shell to open yet, or not a v2 chat: nothing.
  expect(cloudV2TerminalOpen({ harness: "cloud-v2", cloudV2: {} }, "Cloud")).toBeUndefined();
  expect(cloudV2TerminalOpen({ harness: "claude", cloudV2: { terminal: "term" } }, "Cloud")).toBeUndefined();
});

test("a v2 chat's Cloud terminal tab is named after its project, as a local terminal is", () => {
  const cloudV2 = { machineId: "m_1", terminal: "term --thread th_1" };
  const open = (cwd?: string) => cloudV2TerminalOpen({ harness: "cloud-v2", cwd, cloudV2 }, "Cloud")?.machine.name;
  expect(open("/Users/me/manaflow/cmuxterm-hq")).toBe("cmuxterm-hq");
  expect(open("/home/cmux/manaflow/cmuxterm-hq/")).toBe("cmuxterm-hq");
  // No project of its own: the machine's name, as before.
  for (const cwd of [undefined, "", "/home/cmux", "/root", "/Users/me", "/home/cmux/chats/th_1"])
    expect(open(cwd)).toBe("Cloud");
  expect(cloudV2TerminalName("/home/cmux/chats/folders/s_1/site")).toBe("site");
});

test("the App's native opens name the tool, the chat and a browser's web address", () => {
  expect(cloudV2ToolCommand("cloudTool:terminal|s-1")).toEqual({
    tool: "terminal",
    sessionId: "s-1",
  });
  expect(cloudV2ToolCommand("cloudTool:browser|s-1")).toEqual({
    tool: "browser",
    sessionId: "s-1",
  });
  // The address is the rest of the text, bars and all.
  expect(cloudV2ToolCommand("cloudTool:browser|s-1|http://localhost:3000/a|b")).toEqual({
    tool: "browser",
    sessionId: "s-1",
    url: "http://localhost:3000/a|b",
  });
  // A terminal takes no address: what follows its chat is the command it runs. A browser takes web addresses only.
  expect(cloudV2ToolCommand("cloudTool:terminal|s-1|http://localhost:3000")).toEqual({
    tool: "terminal",
    sessionId: "s-1",
    run: "http://localhost:3000",
  });
  expect(cloudV2ToolCommand("cloudTool:browser|s-1|file:///etc/hosts")).toEqual({
    tool: "browser",
    sessionId: "s-1",
  });
  // Any other command, an unknown tool, or no chat: not this command.
  expect(cloudV2ToolCommand("header:toggleFiles|s-1")).toBeUndefined();
  expect(cloudV2ToolCommand("cloudTool:desktop|s-1")).toBeUndefined();
  expect(cloudV2ToolCommand("cloudTool:terminal|")).toBeUndefined();
});

test("a native browser open with an address opens that page in the machine's browser", () => {
  const route = {
    host: "127.0.0.1" as const,
    port: 41000,
    username: "v2-ab",
    password: "p".repeat(64),
    machine: "m_1",
  };
  const summary = { harness: "cloud-v2", cloudV2: { browser: route } };
  const open = cloudV2BrowserOpen(summary, "Cloud", "http://localhost:3000/");
  expect(typeof open === "object" && open.text).toBe("http://localhost:3000/");
  const blank = cloudV2BrowserOpen(summary, "Cloud", "file:///etc/hosts");
  expect(typeof blank === "object" && blank.text).toBe("");
});

test("a clone failure names the GitHub repository, never the machine's loopback proxy remote", () => {
  // v15: "repository 'http://127.0.0.1:47380/acme/does-not-exist-15/' not found" on the start card.
  expect(cloudV2RepositoryWords("fatal: repository 'http://127.0.0.1:47380/acme/does-not-exist-15/' not found")).toBe(
    "fatal: repository 'github.com/acme/does-not-exist-15' not found",
  );
  expect(cloudV2RepositoryWords("could not clone http://127.0.0.1:47380/acme/app.git: exit 128")).toBe(
    "could not clone github.com/acme/app: exit 128",
  );
  expect(cloudV2RepositoryWords("no route to https://github.com/acme/app")).toBe(
    "no route to https://github.com/acme/app",
  );
  expect(
    cloudV2RefusalAnswer({
      code: "cloud_start_failed",
      message: "clone of http://127.0.0.1:47380/acme/app failed",
      details: { reason: "repo_clone_failed" },
    }),
  ).toMatchObject({ message: "clone of github.com/acme/app failed" });
});

test("on: a start with no model login is never refused here; the included model goes to the bridge as picked", async () => {
  // Zero setup (included inference): whether a model login is needed is the backend's answer (it runs the plan's
  // included model when there is none). The page has no Set up Cloud pre-empt of its own: the start goes to the
  // bridge whatever this Mac has connected, so a person with no login gets no card from the page.
  const v2 = port();
  const answer = await cloudV2Start(v2.value)({
    task: "fix it",
    home: true,
    harness: "claude",
    model: "particle-ai/particle-1",
  });
  expect(answer).toEqual({ ok: true });
  expect(v2.opened[0]?.[2].model).toBe("claude/particle-ai/particle-1");
  expect(v2.sent).toEqual([{ text: "fix it", chips: 0 }]);
  // The first Cloud's client-side gate (cloudServed.ts readyGatedCloudCall: refuse at once when no connection
  // serves the family) is in front of no start, and the Cloud picker gates no v2 entry on what this Mac serves.
  const { readFileSync } = await import("node:fs");
  const { join } = await import("node:path");
  expect(readFileSync(join(import.meta.dir, "App.tsx"), "utf8")).not.toMatch(/readyGatedCloudCall\(/);
  expect(readFileSync(join(import.meta.dir, "ComposerPickers.tsx"), "utf8")).toMatch(
    /const legacyCloud = onCloud && !cloudServed && !v2;/,
  );
});
