import { describe, expect, test } from "bun:test";
import { Window as HappyWindow } from "happy-dom";
import { trimTurnCheckpointsForHidden } from "../src/agent-session/acpmux/changes/useTurnCheckpoints";
import { paintMinimap, type MinimapContext } from "../src/agent-session/acpmux/chatMinimap/paint";
import { captureSnapshot } from "../src/agent-session/acpmux/chatSnapshot/capture";
import { checkpointStrings } from "../src/agent-session/acpmux/checkpoints/strings";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { sourceMenuModel, jumpToFileRows } from "../src/toolbar-model";

describe("Wave 78 — chatMinimap/paint zero-Array.from typed kindCodes buffer", () => {
  test("paintMinimap draws prompt, reply, and tool rows with reusable Uint8Array buffer and grows cleanly", () => {
    const fills: string[] = [];
    const rects: number[][] = [];
    const ctx: MinimapContext = {
      fillStyle: "",
      globalAlpha: 1,
      setTransform() {},
      clearRect() {},
      beginPath() {},
      rect(x: number, y: number, w: number, h: number) {
        rects.push([x, y, w, h]);
      },
      fill() {
        fills.push(String(ctx.fillStyle));
      },
    };
    const makeRows = (count: number): AcpmuxRow[] => {
      const out: AcpmuxRow[] = [];
      for (let i = 0; i < count; i += 1) {
        if (i % 3 === 0) out.push({ id: `u-${i}`, kind: "user", text: "hi" } as unknown as AcpmuxRow);
        else if (i % 3 === 1)
          out.push({ id: `a-${i}`, kind: "assistant", text: "reply", streaming: false } as unknown as AcpmuxRow);
        else out.push({ id: `t-${i}`, kind: "activity" } as unknown as AcpmuxRow);
      }
      return out;
    };
    const rowsSmall = makeRows(6);
    const topsSmall = Float64Array.from(rowsSmall, (_, i) => i * 50);
    const heightsSmall = Float64Array.from(rowsSmall, () => 40);
    const colors = { tool: "#aaa", reply: "#bbb", prompt: "#ccc" };

    const drawn1 = paintMinimap(
      ctx,
      rowsSmall,
      { tops: topsSmall, heights: heightsSmall, totalHeight: 300 },
      {
        width: 60,
        height: 300,
        dpr: 2,
        scale: 0.25,
        colors,
      },
    );
    expect(drawn1).toBeGreaterThan(0);
    expect(fills).toEqual(["#aaa", "#bbb", "#ccc"]);

    // Growing beyond initial buffer size succeeds and draws accurately
    const rowsLarge = makeRows(30);
    const topsLarge = Float64Array.from(rowsLarge, (_, i) => i * 20);
    const heightsLarge = Float64Array.from(rowsLarge, () => 16);
    const drawn2 = paintMinimap(
      ctx,
      rowsLarge,
      { tops: topsLarge, heights: heightsLarge, totalHeight: 600 },
      {
        width: 60,
        height: 300,
        dpr: 2,
        scale: 0.25,
        colors,
      },
    );
    expect(drawn2).toBeGreaterThan(drawn1);
  });
});

describe("Wave 78 — chatSnapshot/capture direct NodeList & handler stripping", () => {
  test("captureSnapshot strips inline on* handlers, scrubs field values, drops script tags, and keeps visible DOM", () => {
    const dom = new HappyWindow({ url: "http://localhost/" });
    try {
      const doc = dom.document as unknown as Document;
      doc.body.innerHTML = `<main id="root" onclick="evil()"><div class="row" ONMOUSEOVER="bad()" data-ok="1"><script>alert(1)</script><input type="text" value="secret"><input type="checkbox" value="keep"><textarea>draft</textarea><p>Hello world</p></div></main>`;
      const snap = captureSnapshot(doc, "dark-theme");
      expect(snap).toBeDefined();
      expect(snap!.html).toContain("Hello world");
      expect(snap!.html).toContain("data-ok");
      expect(snap!.html).not.toContain("onclick");
      expect(snap!.html).not.toContain("ONMOUSEOVER");
      expect(snap!.html).not.toContain("onmouseover");
      expect(snap!.html).not.toContain("<script");
      expect(snap!.html).not.toContain("secret");
      expect(snap!.html).not.toContain("draft");
      expect(snap!.html).toContain("keep");
    } finally {
      dom.close();
    }
  });
});

describe("Wave 78 — checkpoints/strings & useTurnCheckpoints", () => {
  test("checkpointStrings maps every key via single loop without Object.fromEntries", () => {
    const strings = checkpointStrings((key) => `[${key}]`);
    expect(strings.title).toBe("[checkpoint.title]");
    expect(strings.retry).toBe("[checkpoint.retry]");
    expect(strings.noHead).toBe("[checkpoint.noHead]");
    expect(Object.keys(strings).length).toBe(39);
  });

  test("trimTurnCheckpointsForHidden handles empty cache without allocating", () => {
    expect(trimTurnCheckpointsForHidden()).toBe(0);
    expect(trimTurnCheckpointsForHidden("sess-a")).toBe(0);
  });
});

describe("Wave 78 — toolbar-model single-pass source menu & jump rows", () => {
  test("sourceMenuModel respects first selected option semantics and commit children", () => {
    const menu = sourceMenuModel({
      sourceOptions: [
        { value: "uncommitted", label: "Uncommitted", selected: true },
        { value: "commit:abc123", label: "abc123 Fix bug", selected: false },
        { value: "commit:def456", label: "def456 Add perf", selected: true },
      ],
      repoRoot: "/repo",
      activeSource: null,
      typedTransport: true,
      isValidSource: (() => true) as unknown as Parameters<typeof sourceMenuModel>[0]["isValidSource"],
    });
    const committedSection = menu.sections.flat().find((entry) => entry.id === "committed");
    expect(committedSection?.checked).toBe(true);
    expect(committedSection?.children?.length).toBe(2);
    expect(committedSection?.children?.[1]?.checked).toBe(true);

    // First selected option with non-string value yields null selectedValue (parity with .find())
    const nonStringSelected = sourceMenuModel({
      sourceOptions: [
        { value: undefined as unknown as string, label: "Bad", selected: true },
        { value: "unstaged", label: "Unstaged", selected: true },
      ],
      repoRoot: "/repo",
      activeSource: null,
      typedTransport: true,
      isValidSource: (() => true) as unknown as Parameters<typeof sourceMenuModel>[0]["isValidSource"],
    });
    const unstaged = nonStringSelected.sections.flat().find((entry) => entry.id === "unstaged");
    expect(unstaged?.checked).toBe(false);
  });

  test("jumpToFileRows ranks matches and caps results without intermediate slice", () => {
    const items = [
      { id: "src/b/alpha.ts" },
      { id: "src/a/beta.ts" },
      { id: "src/c/alpha-two.ts" },
      { id: "src/alpha/gamma.ts" },
    ];
    const res = jumpToFileRows(items as unknown as Parameters<typeof jumpToFileRows>[0], "alpha", "file", 2);
    expect(res.rows.map((r) => r.id)).toEqual(["src/c/alpha-two.ts", "src/b/alpha.ts"]);
    expect(res.hidden).toBe(1);
  });
});
