// l10n-allow-file: deterministic unit and differential parity fixtures for Wave 69A pure-TS hot paths.
import { afterEach, describe, expect, test } from "bun:test";
import { translate, type Translate } from "../src/agent-session/acpmux/i18n";
import {
  computerStatusOf,
  elapsedSeconds,
  sizeRow,
  sleepRow,
  statusChipText,
  statusLine,
  statusTicks,
  whyRow,
  type ComputerPhase,
  type ComputerStatus,
  type MoveFailure,
  type WhyReason,
} from "../src/agent-session/acpmux/auto/computerStatus";
import { consentView, type InferenceTiers } from "../src/agent-session/acpmux/inferenceConsent";
import { cloudSetupName, readCloudSetupNeed } from "../src/agent-session/acpmux/cloudSetup";
import { sourcesSection, type SourcesInput } from "../src/agent-session/acpmux/session-info/native/sources";
import { NativeInfoActions } from "../src/agent-session/acpmux/session-info/native/model";
import { SOURCES_SHOWN, sourceLabels, sourcePath } from "../src/agent-session/acpmux/session-info/sourcesSectionModel";
import type { SummarySource } from "../src/agent-session/acpmux/summary/sessionSummary";
import { drewHiddenRows, hiddenReply, hiddenReplyOnly } from "../src/agent-session/acpmux/hiddenReply";
import { BACKGROUND_TURN } from "../src/agent-session/acpmux/conversation/backgroundTurns";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { needsYouLink, needsYouTarget } from "../src/agent-session/acpmux/needsYou/links";
import { askItemId } from "../src/agent-session/acpmux/needsYou/model";
import { chiefParticipant, chiefPresence } from "../src/agent-session/acpmux/multiplayer/chiefAdapter";
import type { Participant } from "../src/agent-session/acpmux/multiplayer/participants";
import type { HomeParticipant } from "../src/pages/home-channels/types";
import { agentDots, dotCounts, dotState, type AgentDot } from "../src/agent-session/acpmux/dotGrid/dotGridModel";
import {
  listed,
  sessionTitle,
  withoutChildren,
  type AcpmuxSessionEntry,
} from "../src/agent-session/acpmux/sessionList";

const t: Translate = (key, values) => translate(key, values, "en");

