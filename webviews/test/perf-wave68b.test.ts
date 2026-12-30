// l10n-allow-file: unit and differential parity fixtures for Wave 68B pure-TS hot-path optimizations.
import { describe, expect, test } from "bun:test";
import type { AcpmuxRow, AcpmuxTimeBreakdown } from "../src/agent-session/acpmux/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { Translate } from "../src/agent-session/acpmux/i18n";
import {
  estimateOlderHeight,
  olderReserve,
  payOlderRoom,
  type OlderReserve,
  type OlderReserveInput,
} from "../src/agent-session/acpmux/conversation/olderReserve";
import {
  hasTranscriptCopyText,
  transcriptCopyText,
  transcriptRangeText,
} from "../src/agent-session/acpmux/conversation/transcriptCopy";
import { MACHINE_HUES, machineColor, machineHue } from "../src/agent-session/acpmux/machineColor";
import { sentFrom } from "../src/agent-session/acpmux/conversation/sentFromHarness";
import {
  artifactVersionsForSession,
  changeArtifactPin,
  visibleArtifact,
  type OpenedArtifact,
} from "../src/agent-session/acpmux/conversation/artifactPin";
import type { Artifact } from "../src/agent-session/acpmux/conversation/artifactPreview";
import { askContext, CONTEXT_TURNS, turnsBefore } from "../src/agent-session/acpmux/needsYou/context";
import type { NeedsYouItem } from "../src/agent-session/acpmux/needsYou/model";
import {
  installFailure,
  installProgress,
  OFFLINE_MARK,
  plainInstallFailure,
  RETRY_MARK,
  withNetworkRetry,
} from "../src/agent-session/acpmux/harnesses/installRetry";
import { USAGE_SHOWN, usageSection } from "../src/agent-session/acpmux/session-info/native/usage";
import { NativeInfoActions } from "../src/agent-session/acpmux/session-info/native/model";

const mockT: Translate = ((key: string, params?: Record<string, string | number>) => {
  if (!params) return key;
  const parts = Object.entries(params)
    .map(([k, v]) => `${k}=${v}`)
    .join(",");
  return `${key}(${parts})`;
}) as Translate;

describe("Wave 68B parity: olderReserve", () => {
  const makeRows = (count: number): AcpmuxRow[] =>
    Array.from({ length: count }, (_, i) => ({
      id: `row-${i}`,
      version: 1,
      at: i * 1000,
      kind: i % 5 === 0 ? "user" : i % 5 === 4 ? "assistant" : "tool",
      text: `text ${i}`,
    }));

  test("steady-state scroll, page prepend, refinement, and payOlderRoom parity", () => {
    const rows = makeRows(40);
    const input: OlderReserveInput = {
      sessionId: "s-1",
      rows,
      rowTop: (idx) => idx * 50,
      rowsHeight: 2000,
      canLoadOlder: true,
      earlier: 16,
      rose: 0,
    };
    const first = olderReserve(undefined, input);
    expect(first.reserve).toBe(estimateOlderHeight(input)!);
    expect(first.state?.pinId).toBe("row-0");
    expect(first.state?.prompts).toBe(24);

    // Steady-state scroll pass with unchanged rows and rose preserves exact reserve/state.
    const second = olderReserve(first.state, { ...input, scrolling: true });
    expect(second.reserve).toBe(first.reserve);
    expect(second.state?.end).toBe(first.state?.end);

    // Prepend a taller page above the pin while scrolling: defer refinement.
    const olderPage: AcpmuxRow[] = [
      { id: "old-0", version: 1, at: 0, kind: "user", text: "older prompt" },
      { id: "old-1", version: 1, at: 1, kind: "assistant", text: "older reply" },
    ];
    const combined = [...olderPage, ...rows];
    const duringScroll = olderReserve(second.state, {
      ...input,
      rows: combined,
      rowTop: (idx) => (idx < 2 ? idx * 400 : 800 + (idx - 2) * 50),
      rowsHeight: 2800,
      earlier: 15,
      scrolling: true,
    });
    expect(duringScroll.state?.pinId).toBe("row-0");
    expect(duringScroll.state?.pinIndex).toBe(2);
    expect(duringScroll.state?.deferred).toBe(true);
    expect(duringScroll.reserve + 800).toBe(second.state!.end);

    // Settle after scroll: refines and owes shortfall if taller above pin.
    const settled = olderReserve(duringScroll.state, {
      ...input,
      rows: combined,
      rowTop: (idx) => (idx < 2 ? idx * 400 : 800 + (idx - 2) * 50),
      rowsHeight: 2800,
      earlier: 15,
      scrolling: false,
    });
    expect(settled.state?.deferred).toBeUndefined();
    expect(settled.state?.owed ?? 0).toBeGreaterThan(0);

    // payOlderRoom pays portion of owed room and clears owed when exhausted.
    const paid = payOlderRoom(settled.state, 100);
    expect(paid?.room).toBeCloseTo(settled.state!.room + 75, 5);
    expect(paid?.end).toBeCloseTo(settled.state!.end + 75, 5);
    expect(paid?.height).toBeCloseTo(settled.state!.height + 75, 5);

    const tinyOwed: OlderReserve = { ...settled.state!, owed: 0.6 };
    const cleared = payOlderRoom(tinyOwed, 100);
    expect(cleared?.owed).toBeUndefined();
    expect("owed" in cleared!).toBe(false);
  });

  test("WeakMap loadedPrompts cache invalidates when array is mutated in place", () => {
    const rows = makeRows(10);
    const input: OlderReserveInput = {
      rows,
      rowTop: (i) => i * 40,
      rowsHeight: 400,
      canLoadOlder: true,
      earlier: 4,
    };
    const before = estimateOlderHeight(input);
    rows.push({ id: "extra-user", version: 1, at: 999, kind: "user", text: "new prompt" });
    const after = estimateOlderHeight(input);
    expect(after).not.toBe(before);
    expect(after).toBe(Math.round(4 * (400 / 3) * 1.02));
  });
});

