import { describe, expect, test } from "bun:test";
import {
  BLACK,
  WHITE,
  contrast,
  contrastFromLuminance,
  fromOklch,
  fromOklchTrigPacked8Bit,
  luminance,
  luminance8Bit,
  parseHex,
  quantized,
  toHex,
  toOklch,
  type RGB,
} from "../src/theme/color";
import {
  HIGHLIGHT_FLOORS,
  fitHighlight,
  fitHighlightOn,
  surfaceUnder,
  webKitSelectionColor,
} from "../src/ui/highlightContrast";
import { splitSilentTurnsFull } from "../src/agent-session/acpmux/conversation/silentTurns";
import { filesOnce } from "../src/agent-session/acpmux/attachments";
import {
  readSessionAuth,
  sameSessionAuth,
  UNKNOWN_AUTH,
  type SessionAuth,
} from "../src/agent-session/acpmux/sessionAuth";
import { MockDebugTunablesProvider, sameTunableValue } from "../src/pages/debug-settings/mockProvider";
import { MockHandoffs } from "../src/agent-session/acpmux/handoff/mock";
import { MockCloudProvider } from "../src/pages/cloud/mockProvider";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("Wave #46 performance & parity", () => {
  test("theme/color: parseHex, toHex, quantized, luminance8Bit, and fromOklchTrigPacked8Bit parity", () => {
    expect(parseHex("#abc")).toEqual({ r: 0xaa / 255, g: 0xbb / 255, b: 0xcc / 255 });
    expect(parseHex("  #123456  ")).toEqual({ r: 0x12 / 255, g: 0x34 / 255, b: 0x56 / 255 });
    expect(parseHex("#12345678")).toEqual({ r: 0x12 / 255, g: 0x34 / 255, b: 0x56 / 255 });
    expect(parseHex("#123456zz")).toEqual({ r: 0x12 / 255, g: 0x34 / 255, b: 0x56 / 255 });
    expect(parseHex("")).toBeNull();
    expect(parseHex("#")).toBeNull();
    expect(parseHex("#12")).toBeNull();
    expect(parseHex("#12345")).toBeNull();
    expect(parseHex("#12345g")).toBeNull();
    expect(parseHex("##123456")).toBeNull();

    for (let i = 0; i < 256; i += 17) {
      const rgb: RGB = { r: i / 255, g: (255 - i) / 255, b: ((i * 7) % 256) / 255 };
      expect(quantized(rgb)).toEqual(parseHex(toHex(rgb))!);
      expect(luminance8Bit(i, 255 - i, (i * 7) % 256)).toBe(luminance(rgb));
    }
    expect(contrastFromLuminance(luminance(BLACK), luminance(WHITE))).toBe(contrast(BLACK, WHITE));

    for (let i = 0; i < 500; i += 1) {
      const oklch = {
        l: ((i * 7919) % 1000) / 1000,
        c: ((i * 3571) % 370) / 1000,
        h: ((i * 104729) % 36000) / 100,
      };
      const full = fromOklch(oklch);
      const q = quantized(full);
      const rad = (oklch.h * Math.PI) / 180;
      const packed = fromOklchTrigPacked8Bit(oklch.l, oklch.c, Math.cos(rad), Math.sin(rad));
      expect(((packed >> 16) & 0xff) / 255).toBe(q.r);
      expect(((packed >> 8) & 0xff) / 255).toBe(q.g);
      expect((packed & 0xff) / 255).toBe(q.b);
    }

    const round = toOklch({ r: 0.25, g: 0.5, b: 0.85 });
    const back = fromOklch(round);
    expect(Math.abs(back.r - 0.25)).toBeLessThan(1e-4);
    expect(Math.abs(back.g - 0.5)).toBeLessThan(1e-4);
    expect(Math.abs(back.b - 0.85)).toBeLessThan(1e-4);
  });

  test("ui/highlightContrast: fitHighlightOn, webKitSelectionColor, and solid linear-gradient backgroundLayers", () => {
    expect(webKitSelectionColor({ r: 100, g: 150, b: 200, a: 0.5 })).toEqual({ r: 100, g: 150, b: 200, a: 0.5 });
    const wk = webKitSelectionColor({ r: 179, g: 215, b: 255, a: 1 });
    expect(wk.a).toBe(0.6);
    expect(wk.r).toBeGreaterThanOrEqual(0);
    expect(wk.g).toBeGreaterThanOrEqual(0);
    expect(wk.b).toBeGreaterThanOrEqual(0);

    const fit = fitHighlight({ r: 240, g: 240, b: 240, a: 1 }, WHITE, BLACK, HIGHLIGHT_FLOORS.findCurrent, {
      freeInk: true,
    });
    expect(contrast(fit.fill, WHITE)).toBeGreaterThanOrEqual(HIGHLIGHT_FLOORS.findCurrent.surface);
    expect(contrast(fit.fill, fit.ink)).toBeGreaterThanOrEqual(HIGHLIGHT_FLOORS.findCurrent.ink);

    const multi = fitHighlightOn(
      { r: 120, g: 130, b: 140, a: 0.5 },
      [
        { r: 0.1, g: 0.1, b: 0.12 },
        { r: 0.9, g: 0.92, b: 0.95 },
      ],
      { r: 0.12, g: 0.12, b: 0.14 },
      HIGHLIGHT_FLOORS.selection,
    );
    expect(multi.fill.r).toBeGreaterThanOrEqual(0);
    expect(multi.fill.r).toBeLessThanOrEqual(1);

    const makeFakeElement = (backgroundImage: string, backgroundColor: string): Element => {
      const style = { backgroundImage, backgroundColor, colorScheme: "light" };
      const doc = {
        documentElement: {} as Element,
        defaultView: { getComputedStyle: () => style },
      };
      return { nodeType: 1, parentElement: null, parentNode: null, ownerDocument: doc } as unknown as Element;
    };
    // Solid linear-gradient over white tints the surface; multi-color gradient sheen is ignored.
    const solidLayer = surfaceUnder(
      makeFakeElement("linear-gradient(rgba(0, 0, 0, 0.5), rgba(0, 0, 0, 0.5))", "rgb(255, 255, 255)"),
    );
    expect(Math.abs(solidLayer.r - 0.5)).toBeLessThan(1e-3);
    const sheenLayer = surfaceUnder(
      makeFakeElement("linear-gradient(rgba(0, 0, 0, 0.5), rgba(255, 0, 0, 0.5))", "rgb(255, 255, 255)"),
    );
    expect(sheenLayer).toEqual(WHITE);
    const malformedStop = surfaceUnder(
      makeFakeElement("linear-gradient(rgb(1, 2, 3), rgb(bad))", "rgb(255, 255, 255)"),
    );
    expect(malformedStop).toEqual(WHITE);
  });

  test("conversation/silentTurns: single-pass split, failed activity short-circuit, and nested user guard", () => {
    const rows = [
      {
        id: "bg-1",
        kind: "backgroundTurn",
        at: 1000,
        background: { id: "t1", kind: "task", running: false, quiet: true, title: "Quiet" },
      },
      {
        id: "bg-1-act",
        kind: "activity",
        at: 1100,
        inBackground: "t1",
        items: Array.from({ length: 15 }, (_, k) => ({
          id: `i-${k}`,
          status: "completed",
          tool: { title: `Step ${k}`, kind: "read", status: "completed" },
        })),
      },
      { id: "u-fail", kind: "user", at: 2000, incoming: { kind: "inbox" }, text: "Inbox" },
      {
        id: "u-fail-act",
        kind: "activity",
        at: 2100,
        items: [{ id: "f1", status: "failed", tool: { title: "Check", kind: "read", status: "failed" } }],
      },
      { id: "u-ok", kind: "user", at: 3000, incoming: { kind: "inbox" }, text: "Inbox 2" },
      {
        id: "u-ok-act",
        kind: "activity",
        at: 3100,
        items: [{ id: "ok1", status: "completed", tool: { title: "Inspect", kind: "read", status: "completed" } }],
      },
    ] as unknown as AcpmuxRow[];

    const res = splitSilentTurnsFull(rows, false);
    expect(res.silent.map((s) => s.id)).toEqual(["bg-1", "u-ok"]);
    expect(res.silent[0]!.steps.length).toBe(12);
    expect(res.rows.map((r) => r.id)).toEqual(["u-fail", "u-fail-act"]);
  });

  test("attachments/filesOnce: deduplicates identical image twins while preserving distinct files", async () => {
    const sameA = new File([new Uint8Array([1, 2, 3, 4])], "a.png", { type: "image/png" });
    const sameB = new File([new Uint8Array([1, 2, 3, 4])], "b.png", { type: "image/png" });
    const diffC = new File([new Uint8Array([1, 2, 3, 5])], "c.png", { type: "image/png" });
    const txt1 = new File([new Uint8Array([1, 2, 3, 4])], "a.txt", { type: "text/plain" });
    const txt2 = new File([new Uint8Array([1, 2, 3, 4])], "b.txt", { type: "text/plain" });
    const out = await filesOnce([sameA, sameB, diffC, txt1, txt2], 500);
    expect(out.map((f) => f.name)).toEqual(["a.png", "c.png", "a.txt", "b.txt"]);
  });

  test("sessionAuth/sameSessionAuth: checks all 11 fields and nested login", () => {
    const base: SessionAuth = readSessionAuth({
      state: "routeAuthNeeded",
      source: "routeProbe",
      evidenceAt: 1700000000000,
      detail: "Sign in",
      harness: "claude",
      host: "host-a",
      routeId: "route-1",
      fromSessionId: "sess-1",
      credential: "login",
      provider: "anthropic",
      login: { kind: "route", command: "claude login", host: "host-a", routeId: "route-1" },
    });
    expect(sameSessionAuth(base, structuredClone(base))).toBe(true);
    expect(sameSessionAuth(UNKNOWN_AUTH, { ...UNKNOWN_AUTH })).toBe(true);
    expect(sameSessionAuth(base, { ...base, state: "expired" })).toBe(false);
    expect(sameSessionAuth(base, { ...base, source: "turn" })).toBe(false);
    expect(sameSessionAuth(base, { ...base, evidenceAt: 1700000000001 })).toBe(false);
    expect(sameSessionAuth(base, { ...base, detail: "Other" })).toBe(false);
    expect(sameSessionAuth(base, { ...base, harness: "codex" })).toBe(false);
    expect(sameSessionAuth(base, { ...base, host: null })).toBe(false);
    expect(sameSessionAuth(base, { ...base, routeId: "route-2" })).toBe(false);
    expect(sameSessionAuth(base, { ...base, fromSessionId: "sess-2" })).toBe(false);
    expect(sameSessionAuth(base, { ...base, credential: "apiKey" })).toBe(false);
    expect(sameSessionAuth(base, { ...base, provider: "openai" })).toBe(false);
    expect(sameSessionAuth(base, { ...base, login: undefined })).toBe(false);
    expect(sameSessionAuth(base, { ...base, login: { ...base.login!, kind: "terminal" } })).toBe(false);
    expect(sameSessionAuth(base, { ...base, login: { ...base.login!, command: "other" } })).toBe(false);
    expect(sameSessionAuth(base, { ...base, login: { ...base.login!, host: "host-b" } })).toBe(false);
    expect(sameSessionAuth(base, { ...base, login: { ...base.login!, routeId: null } })).toBe(false);
  });

  test("debug-settings/sameTunableValue, handoff/mock, and cloud/mockProvider parity", async () => {
    expect(sameTunableValue(1.5, 1.5)).toBe(true);
    expect(sameTunableValue(NaN, NaN)).toBe(true);
    expect(sameTunableValue(true, false)).toBe(false);
    expect(sameTunableValue("a", "a")).toBe(true);
    expect(sameTunableValue({ response: 0.3, dampingFraction: 0.8 }, { response: 0.3, dampingFraction: 0.8 })).toBe(
      true,
    );
    expect(sameTunableValue({ response: 0.3, dampingFraction: 0.8 }, { response: 0.4, dampingFraction: 0.8 })).toBe(
      false,
    );
    expect(sameTunableValue({ response: 0.3, dampingFraction: 0.8 }, 0.3)).toBe(false);

    const debugProvider = new MockDebugTunablesProvider();
    expect(debugProvider.overrides.size).toBe(0);

    const handoff = new MockHandoffs(
      () => [{ sessionId: "src-1", harness: "claude", cwd: "/tmp/repo", status: "idle" }],
      () => "tgt-1",
      () => ({ text: "context summary", seq: 1 }),
      async () => ({}),
      () => {},
    );
    const prepared = (await handoff.answer("_acpmux/handoff_prepare", {
      sessionId: "src-1",
      harness: "codex",
      handoffKey: "k-1",
      memoryRefs: ["MEMORY.md:1-10"],
    })) as { handoffId: string; revision: number; capsule: { text: string; memoryRefs: string[] } };
    const updated = (await handoff.answer("_acpmux/handoff_draft", {
      handoffId: prepared.handoffId,
      revision: prepared.revision,
      draftKey: "d-1",
      capsule: { text: prepared.capsule.text, memoryRefs: ["MEMORY.md:1-10", "MEMORY.md:20-30"] },
    })) as { revision: number };
    expect(updated.revision).toBe(prepared.revision + 1);
    // Stale revision with different memoryRefs rejects; same memoryRefs succeeds without bumping stale error.
    await expect(
      handoff.answer("_acpmux/handoff_draft", {
        handoffId: prepared.handoffId,
        revision: prepared.revision,
        draftKey: "d-2",
        capsule: { text: prepared.capsule.text, memoryRefs: ["MEMORY.md:99"] },
      }),
    ).rejects.toThrow(/stale_revision/);
    const sameContent = (await handoff.answer("_acpmux/handoff_draft", {
      handoffId: prepared.handoffId,
      revision: prepared.revision,
      draftKey: "d-3",
      capsule: { text: prepared.capsule.text, memoryRefs: ["MEMORY.md:1-10", "MEMORY.md:20-30"] },
    })) as { revision: number };
    expect(sameContent.revision).toBe(updated.revision + 1);

    const cloud = new MockCloudProvider();
    const firstMachine = cloud.machines[0]!;
    const revBefore = cloud.revision;
    cloud.emitUpsert(structuredClone(firstMachine));
    expect(cloud.revision).toBe(revBefore);
    cloud.emitUpsert({ ...structuredClone(firstMachine), name: "renamed-wave46" });
    expect(cloud.revision).toBe(revBefore + 1);
  });
});
