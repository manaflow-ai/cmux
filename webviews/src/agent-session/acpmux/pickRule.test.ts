// The picker's rule is acpmux's (`_acpmux/pick/next`, acpmux pick_rule.rs): what the pane starts and
// draws after each step is exactly what acpmux answered, and the Harnesses rows read acpmux's one
// detection verdict (Leo 2026-12-08: "i only expect changes to be atomic."; "the logic in here/in
// settings/in the model picker and wherever else should be the same").
import { expect, test } from "bun:test";
import { composerPickerEntries } from "./composerPickerEntries";
import { applySwitch, HarnessSwitch, type SwitchPort } from "./harnessSwitch";
import { installedHere, type HarnessHealth } from "./harnessHealthNoticeModel";
import { harnessRows } from "./harnesses/harnessRows";
import type { AcpmuxSnapshot } from "./model";
import type { PickerCatalog } from "./modelCatalogData";
import {
  askNextPick,
  pickOffers,
  type RuleChange,
  type RuleOutcome,
  type RulePick,
  accountRulePick,
  reasoningRuleLevel,
} from "./pickRule";
import { trailingFor } from "../../pages/onboarding/AgentsStep";

type Asked = { current: RulePick; change: RuleChange };

/// A pane on a Claude Code chat running Opus at High, whose acpmux answers `answer` to the rule.
function port(answer: RuleOutcome | undefined, asked: Asked[], started: (string | undefined)[]): SwitchPort {
  return {
    turnRunning: () => false,
    shown: () => ({
      sessionId: "s1",
      harness: "claude",
      model: "opus-5",
      modeId: "default",
      empty: false,
      configOptions: [{ id: "effort", category: "thought_level", currentValue: "high", options: [{ value: "high" }] }],
    }),
    create: async (_harness, _cwd, model) => {
      started.push(model);
      return "s2";
    },
    leave: () => undefined,
    open: async () => undefined,
    send: async () => undefined,
    setModel: async () => undefined,
    setMode: async () => undefined,
    setConfig: async () => undefined,
    discard: () => undefined,
    prewarm: () => undefined,
    prewarmSupported: () => false,
    nextPick: async (current, change) => {
      asked.push({ current, change });
      return answer;
    },
  } as SwitchPort;
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

const raw = {
  type: "snapshot",
  protocolVersion: 1,
  rows: [],
  sessions: [],
  connection: "connected",
  origin: "local",
  isWorking: false,
  queue: [],
  catalog: [
    { id: "claude", name: "Claude Code", family: "claude", models: [{ id: "opus-5" }, { id: "sonnet-5" }] },
    { id: "claude-work", name: "Claude Code (work)", family: "claude", models: [{ id: "sonnet-5" }] },
  ],
  canLoadOlder: false,
} as unknown as AcpmuxSnapshot;

test("another account of the same family starts on the model acpmux keeps, and draws it", async () => {
  const asked: Asked[] = [];
  const started: (string | undefined)[] = [];
  const harnessSwitch = new HarnessSwitch();
  harnessSwitch.connect(port({ pick: { harness: "claude-sr2", model: "opus-5", reasoning: "high" } }, asked, started));
  void harnessSwitch.switchTo("claude-sr2", "/work");
  await settle();
  // The pane asked with what it showed: the harness it left, its model and level.
  expect(asked).toEqual([
    {
      current: { harness: "claude", model: "opus-5", reasoning: "high" },
      change: { kind: "harness", harness: "claude-sr2" },
    },
  ]);
  // Shown state == acpmux's answer: the start and the drawn pick name the same model.
  expect(started).toEqual(["opus-5"]);
  expect(harnessSwitch.view().intent?.config.model).toBe("opus-5");
  expect(applySwitch(raw, harnessSwitch.view()).summary?.model).toBe("opus-5");
  expect(harnessSwitch.view().intent?.pickReason).toBeUndefined();
});

test("an account without the model starts on acpmux's nearest one and says why", async () => {
  const asked: Asked[] = [];
  const started: (string | undefined)[] = [];
  const notices: string[] = [];
  const harnessSwitch = new HarnessSwitch();
  harnessSwitch.setHandlers({ notice: (text) => notices.push(text) });
  const reason = "opus-5 is not offered on this account; using sonnet-5";
  harnessSwitch.connect(
    port({ pick: { harness: "claude-work", model: "sonnet-5" }, code: "modelNotOffered", reason }, asked, started),
  );
  void harnessSwitch.switchTo("claude-work", "/work");
  await settle();
  expect(started).toEqual(["sonnet-5"]);
  expect(harnessSwitch.view().intent?.config.model).toBe("sonnet-5");
  expect(harnessSwitch.view().intent?.pickReason).toBe(reason);
  expect(notices).toEqual([reason]);
});

test("a model the person picked is theirs: the rule is not asked", async () => {
  const asked: Asked[] = [];
  const started: (string | undefined)[] = [];
  const harnessSwitch = new HarnessSwitch();
  harnessSwitch.connect(port({ pick: { harness: "codex", model: "gpt-6-mini" } }, asked, started));
  void harnessSwitch.switchTo("codex", "/work", { model: "gpt-6" });
  await settle();
  expect(asked).toEqual([]);
  expect(started).toEqual(["gpt-6"]);
});

test("an acpmux without the rule leaves the start to acpmux's own start model, guessing none", async () => {
  const asked: Asked[] = [];
  const started: (string | undefined)[] = [];
  const harnessSwitch = new HarnessSwitch();
  harnessSwitch.connect(port(undefined, asked, started));
  void harnessSwitch.switchTo("codex", "/work");
  await settle();
  expect(asked).toHaveLength(1);
  expect(started).toEqual([undefined]);
});

test("the ask carries acpmux's own catalog and verdicts, and a refused ask is no answer", async () => {
  const health: Record<string, HarnessHealth> = { claude: { id: "claude", verdict: "ready" } };
  const offers = pickOffers(raw.catalog, health);
  expect(offers[0]).toEqual({
    harness: "claude",
    place: "this-mac",
    family: "claude",
    models: [
      { id: "opus-5", family: "claude", efforts: [] },
      { id: "sonnet-5", family: "claude", efforts: [] },
    ],
    verdict: "ready",
  });
  const sent: unknown[] = [];
  const answer = await askNextPick(
    async (method, params) => {
      sent.push({ method, params });
      return { pick: { harness: "claude", model: "opus-5" } };
    },
    { harness: "claude" },
    { kind: "model", model: "opus-5" },
    offers,
  );
  expect(answer?.pick.model).toBe("opus-5");
  expect(sent).toEqual([
    {
      method: "_acpmux/pick/next",
      params: { current: { harness: "claude" }, change: { kind: "model", model: "opus-5" }, offers },
    },
  ]);
  const refused = await askNextPick(
    async () => {
      throw new Error("Method not found");
    },
    {},
    { kind: "harness", harness: "claude" },
    [],
  );
  expect(refused).toBeUndefined();
});

/// The model catalog's harnesses where its own word is "not installed" for Claude Code and Codex
/// (the first-run bug: "Install" on both though both were installed).
const catalog = {
  harnesses: [
    { id: "claude", name: "Claude Code", models: [], pickable: true, installed: false },
    { id: "codex", name: "Codex", models: [], pickable: true, installed: false },
    { id: "gemini", name: "Gemini CLI", models: [], pickable: true, installed: false },
  ],
} as unknown as PickerCatalog;

test("the Harnesses rows and the picker read acpmux's one verdict", () => {
  const health: Record<string, HarnessHealth> = {
    claude: { id: "claude", path: "/bin/claude", auth: "signedIn", verdict: "ready" },
    codex: { id: "codex", path: "/bin/codex", auth: "signedOut", verdict: "installed-signed-out" },
    gemini: { id: "gemini", path: null, auth: "unknown", verdict: "missing" },
  };
  const rows = harnessRows(catalog, [], health);
  const status = Object.fromEntries(rows.map((row) => [row.harness, row.status]));
  expect(status).toEqual({ claude: "ready", codex: "signIn", gemini: "notInstalled" });
  // The picker's entries say the same: only the missing one offers Install.
  const entries = composerPickerEntries(raw, catalog, true, health);
  const notInstalled = entries
    .filter((entry) => "notInstalled" in entry && entry.notInstalled)
    .map((entry) => entry.id);
  expect(notInstalled).toEqual(["gemini"]);
  // Without a verdict each keeps the catalog's word, as before.
  const before = composerPickerEntries(raw, catalog, true);
  expect(before.filter((entry) => "notInstalled" in entry && entry.notInstalled)).toHaveLength(3);
});

test("an acpmux lost while it answers the rule is asked again on the next client, and its model starts", async () => {
  const asked: Asked[] = [];
  const started: (string | undefined)[] = [];
  const harnessSwitch = new HarnessSwitch();
  // The first acpmux dies mid-pick: its ask never answers, and the pane drops that client.
  let release: (value: RuleOutcome | undefined) => void = () => undefined;
  const dying = port(undefined, asked, started);
  dying.nextPick = (current, change) => {
    asked.push({ current, change });
    return new Promise((resolve) => (release = resolve));
  };
  harnessSwitch.connect(dying);
  void harnessSwitch.switchTo("claude-sr2", "/work");
  await settle();
  harnessSwitch.disconnect(dying);
  release(undefined);
  await settle();
  expect(started).toEqual([]);
  // The restarted acpmux answers: the chat starts on the rule's model, not acpmux's default.
  harnessSwitch.connect(port({ pick: { harness: "claude-sr2", model: "opus-5", reasoning: "high" } }, asked, started));
  await settle();
  expect(asked.map((a) => a.change)).toEqual([
    { kind: "harness", harness: "claude-sr2" },
    { kind: "harness", harness: "claude-sr2" },
  ]);
  expect(started).toEqual(["opus-5"]);
  expect(harnessSwitch.view().intent?.config.model).toBe("opus-5");
});

test("the account card lands exactly acpmux's atomic answer", () => {
  const answer = { pick: { account: "work", family: "claude", model: "sonnet-5", reasoning: "medium" } };
  expect(accountRulePick("personal", answer)).toEqual(answer.pick);
});

test("the reasoning chip keeps acpmux's refused level", () => {
  expect(reasoningRuleLevel("ultra", { pick: { reasoning: "high" }, reason: "Ultra is unavailable" })).toBe("high");
});

test("picker, Settings and onboarding read one verdict for the same health row", () => {
  const row = { id: "claude", path: "/bin/claude", auth: "signedIn" as const, verdict: "ready" as const };
  expect(installedHere(false, row)).toBe(true);
  expect(
    trailingFor({ id: row.id, name: "Claude", auth: row.auth, offersSignIn: true, icon: null, verdict: row.verdict }),
  ).toBe("none");
});
