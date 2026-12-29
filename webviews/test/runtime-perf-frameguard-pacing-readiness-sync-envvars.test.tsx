// l10n-allow-file: unit test fixtures for runtime perf wave #2bb.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import {
  withAllFolder,
  withDependency,
  withFolder,
  type CloudEnvVar,
  type FolderEnvVariable,
} from "../src/agent-session/acpmux/cloudOptions/envVars";
import { composerPickerEntries, LEGACY_GEMINI_CLI } from "../src/agent-session/acpmux/composerPickerEntries";
import { FrameGuard } from "../src/agent-session/acpmux/conversation/frameGuard";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { curatedSections, modelSections } from "../src/agent-session/acpmux/modelSections";
import { ScrollPacing } from "../src/agent-session/acpmux/pacing";
import { isLargePaste, PASTE_CHIP_WORDS, pastedTextBlocks, shownPrompt } from "../src/agent-session/acpmux/pastedText";
import { planSyncChange } from "../src/motion/syncMotion";
import { filterConversation, filterCounts } from "../src/pages/github/conversationFilter";
import { mockReady } from "../src/pages/github/mockReadiness";
import { readiness } from "../src/pages/github/readiness";
import type {
  ConversationEntry,
  DashboardChecks,
  LinkedPullRequest,
  PullRequestDetails,
} from "../src/pages/github/types";
import { dedupeAccountsByEmail } from "../src/pages/shared/dedupeAccountsByEmail";
import { teardownDom } from "./support/domTeardown";

const PAGE_HIDDEN_ATTR = "data-cmux-page-hidden";

function makeDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='scroller'></div></body></html>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
    virtualConsole: new VirtualConsole(),
  });
  const scope = globalThis as Record<string, unknown>;
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    MutationObserver: dom.window.MutationObserver,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
  };
  const saved: Array<[string, boolean, unknown]> = [];
  for (const key of Object.keys(replacements)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = replacements[key];
  }
  return { dom, scope, saved };
}

let activeDom: ReturnType<typeof makeDom> | undefined;

afterEach(async () => {
  if (!activeDom) return;
  const { dom, scope, saved } = activeDom;
  activeDom = undefined;
  await teardownDom(saved, { window: dom.window, scope });
});

async function flushMutations() {
  await Promise.resolve();
  await Promise.resolve();
}

describe("FrameGuard parked-tab suspension and reveal catch-up", () => {
  test("defers arm while parked, cancels queued rAF on hide, and catches up on reveal", async () => {
    activeDom = makeDom();
    const { dom } = activeDom;
    const scroller = dom.window.document.getElementById("scroller")!;
    let time = 0;
    let nextId = 1;
    const queued = new Map<number, () => void>();
    let cancelled = 0;
    let observes = 0;
    let unobserves = 0;
    let reads = 0;
    const guard = new FrameGuard({
      read: () => {
        reads += 1;
      },
      node: () => scroller,
      idleMs: 250,
      now: () => time,
      requestFrame: (cb) => {
        const id = nextId++;
        queued.set(id, cb);
        return id;
      },
      cancelFrame: (id) => {
        if (queued.delete(id)) cancelled += 1;
      },
      observer: (cb) => ({
        observe: () => {
          observes += 1;
          cb();
        },
        unobserve: () => {
          unobserves += 1;
        },
        disconnect: () => {},
      }),
    });

    // 1. Park before arm(): zero rAFs and zero observations while hidden.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "");
    await flushMutations();
    guard.arm();
    expect(guard.pending).toBe(false);
    expect(queued.size).toBe(0);
    expect(observes).toBe(0);

    // 2. Reveal: catches up immediately and queues a frame.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
    await flushMutations();
    expect(guard.pending).toBe(true);
    expect(queued.size).toBe(1);
    expect(observes).toBe(1);
    expect(reads).toBe(1);

    // 3. Hide mid-scroll: cancels queued rAF immediately and unobserves.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "");
    await flushMutations();
    expect(guard.pending).toBe(false);
    expect(queued.size).toBe(0);
    expect(cancelled).toBe(1);
    expect(unobserves).toBeGreaterThanOrEqual(1);

    // 4. Stop while hidden, then reveal: stays stopped and queues nothing.
    guard.stop();
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
    await flushMutations();
    expect(guard.pending).toBe(false);
    expect(queued.size).toBe(0);
    time += 16;
  });
});

