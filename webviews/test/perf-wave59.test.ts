import { describe, expect, it } from "bun:test";
import { usedRules } from "../src/agent-session/acpmux/chatSnapshot/usedRules";
import { computerUseTitle, isComputerUseCall } from "../src/agent-session/acpmux/conversation/computerUseCalls";
import { dataUrlImageSize } from "../src/agent-session/acpmux/conversation/imageEntries";
import { clockSeconds, judgeFrame, newJudgeState } from "../src/agent-session/acpmux/conversation/layoutWatch";
import { inkBounds, opticalRowFit } from "../src/agent-session/acpmux/icons/opticalFit";
import { opensBeside, outputLinks } from "../src/agent-session/acpmux/session-info/outputsSectionModel";

describe("TS/Web Wave #59 parity & edge cases", () => {
  describe("layoutWatch: O(N) prefix-max causeAbove & clockSeconds", () => {
    it("parses colon and unit clock strings identically", () => {
      expect(clockSeconds("1:05")).toBe(65);
      expect(clockSeconds("1:02:03")).toBe(3723);
      expect(clockSeconds("14h 53m")).toBe(14 * 3600 + 53 * 60);
      expect(clockSeconds("1m 05s")).toBe(65);
      expect(clockSeconds("not a clock")).toBeUndefined();
    });

    it("attributes mount, unmount, resize, and reflow causes accurately across shifted frames", () => {
      const makeFrame = (frame: number, entries: [string, number, number][]) => ({
        frame,
        at: frame * 16,
        order: entries.map(([id]) => id),
        rows: new Map(entries.map(([id, top, height]) => [id, { id, top, height, kind: "assistant" as const }])),
        scrollTop: 0,
        viewportHeight: 1000,
        scrollHeight: 1000,
        streaming: false,
      });

      // Unmount above
      const prev1 = makeFrame(1, [
        ["a", 0, 40],
        ["b", 40, 40],
        ["c", 80, 40],
      ]);
      const next1 = makeFrame(2, [
        ["a", 0, 40],
        ["c", 40, 40],
      ]);
      const flags1 = judgeFrame(prev1, next1, { inputAt: -10_000, expects: [], state: newJudgeState() });
      expect(flags1.find((f) => f.rowId === "c" && f.invariant === "I2")?.cause).toBe("unmount");

      // Mount above
      const next2 = makeFrame(2, [
        ["a", 0, 40],
        ["new", 40, 30],
        ["b", 70, 40],
        ["c", 110, 40],
      ]);
      const flags2 = judgeFrame(prev1, next2, { inputAt: -10_000, expects: [], state: newJudgeState() });
      expect(flags2.find((f) => f.rowId === "b" && f.invariant === "I2")?.cause).toBe("mount");

      // Resize above
      const next3 = makeFrame(2, [
        ["a", 0, 60],
        ["b", 60, 40],
        ["c", 100, 40],
      ]);
      const flags3 = judgeFrame(prev1, next3, { inputAt: -10_000, expects: [], state: newJudgeState() });
      expect(flags3.find((f) => f.rowId === "b" && f.invariant === "I2")?.cause).toBe("resize");

      // Pure reflow (nothing mounted, unmounted, or resized above)
      const next4 = makeFrame(2, [
        ["a", 0, 40],
        ["b", 55, 40],
        ["c", 95, 40],
      ]);
      const flags4 = judgeFrame(prev1, next4, { inputAt: -10_000, expects: [], state: newJudgeState() });
      expect(flags4.find((f) => f.rowId === "b" && f.invariant === "I2")?.cause).toBe("reflow");
    });
  });

  describe("usedRules: zero-alloc selectorListFits & requiredSlice", () => {
    it("matches escaped Tailwind classes, comma lists, functional pseudos, and attribute selectors", () => {
      const used = {
        classes: new Set(["msg", "hover:bg-blue", "w-1/2", "btn"]),
        ids: new Set(["root"]),
      };
      const rules = [
        { selectorText: ".msg, .missing", cssText: ".msg, .missing { color: red; }" },
        { selectorText: ".hover\\:bg-blue.w-1\\/2", cssText: ".hover\\:bg-blue.w-1\\/2 { display: block; }" },
        { selectorText: '.btn:not(.absent)[data-k="a.b#c"]#root', cssText: ".btn#root { opacity: 1; }" },
        { selectorText: ".btn.missing", cssText: ".btn.missing { color: blue; }" },
        { selectorText: "#other", cssText: "#other { color: green; }" },
      ];
      const out = usedRules({ cssRules: rules } as unknown as CSSStyleSheet, used, "");
      expect(out).toContain(".msg, .missing");
      expect(out).toContain(".hover\\:bg-blue.w-1\\/2");
      expect(out).toContain(".btn#root");
      expect(out).not.toContain(".btn.missing");
      expect(out).not.toContain("#other");
    });
  });

  describe("opticalFit: zero-alloc inkBounds & opticalRowFit", () => {
    it("computes exact cubic Bezier turning-point bounds and scientific notation coordinates", () => {
      const layers = [
        { op: "stroke" as const, w: 2, d: "M0 0 C0 10 10 10 10 0 L1e1 5 Z" },
        { op: "fill" as const, d: "M.5 -1.5 L2.5 .5" },
      ];
      const bounds = inkBounds(layers);
      expect(bounds).toBeDefined();
      expect(bounds!.x0).toBeCloseTo(0, 6);
      expect(bounds!.x1).toBeCloseTo(10, 6);
      expect(bounds!.y0).toBeCloseTo(-1.5, 6);
      expect(bounds!.y1).toBeCloseTo(7.5, 6);
      expect(bounds!.stroke).toBe(2);

      const fit = opticalRowFit(layers);
      expect(fit.viewBox.split(" ")).toHaveLength(4);
    });
  });

  describe("outputsSectionModel: outputLinks & WHATWG-exact opensBeside", () => {
    it("filters links cleanly and matches WHATWG URL semantics for localhost/127.0.0.1 variants", () => {
      const links = outputLinks([
        { id: "1", kind: "assistant", text: "Plain reply with no links" },
        {
          id: "2",
          kind: "assistant",
          text: "See https://example.com/docs/ and https://github.com/org/repo/pull/12.",
        },
      ] as any);
      expect(links).toEqual([{ url: "https://example.com/docs/", label: "example.com/docs" }]);

      expect(opensBeside("https://github.com/manaflow-ai/cmux")).toBe(false);
      expect(opensBeside("http://localhost:5173/app")).toBe(true);
      expect(opensBeside("  http://LOCALHOST:5173/app")).toBe(true);
      expect(opensBeside("http://localhost ")).toBe(true);
      expect(opensBeside("  http://localhost  ")).toBe(true);
      expect(opensBeside("http://LOCALHOST ")).toBe(true);
      expect(opensBeside("http://local\thost:5173/app")).toBe(true);
      expect(opensBeside("http://127.0.0.1:3000/")).toBe(true);
      expect(opensBeside("http://127.1:3000/")).toBe(true);
      expect(opensBeside("http://user@localhost:3000/")).toBe(false);
    });
  });

  describe("imageEntries: zero-copy dataUrlImageSize", () => {
    it("reads PNG, base64 SVG, and percent-encoded SVG dimensions accurately", () => {
      expect(dataUrlImageSize("https://example.com/a.png")).toBeUndefined();
      const png = Buffer.from([
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00,
        0x02, 0x80, 0x00, 0x00, 0x01, 0xe0, 0x08, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      ]).toString("base64");
      expect(dataUrlImageSize(`data:image/png;base64,${png}`)).toEqual({ width: 640, height: 480 });

      const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="320px" height="180px"></svg>';
      expect(dataUrlImageSize(`data:image/svg+xml;base64,${Buffer.from(svg).toString("base64")}`)).toEqual({
        width: 320,
        height: 180,
      });
      expect(dataUrlImageSize(`data:image/svg+xml,${encodeURIComponent('<svg viewBox="0 0 100 50"></svg>')}`)).toEqual({
        width: 100,
        height: 50,
      });
    });
  });

  describe("computerUseCalls: isComputerUseCall & computerUseTitle", () => {
    it("ranks acting steps over passive steps and resolves single script targets", () => {
      const call = {
        server: "cmux",
        tool: "cmux_exec",
        args: { script: 'await cu.get_ui_tree({ app: "Safari" }); await cu.click({ x: 1, y: 2 });' },
      };
      const tool = {
        id: "t1",
        title: "mcp__cmux__cmux_exec",
        kind: "other" as const,
        status: "completed" as const,
        output: JSON.stringify({
          calls: 2,
          call_log: [
            { name: "cu_get_ui_tree", ok: true },
            { name: "cu_click", ok: true },
          ],
        }),
      };
      expect(isComputerUseCall(call, tool)).toBe(true);
      const t = (k: string, p?: Record<string, unknown>) => `${k}:${JSON.stringify(p ?? {})}`;
      const title = computerUseTitle(t as any, [call], [tool]);
      expect(title).toContain("click Safari");
    });
  });
});