describe("Wave 68B parity: transcriptCopy", () => {
  const refHasText = (text: string | undefined | null) => !!text && /\S/.test(text);

  test("hasTranscriptCopyText matches regex /\\S/ across ASCII, control chars, and Unicode whitespace", () => {
    const samples = [
      "",
      " ",
      "   \t\n\r\v\f  ",
      "\u00A0\u1680\u2000\u2003\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF",
      "  \u00A0x  ",
      "\x00",
      "  \x07  ",
      "\x7f",
      "hello",
      "   hello   ",
      "🚀",
      "  日本語  ",
    ];
    for (const sample of samples) {
      const row: AcpmuxRow = { id: "r", version: 1, at: 0, kind: "assistant", text: sample };
      expect(hasTranscriptCopyText(row)).toBe(refHasText(sample));
    }
  });

  test("transcriptCopyText handles single-part, multi-part, shell, and items without extra whitespace", () => {
    const single: AcpmuxRow = { id: "1", version: 1, at: 0, kind: "user", text: "Hello world" };
    expect(transcriptCopyText(single)).toBe("Hello world");

    const trimmed: AcpmuxRow = { id: "2", version: 1, at: 0, kind: "user", text: "  \n Hello world \t " };
    expect(transcriptCopyText(trimmed)).toBe("Hello world");

    const multi: AcpmuxRow = {
      id: "3",
      version: 1,
      at: 0,
      kind: "tool",
      text: "  Header  ",
      shell: { command: " ls -la ", output: " file.ts\n", error: " warn " } as AcpmuxRow["shell"],
      items: [
        {
          kind: "tool",
          text: "   ",
          tool: { id: "t1", title: "run", kind: "execute", status: "completed", output: "  tool out  " },
        },
        { kind: "tool", text: " item text " },
      ],
    };
    expect(transcriptCopyText(multi)).toBe("Header\n$ ls -la\nfile.ts\nwarn\ntool out\nitem text");

    const empty: AcpmuxRow = { id: "4", version: 1, at: 0, kind: "tool", text: "   " };
    expect(transcriptCopyText(empty)).toBe("");
    expect(hasTranscriptCopyText(empty)).toBe(false);
  });

  test("transcriptRangeText handles 0, 1, and multiple selected IDs plus turnSummary dedup", () => {
    const rows: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 0, kind: "user", text: "Question 1" },
      { id: "a1", version: 1, at: 1, kind: "assistant", text: "Answer 1" },
      { id: "s1", version: 1, at: 2, kind: "turnSummary", text: "Answer 1" },
      { id: "u2", version: 1, at: 3, kind: "user", text: "Question 2" },
      { id: "s2", version: 1, at: 4, kind: "turnSummary", text: "Summary only" },
    ];
    expect(transcriptRangeText(rows, [])).toBe("");
    expect(transcriptRangeText(rows, ["a1"])).toBe("Answer 1");
    expect(transcriptRangeText(rows, ["s1"])).toBe("Answer 1");
    expect(transcriptRangeText(rows, ["a1", "s1"])).toBe("Answer 1");
    expect(transcriptRangeText(rows, ["u1", "a1", "s1", "s2"])).toBe("Question 1\n\nAnswer 1\n\nSummary only");
  });
});

