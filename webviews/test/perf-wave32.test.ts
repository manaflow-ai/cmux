import { describe, expect, test } from "bun:test";
import postcss from "postcss";
import focusRingGate, { gateCssFocusVisible } from "../scripts/postcss/focusRingGate.mjs";
import {
  currentFrameEvent,
  groups,
  initialActivityState,
  matches,
  reduceActivity,
  type ActivityEvent,
  type ActivitySession,
} from "../src/agent-activity/model";

const fullPostcssGate = async (css: string) =>
  (await postcss([focusRingGate()]).process(css, { from: "test.css", map: false })).css;

describe("gateCssFocusVisible selective PostCSS parity (wave 32)", () => {
  test("matches full postcss([focusRingGate()]) byte-for-byte across minified, unminified, @media, url(), and split rules", async () => {
    const samples = [
      // Plain CSS without :focus-visible
      ".plain{color:red}.b{background:url(data:image/svg+xml;utf8,<svg/>)}",
      // Split reveal+ring rule at byte 0 (minified)
      ".btn:focus-visible{opacity:1;outline:2px solid blue}",
      // Split reveal+ring rule AFTER a preceding rule (minified, tests non-root sentinel)
      ".a{color:red}.btn:focus-visible{opacity:1;outline:2px solid blue}.c{margin:0}",
      // @charset prefix before :focus-visible split rule
      '@charset "utf-8";.btn:focus-visible{opacity:1;outline:2px solid blue}',
      // Leading comment + unminified formatting + sibling combinator + :has() + @media
      [
        "/* banner comment */",
        ".plain { background: url(foo\\)bar.png); content: ':focus-visible'; }",
        ".row:hover .act, .row:focus-visible .act { opacity: 1; box-shadow: 0 0 0 2px red; }",
        ".input:focus-visible + .label { outline: 1px solid green; }",
        "@media (prefers-color-scheme: dark) {",
        "  .card:has(:focus-visible) { border-color: white; }",
        "}",
        "/* :focus-visible inside comment */",
        ".tail { display: block; }",
      ].join("\n"),
      // Comment right before a split rule after another rule
      ".first{color:red}/* c */.second:focus-visible{opacity:1;outline:1px solid red}",
      // Tailwind v4 top-level backslash escapes in arbitrary-value selectors (\{, \}, \;, \', \")
      ".foo\\{bar\\}:focus-visible{opacity:1;outline:2px solid red}",
      ".a\\;b:focus-visible{opacity:1;outline:2px solid red}",
      ".before\\:content-\\[\\'x\\'\\]{color:red}.btn:focus-visible{opacity:1;outline:2px solid red}",
      '.bg{background:url("x.png" /* ) }{ */)}.btn:focus-visible{opacity:1;outline:2px solid red}',
      // Valid CSS trailing rule after plain rule
      ".ok{color:blue}.btn:focus-visible{outline:1px solid red}",
    ];

    const sharedCache = new Map<string, string>();
    for (const css of samples) {
      const expected = await fullPostcssGate(css);
      const actualNoCache = await gateCssFocusVisible(css, { from: "test.css" });
      const actualCached1 = await gateCssFocusVisible(css, { from: "test.css", blockCache: sharedCache });
      const actualCached2 = await gateCssFocusVisible(css, { from: "test.css", blockCache: sharedCache });
      expect(actualNoCache).toBe(expected);
      expect(actualCached1).toBe(expected);
      expect(actualCached2).toBe(expected);
    }
    expect(sharedCache.size).toBeGreaterThan(0);

    // Malformed unclosed comment/brace forces chunks === null fallback to full PostCSS
    const unclosedComment = ".a{color:red}/* unclosed comment .btn:focus-visible{outline:1px solid red}";
    await expect(gateCssFocusVisible(unclosedComment, { from: "bad.css" })).rejects.toThrow(/Unclosed comment/);
    const unclosedBrace = ".a{color:red}.btn:focus-visible{outline:1px solid red";
    await expect(gateCssFocusVisible(unclosedBrace, { from: "bad.css" })).rejects.toThrow(/Unclosed block/);
  });
});