describe("Wave 69A: auto/computerStatus", () => {
  const fmt = (ms: number) => `t${ms}`;
  const base: ComputerStatus = {
    session_id: "sess-1",
    home: "cloud",
    phase: "running",
    size: { mode: "auto" },
    sleep: { mode: "auto" },
  };

  test("computerStatusOf parses all valid shapes and rejects malformed inputs identically", () => {
    const phases: ComputerPhase[] = [
      "running",
      "preparing",
      "moving",
      "move_failed",
      "reconnecting",
      "sleeping",
      "paused_spend_cap",
      "paused_pool_spent",
      "staying_local_slots_full",
    ];
    const failures: MoveFailure[] = ["network_dropped", "mac_slept", "refused", "other"];
    const reasons: WhyReason[] = [
      "mac_memory_pressure",
      "mac_busy",
      "lid_closed",
      "grew_for_memory",
      "person_moved",
      "slots_full",
      "spend_cap",
    ];

    for (const phase of phases) {
      const parsed = computerStatusOf({
        session_id: "s",
        home: "peer",
        phase,
        phase_since_ms: 1234,
        move: { direction: "to_mac", cancellable: true, failure: failures[0] },
        shape: { vcpu: 4, memory_gib: 8 },
        size: { mode: "pinned", vcpu: 8, memory_gib: 16 },
        sleep: { mode: "keep_awake", until_ms: 5678 },
        why: { at_ms: 999, reason: reasons[0], command: "bun test" },
      });
      expect(parsed).toEqual({
        session_id: "s",
        home: "peer",
        phase,
        phase_since_ms: 1234,
        move: { direction: "to_mac", cancellable: true, failure: "network_dropped" },
        shape: { vcpu: 4, memory_gib: 8 },
        size: { mode: "pinned", vcpu: 8, memory_gib: 16 },
        sleep: { mode: "keep_awake", until_ms: 5678 },
        why: { at_ms: 999, reason: "mac_memory_pressure", command: "bun test" },
      });
    }

    expect(computerStatusOf(null)).toBeUndefined();
    expect(computerStatusOf([])).toBeUndefined();
    expect(computerStatusOf({ session_id: "", home: "cloud", phase: "running" })).toBeUndefined();
    expect(computerStatusOf({ session_id: "s", home: "unknown", phase: "running" })).toBeUndefined();
    expect(computerStatusOf({ session_id: "s", home: "cloud", phase: "paused" })).toBeUndefined();

    const defaulted = computerStatusOf({
      session_id: "s2",
      home: "this_mac",
      phase: "sleeping",
      phase_since_ms: Number.NaN,
      move: { direction: "bogus", cancellable: "yes", failure: "bogus" },
      shape: { vcpu: Number.POSITIVE_INFINITY, memory_gib: 4 },
      size: { mode: "pinned", vcpu: "4", memory_gib: 8 },
      sleep: { mode: "keep_awake", until_ms: Number.NaN },
      why: { at_ms: 10, reason: "bogus" },
    });
    expect(defaulted).toEqual({
      session_id: "s2",
      home: "this_mac",
      phase: "sleeping",
      move: { direction: "to_cloud", cancellable: false },
      size: { mode: "auto" },
      sleep: { mode: "keep_awake" },
    });
  });

  test("statusLine, statusChipText, sizeRow, sleepRow, whyRow, elapsedSeconds, statusTicks parity", () => {
    expect(statusLine(base, 50_000, t)).toBeUndefined();
    expect(statusTicks(base)).toBe(false);
    expect(statusTicks({ ...base, phase: "preparing", phase_since_ms: 1000 })).toBe(true);
    expect(elapsedSeconds({ ...base, phase_since_ms: 10_000 }, 15_999)).toBe(5);
    expect(elapsedSeconds({ ...base, phase_since_ms: 20_000 }, 15_000)).toBe(0);
    expect(elapsedSeconds(base, 15_000)).toBe(0);

    expect(statusChipText({ text: "Move didn't finish · Still on Cloud", actions: [] })).toBe("Move didn't finish");
    expect(statusChipText({ text: "Reconnecting to Cloud…", actions: [] })).toBe("Reconnecting to Cloud…");
    expect(statusChipText({ text: " · trailing", actions: [] })).toBe("");

    const failed = statusLine(
      {
        ...base,
        home: "this_mac",
        phase: "move_failed",
        move: { direction: "to_cloud", cancellable: false, failure: "mac_slept" },
      },
      10_000,
      t,
    );
    expect(failed?.text).toContain(" · ");
    expect(failed?.actions.map((a) => a.id)).toEqual(["retry"]);

    expect(sizeRow(base, t)).toEqual({ auto: true, pinned: false });
    expect(Object.hasOwn(sizeRow(base, t), "note")).toBe(false);
    expect(sizeRow({ ...base, shape: { vcpu: 2, memory_gib: 4 } }, t).note).toContain("2");
    expect(sleepRow({ ...base, sleep: { mode: "keep_awake", until_ms: 42 } }, t, fmt).note).toContain("t42");
    for (const reason of [
      "mac_memory_pressure",
      "mac_busy",
      "lid_closed",
      "grew_for_memory",
      "person_moved",
      "slots_full",
      "spend_cap",
    ] as WhyReason[]) {
      const sentence = whyRow({ ...base, why: { at_ms: 7, reason } }, t, fmt);
      expect(sentence).toContain("t7");
    }
  });
});