describe("ScrollPacing parked-tab rAF suspension", () => {
  test("skips sampling while hidden and cancels active sampling on hide without reporting", async () => {
    activeDom = makeDom();
    const { dom } = activeDom;
    const reports: number[][] = [];
    let nextId = 1;
    const frames = new Map<number, (now: number) => void>();
    const timers = new Map<number, () => void>();
    const pacing = new ScrollPacing((intervals) => reports.push(intervals), {
      requestFrame: (cb) => {
        const id = nextId++;
        frames.set(id, cb);
        return id;
      },
      cancelFrame: (id) => {
        frames.delete(id);
      },
      setTimer: (cb) => {
        const id = nextId++;
        timers.set(id, cb);
        return id;
      },
      clearTimer: (id) => {
        timers.delete(id as number);
      },
    });

    // Hidden: scrolled() does nothing.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "");
    await flushMutations();
    pacing.scrolled();
    expect(frames.size).toBe(0);
    expect(timers.size).toBe(0);

    // Visible: scrolled() starts rAF + settle timer; hiding mid-scroll cancels both.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
    await flushMutations();
    pacing.scrolled();
    expect(frames.size).toBe(1);
    expect(timers.size).toBe(1);
    const tick = [...frames.values()][0]!;
    frames.clear();
    tick(16);
    expect(frames.size).toBe(1);

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "");
    await flushMutations();
    expect(frames.size).toBe(0);
    expect(timers.size).toBe(0);
    expect(reports).toEqual([]);
  });
});

describe("github readiness and conversationFilter single-pass optimizations", () => {
  test("readiness extracts multiline hold, older ship, and check blockers in one pass", () => {
    const head = "a".repeat(40);
    const oldSha = "b".repeat(40);
    const pr: LinkedPullRequest = {
      ...mockReady.pullRequest!,
      url: "https://github.com/org/repo/pull/1",
      number: 1,
      title: "Test PR",
      state: "open",
      labels: [],
      baseRef: "feat",
    };
    const details: PullRequestDetails = {
      body: "Intro line\nHOLD: wait for deploy\nGenerated with [Claude Code]",
      headCommit: head,
      mergeState: "clean",
      mergeMethod: "squash",
      labels: [],
      conversation: [
        {
          kind: "comment",
          author: "bot",
          body: `Review (codex gpt-6): SHIP at ${oldSha}`,
          at: "2026-12-01T00:00:00Z",
          url: null,
          state: null,
          comments: [],
        },
        {
          kind: "comment",
          author: "bot2",
          body: `Review (claude opus): SHIP at ${head}`,
          at: "2026-12-02T00:00:00Z",
          url: null,
          state: null,
          comments: [],
        },
      ],
      conversationTotal: 2,
      conversationRead: 2,
      reviewers: [],
      linked: [],
    };
    const checks: DashboardChecks = {
      head,
      settled: false,
      jobs: [
        { id: 1, name: "lint", workflow: "ci", state: "failed", startedAt: "", completedAt: "" },
        { id: 2, name: "base-flake", workflow: "ci", state: "failed", onBase: true, startedAt: "", completedAt: "" },
        { id: 3, name: "build", workflow: "ci", state: "running", startedAt: "", completedAt: "" },
        { id: 4, name: "e2e", workflow: "ci", state: "queued", startedAt: "", completedAt: "" },
      ],
    };
    const result = readiness(pr, details, checks);
    expect(result.state).toBe("blocked");
    expect(result.ship).toBeNull();
    expect(result.blockers.find((b) => b.kind === "hold")).toEqual({
      kind: "hold",
      label: null,
      line: "HOLD: wait for deploy",
    });
    const review = result.blockers.find((b) => b.kind === "review");
    expect(review?.kind === "review" ? review.older?.sha : null).toBe(oldSha);
    const red = result.blockers.find((b) => b.kind === "red");
    expect(red?.kind === "red" ? red.checks.map((c) => c.name) : []).toEqual(["lint"]);
    expect(result.blockers.find((b) => b.kind === "running")).toEqual({ kind: "running", count: 2 });
  });

  test("conversationFilter parses timestamps once per entry and computes single-pass counts", () => {
    const entries: ConversationEntry[] = Array.from({ length: 12 }, (_, i) => ({
      kind: "review",
      author: i % 2 === 0 ? "Alice" : "bob",
      body: `msg ${i}`,
      at: `2026-12-${String((i % 9) + 10).padStart(2, "0")}T00:00:00Z`,
      url: null,
      state: "commented",
      comments: [{ path: "a.ts", line: 1, body: "c", url: null, resolved: i % 3 === 0 ? false : true }],
    }));
    expect(filterCounts(entries, "alice")).toEqual({ all: 12, unresolved: 4, mine: 6 });

    const realParse = Date.parse;
    let parseCalls = 0;
    Date.parse = (value: string) => {
      parseCalls += 1;
      return realParse(value);
    };
    try {
      const sorted = filterConversation(entries, "all", "newest", "alice");
      expect(sorted.length).toBe(12);
      // 9 distinct timestamps across 12 entries are each parsed at most once and cached.
      expect(parseCalls).toBeLessThanOrEqual(9);
      expect(sorted[0]!.at >= sorted[11]!.at).toBe(true);
    } finally {
      Date.parse = realParse;
    }
  });
});