describe("agent-activity model zero-allocation hot paths (wave 32)", () => {
  const mkSession = (overrides: Partial<ActivitySession> = {}): ActivitySession => ({
    id: "s1",
    machine: "m1",
    machineName: "AlphaBox",
    label: "Fix Auth",
    agentKind: "claude",
    agentName: "Claude",
    attribution: "",
    workspaceTitle: "CoreRepo",
    terminalTitle: "zsh-main",
    colorHex: "#000000",
    targetApps: ["Safari", "Xcode"],
    status: "active",
    startedAt: 0,
    lastActionAt: 100,
    acts: 1,
    observes: 0,
    errors: 0,
    foregroundOnly: false,
    ...overrides,
  });

  test("currentFrameEvent scans backwards cleanly across sparse, leading, missing, and tail scrubSeq", () => {
    const events: ActivityEvent[] = [
      { seq: 10, time: 1, kind: "act", ok: true },
      { seq: 20, time: 2, kind: "act", ok: true, beforeFrame: { blob: "f20", width: 10, height: 10 } },
      { seq: 30, time: 3, kind: "act", ok: true },
      { seq: 40, time: 4, kind: "act", ok: true, afterFrame: { blob: "f40", width: 10, height: 10 } },
      { seq: 50, time: 5, kind: "act", ok: true },
    ];
    const base = reduceActivity(initialActivityState(), {
      type: "snapshot",
      state: { sessionsByMachine: { m1: [mkSession()] }, eventsBySession: { s1: events }, selectedSessionID: "s1" },
    });

    expect(currentFrameEvent({ ...base, scrubSeq: undefined })?.seq).toBe(40);
    expect(currentFrameEvent({ ...base, scrubSeq: 10 })).toBeUndefined();
    expect(currentFrameEvent({ ...base, scrubSeq: 20 })?.seq).toBe(20);
    expect(currentFrameEvent({ ...base, scrubSeq: 30 })?.seq).toBe(20);
    expect(currentFrameEvent({ ...base, scrubSeq: 40 })?.seq).toBe(40);
    expect(currentFrameEvent({ ...base, scrubSeq: 50 })?.seq).toBe(40);
    // Missing scrubSeq falls back to latest event (seq 50) -> frame at seq 40
    expect(currentFrameEvent({ ...base, scrubSeq: 999 })?.seq).toBe(40);
  });

  test("matches and groups cache lowercased fields without cross-field false matches and invalidate on any input change", () => {
    const s = mkSession({ label: "abc", agentName: "def", targetApps: ["Safari", "Xcode"] });
    expect(matches(s, "ABC")).toBe(true);
    expect(matches(s, "xcode")).toBe(true);
    expect(matches(s, "corerepo")).toBe(true);
    expect(matches(s, "zsh-main")).toBe(true);
    expect(matches(s, "alphabox")).toBe(true);
    // Adjacent fields must never match across field boundaries
    expect(matches(s, "cd")).toBe(false);
    expect(matches(s, "c\0d")).toBe(false);

    const state1 = reduceActivity(initialActivityState(), {
      type: "snapshot",
      state: { sessionsByMachine: { local: [s] }, machineNames: {}, connections: {}, filter: "" },
    });
    const g1 = groups(state1);
    const g1Again = groups(state1);
    expect(g1Again).toBe(g1);

    // Changing any of the 5 memoized inputs produces a fresh projection
    const stateFilter = reduceActivity(state1, { type: "filter", value: "xcode" });
    expect(groups(stateFilter)).not.toBe(g1);
    expect(groups(stateFilter)[0]?.sessions.length).toBe(1);

    const stateThisMac = { ...state1, strings: { ...state1.strings, thisMac: "My Mac" } };
    const gMac = groups(stateThisMac);
    expect(gMac).not.toBe(g1);
    expect(gMac[0]?.name).toBe("My Mac");
  });
});