describe("Wave 69A: inferenceConsent", () => {
  function refStrip(name: string, providers: readonly string[]): string {
    return providers.reduce((acc, by) => (acc.endsWith(` (${by})`) ? acc.slice(0, -by.length - 3) : acc), name);
  }

  test("differential parity for provider suffix stripping and consentView edge cases", () => {
    const providerSets = [[], ["Particle"], ["Particle", "OpenRouter"], ["A", "B", ""], ["LongProviderName"]];
    const modelNames = [
      "GLM 5.3 Flash (Particle)",
      "DeepSeek V4 (OpenRouter)",
      "Chained (B) (A)",
      "Reversed (A) (B)",
      "Empty ()",
      "NoParen",
      "Short)",
      "()",
      " ()",
      "Model (Particle) extra",
      "Model(Particle)",
    ];

    for (const providers of providerSets) {
      const tiers: InferenceTiers = {
        state: "available",
        retention: {
          available: true,
          providers,
          models: modelNames.map((name, idx) => ({ id: `m${idx}`, name })),
          consented_at: null,
          team_required: false,
          team_enabled: false,
          can_manage_team: false,
          active: false,
          quota: [],
          free: true,
          retained_multiplier: 5,
          estimated_prompts: { zdr: 100, retained: 500 },
        },
      };
      const view = consentView(tiers);
      expect(view.show).toBe(true);
      if (view.show) {
        expect(view.provider).toBe(providers.join(", "));
        expect(view.models).toEqual(modelNames.map((name) => refStrip(name, providers)));
        expect(view.multiplier).toBe(5);
        expect(view.free).toBe(true);
        expect(view.prompts).toBe(500);
        expect(view.promptsZdr).toBe(100);
      }
    }

    expect(consentView(undefined)).toEqual({ show: false, reason: "unavailable" });
    expect(consentView({ state: "unavailable" })).toEqual({ show: false, reason: "unavailable" });
  });
});

describe("Wave 69A: cloudSetup", () => {
  function refSetupFamily(value: unknown): boolean {
    return (
      typeof value === "string" &&
      value.length <= 128 &&
      value.split("/").every((part) => part.length > 0 && !/[^a-zA-Z0-9._:@-]/.test(part))
    );
  }
  function refMachine(value: unknown): boolean {
    return typeof value === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(value);
  }

  test("differential parity for cloudSetupName and readCloudSetupNeed", () => {
    const families = [
      "claude",
      "codex",
      "gemini",
      "antigravity",
      "grok",
      "cursor",
      "github-copilot",
      "openrouter",
      "custom/provider:v2@beta_1.0-rc",
      "",
      "/",
      "/leading",
      "trailing/",
      "double//slash",
      "bad space",
      "non-ascii-\u00e9",
      "a".repeat(128),
      "a".repeat(129),
    ];
    for (const family of families) {
      const need = readCloudSetupNeed({ family });
      expect(Boolean(need)).toBe(refSetupFamily(family));
    }
    expect(cloudSetupName("github-copilot")).toBe("GitHub Copilot");
    expect(cloudSetupName("openrouter")).toBe("OpenRouter");
    expect(cloudSetupName("toString")).toBe("toString");

    const machines = ["", "abc", "mac-studio_01", "bad.dot", "bad/slash", "a".repeat(128), "a".repeat(129), 42];
    for (const machine of machines) {
      const need = readCloudSetupNeed({ family: "claude", machine });
      expect(need?.machine).toBe(refMachine(machine) ? (machine as string) : undefined);
    }

    const full = readCloudSetupNeed({
      family: "claude",
      model: `  ${"m".repeat(140)}  `,
      machine: "vm-1",
      timedOut: true,
      error: `  ${"e".repeat(260)}  `,
    });
    expect(full).toEqual({
      family: "claude",
      model: "m".repeat(128),
      machine: "vm-1",
      timedOut: true,
      error: "e".repeat(240),
    });
    expect(readCloudSetupNeed(null)).toBeUndefined();
    expect(readCloudSetupNeed("claude")).toBeUndefined();
  });
});