describe("composerPickerEntries, syncMotion, dedupeAccountsByEmail, modelSections, envVars, pastedText", () => {
  test("composerPickerEntries drops legacy gemini and merges auth/kind + folder profiles", () => {
    const snapshot = {
      catalog: [
        { id: "claude", name: "Claude", kind: "cli", auth: { state: "signed_in" }, models: [] },
        { id: "folder-custom", name: "Local", folder: true, models: [] },
        { id: LEGACY_GEMINI_CLI, name: "Gemini", folder: true, models: [] },
      ],
      summary: { harness: "claude" },
    } as unknown as AcpmuxSnapshot;
    const entries = composerPickerEntries(snapshot, {
      harnesses: [
        { id: LEGACY_GEMINI_CLI, acpmuxHarness: LEGACY_GEMINI_CLI, name: "Gemini", models: [], pickable: true },
        { id: "claude", acpmuxHarness: "claude", name: "Claude", models: [], pickable: true, installed: true },
      ],
    } as never);
    expect(entries.map((e) => e.id)).toEqual(["claude", "folder-custom"]);
    expect(entries[0]?.kind).toBe("cli");
  });

  test("planSyncChange computes LIS moves, renames, inserts, removes, and reduced-motion rules", () => {
    const plan = planSyncChange({
      before: [
        { id: "a", title: "A" },
        { id: "b", title: "B" },
        { id: "c", title: "C" },
      ],
      after: [
        { id: "c", title: "C" },
        { id: "a", title: "A renamed" },
        { id: "d", title: "D" },
      ],
      reduced: true,
    });
    const byId = new Map(plan.rows.map((r) => [r.id, r]));
    expect(byId.get("c")).toEqual({ id: "c", kinds: ["move"], animate: false });
    expect(byId.get("a")).toEqual({ id: "a", kinds: ["rename"], animate: true });
    expect(byId.get("d")).toEqual({ id: "d", kinds: ["insert"], animate: false });
    expect(byId.get("b")).toEqual({ id: "b", kinds: ["remove"], animate: false });
  });

  test("dedupeAccountsByEmail splits distinct account kinds and picks richest signed-in plan", () => {
    const groups = dedupeAccountsByEmail([
      { item: "p1", scope: "s", email: "Ada@Example.com", plan: "pro", signedIn: true },
      { item: "p2", scope: "s", email: "ada@example.com", plan: null, signedIn: false },
      { item: "t1", scope: "s", email: "ada@example.com", plan: "team", signedIn: true },
      { item: "p3", scope: "s", email: "ada@example.com", plan: "max_20x", signedIn: true },
    ]);
    expect(groups.length).toBe(2);
    expect(groups[0]?.members).toEqual(["p3", "p1", "p2"]);
    expect(groups[0]?.bestPlan).toBe("max_20x");
    expect(groups[1]?.members).toEqual(["t1"]);
    expect(groups[1]?.bestPlan).toBe("team");
  });

  test("modelSections and curatedSections dedupe and split latest vs older cleanly", () => {
    const models = [
      { id: "default", name: "Default" },
      { id: "opus-4", name: "Opus 4.1", family: "Opus" },
      { id: "opus-5", name: "Opus 5.2 · 1M context", family: "Opus" },
      { id: "opus-5", name: "Opus 5.2 · duplicate", family: "Opus" },
    ];
    const sections = modelSections(models, "claude");
    expect(sections.latest.map((m) => m.id)).toEqual(["default", "opus-5"]);
    expect(sections.older.map((m) => m.id)).toEqual(["opus-4"]);
    const curated = curatedSections(sections, ["opus-5"]);
    expect(curated.latest.map((m) => m.id)).toEqual(["opus-5"]);
  });

  test("withAllFolder matches reference reduce(withFolder) even with duplicate names and unsendable secrets", () => {
    const initial: CloudEnvVar[] = [
      { name: "KEEP", scope: "folder", secretRef: "folder:.env#KEEP" },
      { name: "A", scope: "folder", secretRef: "folder:.env#A" },
      { name: "DEP", scope: "dependency", secretRef: "env:e1", value: "1" },
    ];
    const vars: FolderEnvVariable[] = [
      { name: "A", file: ".env", secret: false },
      { name: "B", file: ".env", secret: true, hosts: ["api.example.com"] },
      { name: "A", file: ".env.local", secret: false },
      { name: "C", file: ".env", secret: false },
      { name: "C", file: ".env.local", secret: true, hosts: [] },
    ];
    const expectedOn = vars.reduce<CloudEnvVar[]>((acc, v) => withFolder(acc, v, true), [...initial]);
    const expectedOff = vars.reduce<CloudEnvVar[]>((acc, v) => withFolder(acc, v, false), [...initial]);
    expect(withAllFolder(initial, vars, true)).toEqual(expectedOn);
    expect(withAllFolder(initial, vars, false)).toEqual(expectedOff);

    const depUpdated = withDependency(initial, { id: "e2", env_vars: [{ name: "DEP", value: "2" }] } as never, true);
    expect(depUpdated.filter((v) => v.scope === "dependency")).toEqual([
      { name: "DEP", value: "2", scope: "dependency", secretRef: "env:e2" },
    ]);
  });

  test("pastedText preserves exact word-count threshold with Unicode whitespace and builds blocks/ranges", () => {
    const exactLimit = Array.from({ length: PASTE_CHIP_WORDS }, () => "x").join(" ");
    const overLimit = `${exactLimit}\u00a0y`;
    expect(isLargePaste(exactLimit)).toBe(false);
    expect(isLargePaste(overLimit)).toBe(true);
    const attachments: ComposerAttachment[] = [
      { id: "1", kind: "pasted", name: "p1", mimeType: "text/plain", size: 3, text: "foo" },
      { id: "2", kind: "text", name: "f.txt", mimeType: "text/plain", size: 1 },
      { id: "3", kind: "pasted", name: "p2", mimeType: "text/plain", size: 3, text: "bar" },
    ];
    expect(pastedTextBlocks(attachments).length).toBe(2);
    expect(shownPrompt("hi", attachments)).toEqual({
      text: "hi\nfoo\nbar",
      pasted: [
        { start: 3, end: 6 },
        { start: 7, end: 10 },
      ],
    });
  });
});