describe("Wave 68B parity: machineColor", () => {
  function refMachineHue(name: string) {
    let hash = 2_166_136_261;
    for (const char of name.trim().toLowerCase()) {
      hash ^= char.codePointAt(0) ?? 0;
      hash = Math.imul(hash, 16_777_619) >>> 0;
    }
    return MACHINE_HUES[hash % MACHINE_HUES.length] ?? "blue";
  }

  test("exact differential parity across ASCII, whitespace, Unicode, astral scalars, and cache eviction", () => {
    const names = [
      "",
      "   ",
      "test-host-alpha",
      " Test-Host-Alpha ",
      "\t\nTEST-HOST-BETA\r ",
      "test-host-gamma",
      "Café-Server",
      "  \u00A0München-01\u3000 ",
      "İSTANBUL",
      "node-🚀-alpha",
      "日本語マシン",
      ...Array.from({ length: 300 }, (_, i) => `  Host-Box-${i}-${String.fromCharCode(65 + (i % 26))}  `),
    ];
    for (const name of names) {
      expect(machineHue(name)).toBe(refMachineHue(name));
      expect(machineColor(name)).toBeTruthy();
    }
    for (const name of names) {
      expect(machineHue(name)).toBe(refMachineHue(name));
    }
  });
});

describe("Wave 68B parity: sentFromHarness", () => {
  test("zero-regex Cc rejection matches /\\p{Cc}/u for all BMP code points and astral scalars", () => {
    const ccRegex = /\p{Cc}/u;
    for (let cp = 0; cp <= 0xffff; cp += 1) {
      if (cp >= 0xd800 && cp <= 0xdfff) continue;
      const sample = `a${String.fromCharCode(cp)}b`;
      const result = sentFrom({ promptId: sample, claimed: { harness: "codex" } });
      expect(result === undefined).toBe(ccRegex.test(sample));
    }
    expect(sentFrom({ promptId: "ok-🚀-id", claimed: { harness: "codex" } })?.promptId).toBe("ok-🚀-id");
  });

  test("confirmation, trimming, optional fields, and empty checked omission parity", () => {
    const confirmedDesktop = sentFrom({
      promptId: "  p-1  ",
      claimed: {
        harness: "claude-code",
        entrypoint: "claude-desktop",
        app: "Claude.app",
        sessionId: "s-1",
        hostSessionId: "local_1",
      },
      checked: { harness: "claude-code", app: "Claude.app", signedBy: "Anthropic" },
    });
    expect(confirmedDesktop).toEqual({
      promptId: "p-1",
      harness: "claude-code",
      label: "Claude desktop",
      sessionId: "s-1",
      hostSessionId: "local_1",
      checked: { harness: "claude-code", app: "Claude.app", signedBy: "Anthropic" },
      confirmed: true,
    });

    const emptyChecked = sentFrom({
      promptId: "p-2",
      claimed: { harness: "claude-code", entrypoint: "sdk-py", sessionId: "   " },
      checked: { harness: "   ", app: "\x00bad" },
    });
    expect(emptyChecked).toEqual({
      promptId: "p-2",
      harness: "claude-code",
      label: "Claude Agent SDK",
      confirmed: false,
    });
    expect("checked" in emptyChecked!).toBe(false);
    expect("sessionId" in emptyChecked!).toBe(false);
  });
});

describe("Wave 68B parity: artifactPin", () => {
  const makeArt = (i: number): Artifact => ({ kind: "html", lang: "html", code: `<p>${i}</p>`, identity: `a-${i}` });

  test("small (<=64 pairs) and large (>64 pairs) version sets resolve identically", () => {
    const smallSnap = Array.from({ length: 4 }, (_, i) => makeArt(i));
    const opened: OpenedArtifact = {
      ...smallSnap[3]!,
      sessionId: "s-1",
      opened: 1,
      pinned: true,
      pinVersions: smallSnap,
    };
    expect(visibleArtifact(opened, "s-2")).toBe(opened);

    expect(artifactVersionsForSession(opened, "s-1", smallSnap.slice(0, 3))).toBe(smallSnap);
    const liveSmall = [...smallSnap, makeArt(4)];
    expect(artifactVersionsForSession(opened, "s-1", liveSmall)).toBe(liveSmall);
    expect(artifactVersionsForSession(opened, "s-1", [])).toBe(smallSnap);

    const largeSnap = Array.from({ length: 10 }, (_, i) => makeArt(i));
    const openedLarge = changeArtifactPin({ ...largeSnap[9]!, sessionId: "s-1", opened: 2 }, true, "s-1", largeSnap);
    expect(openedLarge?.pinVersions).toEqual(largeSnap);
    expect(openedLarge?.pinVersions).not.toBe(largeSnap);

    const liveLargeComplete = [...largeSnap, makeArt(10)];
    expect(artifactVersionsForSession(openedLarge, "s-1", liveLargeComplete)).toBe(liveLargeComplete);
    expect(artifactVersionsForSession(openedLarge, "s-1", largeSnap.slice(1))).toBe(openedLarge!.pinVersions);
  });
});