describe("Wave 69A: session-info/native/sources", () => {
  test("differential parity with sourceLabels when collapsed and expanded", () => {
    const sources: SummarySource[] = [
      { kind: "image", label: "image.png", image: { id: "i1", source: "Clipboard" } },
      { kind: "file", label: "src/app.ts" },
      { kind: "image", label: "  diagram.png  ", image: { id: "i2" } },
      { kind: "pullRequest", label: "org/repo#12", url: "https://github.com/org/repo/pull/12" },
      { kind: "image", label: "image.png", image: { id: "i3" } },
      { kind: "url", label: "Docs", url: "https://example.com/docs" },
      { kind: "file", label: "src/failed.ts" },
    ];
    const expectedLabels = sourceLabels(t, sources);

    const makeInput = (expanded: boolean): SourcesInput => ({
      sources,
      folders: ["/Users/dev/extra"],
      cwd: "/Users/dev/repo",
      failures: { "/Users/dev/repo/src/failed.ts": "Denied" },
      onOpenFile: () => undefined,
      onOpenBeside: () => undefined,
      onRemoveFolder: () => undefined,
      expanded,
      onExpandedChange: () => undefined,
      open: true,
    });

    const collapsed = sourcesSection(makeInput(false), new NativeInfoActions(), t)!;
    expect(collapsed.meta).toBe(String(sources.length + 1));
    expect(collapsed.rows.length).toBe(1 + SOURCES_SHOWN);
    expect(collapsed.rows[0]!.id).toBe("folder:/Users/dev/extra");
    for (let i = 0; i < SOURCES_SHOWN; i += 1) {
      expect(collapsed.rows[1 + i]!.title).toBe(expectedLabels[i]);
    }
    expect(collapsed.more?.label).toBe(t("summary.viewAll", { n: sources.length }));

    const expanded = sourcesSection(makeInput(true), new NativeInfoActions(), t)!;
    expect(expanded.rows.length).toBe(1 + sources.length);
    for (let i = 0; i < sources.length; i += 1) {
      expect(expanded.rows[1 + i]!.title).toBe(expectedLabels[i]);
    }
    expect(expanded.rows[1 + 6]).toMatchObject({
      subtitle: "Denied",
      tone: "failed",
      help: "Denied",
    });
    expect(expanded.rows[1 + 1]!.help).toBe(sourcePath("src/app.ts", "/Users/dev/repo"));
    expect(expanded.more?.label).toBe(t("summary.showFewer"));

    expect(
      sourcesSection(
        { sources: [], expanded: false, onExpandedChange: () => undefined, open: true },
        new NativeInfoActions(),
        t,
      ),
    ).toBeUndefined();
  });
});

describe("Wave 69A: hiddenReply", () => {
  afterEach(() => {
    hiddenReply.reset();
  });

  test("reusable drawnTailSet, same-reference fast path, flush, and redraw parity", () => {
    const user: AcpmuxRow = { id: "u1", version: 1, at: 1, kind: "user", text: "hi" };
    const line: AcpmuxRow = {
      id: `${BACKGROUND_TURN}-bg1`,
      version: 1,
      at: 2,
      kind: BACKGROUND_TURN,
      background: { id: "bg1", trigger: "task_notification", running: true },
    };
    const r1: AcpmuxRow = {
      id: "r1",
      version: 1,
      at: 3,
      kind: "assistant",
      text: "Working",
      streaming: true,
      inBackground: "bg1",
    };
    const r2: AcpmuxRow = { ...r1, version: 2, text: "Working on it" };
    const drawn = { rows: [user, line, r1], connection: "agent_message_chunk" } as AcpmuxSnapshot;
    const next = { rows: [user, line, r2], connection: "agent_message_chunk" } as AcpmuxSnapshot;

    // Before drewHiddenRows, always -1
    expect(hiddenReplyOnly(drawn, next)).toBe(-1);

    const visibleRows = [user, line];
    drewHiddenRows(visibleRows);
    expect(hiddenReplyOnly(drawn, next)).toBe(2);
    // Repeated same-reference call remains consistent
    drewHiddenRows(visibleRows);
    expect(hiddenReplyOnly(drawn, next)).toBe(2);

    let flushes = 0;
    const off = hiddenReply.onFlush(() => {
      flushes += 1;
    });
    hiddenReply.set(next, 2);
    expect(hiddenReply.pending()).toBe(1);

    // Same visibleRows still doesn't include r1 -> no flush
    drewHiddenRows(visibleRows);
    expect(flushes).toBe(0);

    // Redraw with stale snapshot keeps pending, redraw with next clears pending
    hiddenReply.redraw(drawn);
    expect(hiddenReply.pending()).toBe(1);
    hiddenReply.redraw(next);
    expect(hiddenReply.pending()).toBe(0);

    // Re-arm and flush when transcript renders the hidden row
    hiddenReply.set(next, 2);
    drewHiddenRows([user, line, r1]);
    expect(flushes).toBe(1);
    expect(hiddenReply.pending()).toBe(0);

    // Undefined resets drawnTail
    drewHiddenRows(undefined);
    expect(hiddenReplyOnly(drawn, next)).toBe(-1);
    off();
  });
});