describe("Wave 68B parity: needsYou/context", () => {
  test("skips tool and incoming rows before trimming, clips long messages, and resolves other sessions", () => {
    const longText = "x".repeat(700);
    const rows: AcpmuxRow[] = [
      { id: "r1", version: 1, at: 1, turnId: "t1", kind: "user", text: "  first prompt  " },
      { id: "r2", version: 1, at: 2, turnId: "t1", kind: "tool", text: "   ignored tool   " },
      { id: "r3", version: 1, at: 3, turnId: "t1", kind: "assistant", text: "first reply" },
      {
        id: "r4",
        version: 1,
        at: 4,
        turnId: "t2",
        kind: "user",
        text: "incoming ignored",
        incoming: { kind: "notice", text: "from peer" },
      },
      { id: "r5", version: 1, at: 5, turnId: "t2", kind: "user", text: longText },
      { id: "r6", version: 1, at: 6, turnId: "t2", kind: "assistant", text: "   \n  " },
      { id: "r7", version: 1, at: 7, turnId: "t2", kind: "assistant", text: "second reply" },
      { id: "r8", version: 1, at: 8, turnId: "t3", kind: "user", text: "later turn" },
    ];
    const turns = turnsBefore(rows, "t2");
    expect(turns.length).toBeLessThanOrEqual(CONTEXT_TURNS);
    expect(turns.map((t) => [t.id, t.who])).toEqual([
      ["r1", "person"],
      ["r3", "agent"],
      ["r5", "person"],
      ["r7", "agent"],
    ]);
    expect(turns[2]!.text.length).toBe(600);
    expect(turns[2]!.text.endsWith("…")).toBe(true);

    const sessions: AcpmuxSessionEntry[] = [
      { sessionId: "other-1", lastMessage: "  latest from other  " },
      { sessionId: "other-2", preview: "preview fallback" },
    ];
    const item: NeedsYouItem = {
      id: "n1",
      sessionId: "other-1",
      kind: "approval",
      ask: "Run command",
      who: { name: "Agent", chief: false },
      answers: [],
    };
    const otherCtx = askContext(item, { sessionId: "open-1", rows }, sessions);
    expect(otherCtx).toEqual({
      turns: [{ id: "latest:other-1", who: "agent", text: "latest from other" }],
      partial: true,
    });
  });
});

describe("Wave 68B parity: harnesses/installRetry", () => {
  test("installProgress noise classification matches reference regex across ASCII & Unicode lines", () => {
    const refNoise = /^\s*$|^\s*(npm|pnpm|yarn)\s+(warn|notice|WARN|NOTICE)\b|^\s*WARN\s+deprecated\b/;
    const lines = [
      "",
      "   \t  ",
      "\u00A0\u2003",
      "npm warn deprecated foo@1.0.0",
      "  pnpm WARN peer dep",
      "\tyarn notice update available",
      "WARN deprecated bar",
      "npm installed 12 packages",
      "Downloading release archive...",
      "node v22.0.0",
      "package extracted",
      "yes",
      "WARNING: custom message",
      OFFLINE_MARK,
      RETRY_MARK,
    ];
    for (const line of lines) {
      const expected =
        line === OFFLINE_MARK
          ? "harnesses.install.waitingNetwork"
          : line === RETRY_MARK
            ? "harnesses.install.retrying"
            : refNoise.test(line)
              ? "harnesses.installing"
              : line;
      expect(installProgress(line, mockT)).toBe(expected);
    }
  });

  test("withNetworkRetry and plainInstallFailure / installFailure parity", () => {
    const wrapped = withNetworkRetry("echo ok", { probeUrl: "https://example.com", pollSeconds: 2, waitSeconds: 10 });
    expect(wrapped.startsWith('/bin/bash -o pipefail -c \'PATH="$PATH:/usr/bin:/bin"\n')).toBe(true);
    expect(wrapped).toContain("online() { curl -sS --max-time 5 -o /dev/null https://example.com ; }");
    expect(wrapped).toContain('[ "$polls" -ge 5 ] && exit "$code"');
    expect(wrapped).toContain("sleep 2");
    expect(() => withNetworkRetry("echo 'bad'")).toThrow();

    expect(plainInstallFailure("curl: (6) Could not resolve host", mockT)).toBe("harnesses.install.networkDropped");
    expect(plainInstallFailure("Try running with --force", mockT)).toBe("harnesses.install.incomplete");
    expect(installFailure("Permission denied", mockT)).toBe("harnesses.commandFailedBecause(reason=Permission denied)");
    expect(installFailure(undefined, mockT)).toBe("harnesses.commandFailed");
  });
});

describe("Wave 68B parity: session-info/native/usage", () => {
  test("usageSection produces exact own, time breakdown, sort, and peer-stripped session rows", async () => {
    const actions = new NativeInfoActions();
    let shownTurn: string | undefined;
    const breakdown: AcpmuxTimeBreakdown = {
      totalMs: 95_000,
      totalTokens: 12_000,
      tokensComplete: false,
      categories: [
        { id: "read", wallMs: 30_000 },
        { id: "edit", wallMs: 20_000 },
        { id: "run", wallMs: 45_000 },
      ],
      spans: [
        { turnSeq: 1, turnId: "t-read-1", category: "read", startAt: 0, endAt: 10_000 },
        { turnSeq: 2, turnId: "t-read-2", category: "read", startAt: 10_000, endAt: 30_000 },
        { turnSeq: 3, category: "edit", startAt: 30_000, endAt: 50_000 },
        { turnSeq: 4, turnId: "t-run-1", category: "run", startAt: 50_000, endAt: 95_000 },
      ],
    };
    const sessions: AcpmuxSessionEntry[] = Array.from({ length: USAGE_SHOWN + 2 }, (_, i): AcpmuxSessionEntry => ({
      sessionId: `s-${i}`,
      title: i === 0 ? "box-a/Build pipeline" : `Session ${i}`,
      ...(i === 0 ? { peer: "box-a" } : {}),
      harness: "claude-code",
      usageStats: {
        costUsd24h: 1 + i,
        tokens24h: 1000 * (i + 1),
        contextTokens: 5000,
        autocompact: "none",
        updatedAt: 1000,
      },
    }));
    const section = usageSection(
      {
        own: {
          costUsd24h: 1.5,
          tokens24h: 50_000,
          contextTokens: 20_000,
          contextWindow: 200_000,
          autocompact: "none",
          compactions24h: 1,
          subagentsLive: 1,
          subagents1h: 2,
          subagents24h: 3,
          launcher: "desktop",
          updatedAt: 1000,
        },
        timeBreakdown: breakdown,
        sessions,
        ranked: sessions,
        chatId: "s-1",
        onOpen: () => {},
        onCompact: () => {},
        onShowSubagents: () => {},
        onShowTurn: (id) => {
          shownTurn = id;
        },
        onSortChange: () => {},
        onExpandedChange: () => {},
        open: true,
        expanded: false,
      },
      actions,
      mockT,
    );
    expect(section).toBeDefined();
    expect(section!.more?.label).toBe(`summary.viewAll(n=${USAGE_SHOWN + 2})`);
    const byId = new Map(section!.rows!.map((r) => [r.id, r]));
    expect(byId.get("own:launcher")?.trailing).toBe("desktop");
    expect(byId.get("own:cap")?.buttons?.[0]?.disabled).toBe(true);
    expect(byId.get("time:read")?.title).toBe("timeBreakdown.read");
    const readAction = byId.get("time:read")?.action;
    expect(readAction).toBeDefined();
    expect(actions.run(readAction!)).toBe(true);
    await Promise.resolve();
    expect(shownTurn).toBe("t-read-1");
    expect(byId.get("time:edit")?.action).toBeUndefined();
    expect(byId.get("time:run")?.action).toBeDefined();
    expect(byId.get("session:s-0")?.title).toBe("Build pipeline");
    expect(byId.get("session:s-0")?.detail).toBe("box-a");
    expect(byId.get("session:s-0")?.action).toBeDefined();
    expect(byId.get("session:s-1")?.action).toBeUndefined();

    expect(usageSection({ sessions: [], open: false }, new NativeInfoActions(), mockT)).toBeUndefined();
  });
});