describe("Wave 69A: needsYou/links", () => {
  const REF_TOKEN = /^[A-Za-z0-9._-]{1,200}$/;
  const REF_LINK = /^cmux(?:-[a-z0-9-]+)?:\/\/needs-you\/([^/?#]+)$/;
  function refTarget(href: string): string | undefined {
    const id = REF_LINK.exec(href.trim())?.[1];
    return id && REF_TOKEN.test(id) ? askItemId(id) : undefined;
  }
  function refLink(id: string, scheme = "cmux"): string | undefined {
    return REF_TOKEN.test(id) ? `${scheme}://needs-you/${id}` : undefined;
  }

  test("differential parity across valid, trimmed, unicode-trimmed, and invalid links", () => {
    const cases = [
      "",
      "https://example.com/needs-you/abc",
      "file:///tmp/test",
      "cmux://needs-you/abc",
      "cmux://needs-you/550e8400-e29b-41d4-a716-446655440000",
      "  cmux-dev://needs-you/ask_1.2-3  ",
      "\t\ncmux-nightly-2://needs-you/a\r\n",
      "\u00a0cmux://needs-you/unicode-space\ufeff",
      "cmux--a://needs-you/ok",
      "cmux-://needs-you/bad-empty-suffix",
      "cmux-DEV://needs-you/uppercase-scheme",
      "cmux://needs-you/",
      "cmux://needs-you/has/slash",
      "cmux://needs-you/has?query=1",
      "cmux://needs-you/has#frag",
      "cmux://needs-you/bad space",
      `cmux://needs-you/${"a".repeat(200)}`,
      `cmux://needs-you/${"a".repeat(201)}`,
      "cmux://other/abc",
      "cmux://needs-you/ok\u00a0",
    ];
    for (const c of cases) {
      expect(needsYouTarget(c)).toBe(refTarget(c));
    }

    const ids = ["", "a", "A-Z_0.9", "bad/id", "bad space", "x".repeat(200), "x".repeat(201)];
    for (const id of ids) {
      expect(needsYouLink(id)).toBe(refLink(id));
      expect(needsYouLink(id, "cmux-dev")).toBe(refLink(id, "cmux-dev"));
    }
  });
});

describe("Wave 69A: multiplayer/chiefAdapter", () => {
  function refChiefPresence(
    members: ReadonlyMap<string, HomeParticipant>,
    me: string,
    typing: readonly string[],
    viewing: readonly string[] = [],
  ) {
    const pick = (ids: readonly string[]) => {
      const seen = new Set<string>();
      const out: Participant[] = [];
      for (const id of ids) {
        if (id === me || seen.has(id)) continue;
        seen.add(id);
        const person = chiefParticipant(members.get(id));
        if (person) out.push(person);
      }
      return out;
    };
    return { viewing: pick([...viewing, ...typing]), typing: pick(typing) };
  }

  test("differential parity across empty, single, duplicate, padded-key, and mixed presence inputs", () => {
    const members = new Map<string, HomeParticipant>([
      ["me", { id: "me", name: "Me", kind: "human", chief: false }],
      ["ana", { id: "ana", name: "Ana Ruiz", kind: "human", chief: false }],
      ["sam", { id: "sam", name: "Sam Okafor", kind: "human", chief: false }],
      [" padded ", { id: " padded ", name: "Padded User", kind: "human", chief: false }],
      ["chief", { id: "chief", name: "Chief", kind: "agent", chief: true }],
    ]);

    const pairs: [string[], string[]][] = [
      [[], []],
      [["me"], []],
      [[], ["me"]],
      [["ana"], []],
      [[], ["sam"]],
      [["ana"], ["ana"]],
      [
        ["ana", "ana", "chief", "me"],
        ["sam", "ana", "missing", "sam"],
      ],
      [[" padded "], [" padded ", "sam"]],
      [
        ["ana", "sam"],
        ["sam", "ana"],
      ],
    ];

    for (const [typing, viewing] of pairs) {
      expect(chiefPresence(members, "me", typing, viewing)).toEqual(refChiefPresence(members, "me", typing, viewing));
    }
  });
});

describe("Wave 69A: dotGrid/dotGridModel", () => {
  function refAgentDots(sessions: readonly AcpmuxSessionEntry[]) {
    const dots: AgentDot[] = [];
    const seen = new Set<string>();
    for (const session of withoutChildren(sessions.filter(listed))) {
      if (seen.has(session.sessionId)) continue;
      seen.add(session.sessionId);
      dots.push({ sessionId: session.sessionId, title: sessionTitle(session), state: dotState(session) });
    }
    return dots;
  }

  test("differential parity with withoutChildren(sessions.filter(listed)) across parents, subagents, duplicates, and asks", () => {
    const sessions: AcpmuxSessionEntry[] = [
      { sessionId: "p1", title: "Parent 1", status: "running", indicator: "working" } as AcpmuxSessionEntry,
      { sessionId: "p1", title: "Parent 1 dup", status: "idle", indicator: "done" } as AcpmuxSessionEntry,
      { sessionId: "p2", title: "Parent 2 archived", archived: true, indicator: "working" } as AcpmuxSessionEntry,
      // Folded child of listed parent p1
      {
        sessionId: "c1",
        spawnedBy: "p1",
        title: "Child folded",
        status: "running",
        indicator: "working",
      } as AcpmuxSessionEntry,
      // Unfolded child of listed parent p1 because it waits on person (input mark)
      {
        sessionId: "c2",
        spawnedBy: "p1",
        title: "Child input",
        status: "idle",
        indicator: "input",
      } as AcpmuxSessionEntry,
      // Unfolded child of listed parent p1 because pendingPermissions > 0
      {
        sessionId: "c3",
        spawnedBy: "p1",
        title: "Child perm",
        status: "running",
        indicator: "working",
        pendingPermissions: 1,
      } as AcpmuxSessionEntry,
      // Folded child whose indicator is lost despite pendingPermissions
      {
        sessionId: "c4",
        spawnedBy: "p1",
        title: "Child lost",
        status: "waiting",
        indicator: "lost",
        pendingPermissions: 1,
      } as AcpmuxSessionEntry,
      // Child of archived parent p2 -> parent not listed, so child stays visible
      {
        sessionId: "c5",
        spawnedBy: "p2",
        title: "Orphan child",
        status: "idle",
        indicator: "failed",
      } as AcpmuxSessionEntry,
      // Unread parent
      { sessionId: "p3", title: "Done chat", status: "idle", indicator: "done", unread: true } as AcpmuxSessionEntry,
    ];

    const actual = agentDots(sessions);
    const expected = refAgentDots(sessions);
    expect(actual).toEqual(expected);
    expect(dotCounts(actual)).toEqual({
      running: 2,
      approval: 1,
      done: 1,
      error: 1,
      idle: 0,
    });

    // No-subagent fast path
    const flat = sessions.filter((s) => !s.spawnedBy);
    expect(agentDots(flat)).toEqual(refAgentDots(flat));
    expect(agentDots([])).toEqual([]);
  });
});
