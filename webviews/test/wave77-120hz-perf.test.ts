import { describe, expect, test } from "bun:test";
import { applyChatDisplay, DEFAULT_CHAT_DISPLAY, setChatDisplay } from "../src/agent-session/acpmux/chatDisplay";
import { commandAction } from "../src/agent-session/acpmux/conversation/commandActions";
import { applySwitch, type SwitchView } from "../src/agent-session/acpmux/harnessSwitch";
type AcpmuxSnapshot = Parameters<typeof applySwitch>[0];
import { codeFontFamily, syntaxBackdrops, TERMINAL_FONT_FALLBACK_STACK } from "../src/appearance";
import {
  glowFilter,
  gradientImage,
  offsetInTransform,
  offsetTranslate,
  sceneColor,
  sceneGlass,
  sceneGradient,
  scenePosition,
  sceneStyle,
  textStyle,
} from "../src/apps/scene/sceneStyle";

describe("Wave 77 — sceneStyle zero-alloc hot paths", () => {
  test("sceneColor rejects prototype keys and handles semantic + hex colors", () => {
    expect(sceneColor("primary")).toBe("var(--agent-text)");
    expect(sceneColor("#1a2b3c")).toBe("#1a2b3c");
    expect(sceneColor("#1a2b3cff")).toBe("#1a2b3cff");
    expect(sceneColor("toString")).toBeUndefined();
    expect(sceneColor("constructor")).toBeUndefined();
    expect(sceneColor("not-a-color")).toBeUndefined();
  });

  test("sceneGlass matches exact known levels without allocating", () => {
    expect(sceneGlass("chrome")).toBe("chrome");
    expect(sceneGlass("popover")).toBe("popover");
    expect(sceneGlass("menu")).toBe("menu");
    expect(sceneGlass("chip")).toBe("chip");
    expect(sceneGlass("unknown")).toBeUndefined();
    expect(sceneGlass(null)).toBeUndefined();
  });

  test("sceneGradient validates keys, stop counts, and angle without Object.keys arrays", () => {
    expect(sceneGradient({ linear: { colors: ["primary", "#112233"], angle: -90 } })).toBe(
      "linear-gradient(270deg, var(--agent-text), #112233)",
    );
    expect(sceneGradient({ radial: { colors: ["accent", "clear"] } })).toBe(
      "radial-gradient(closest-side, var(--cmux-accent, var(--agent-text)), transparent)",
    );
    expect(sceneGradient({ linear: { colors: ["primary", "secondary"], extra: 1 } })).toBeUndefined();
    expect(sceneGradient({ radial: { colors: ["primary", "secondary"], angle: 90 } })).toBeUndefined();
    expect(sceneGradient({ linear: { colors: ["primary"] } })).toBeUndefined();
    expect(
      sceneGradient({ linear: { colors: ["primary", "secondary"] }, radial: { colors: ["primary", "secondary"] } }),
    ).toBeUndefined();
    expect(sceneGradient(undefined)).toBeUndefined();
  });

  test("gradientImage caps at 16 valid stops, duplicates single stop, and skips invalid entries", () => {
    expect(gradientImage({ colors: ["invalid", "#abcdef"], angle: 0 })).toBe(
      "linear-gradient(90deg, #abcdef, #abcdef)",
    );
    const twenty = Array.from({ length: 20 }, (_, i) => `#${String(i).padStart(6, "0")}`);
    const out = gradientImage({ colors: ["bad", ...twenty], angle: 45 });
    expect(out?.startsWith("linear-gradient(135deg, #000000, ")).toBe(true);
    expect(out?.split(", ").length).toBe(17); // angle + 16 stops
    expect(gradientImage({ colors: ["bad"] })).toBeUndefined();
    expect(gradientImage(undefined)).toBeUndefined();
  });

  test("sceneStyle computes transform, filter, border, position, frame, and omits empty keys", () => {
    const empty = sceneStyle({});
    expect(Object.keys(empty).length).toBe(0);

    const styled = sceneStyle({
      padding: { top: 4, leading: 8 },
      frame: { width: 100, maxHeight: "infinity" },
      rotation: 45,
      offset: { x: 10, y: 20 },
      blur: 3,
      glow: { color: "#112233", radius: 6, opacity: 0.5 },
      borderColor: "accent",
      borderWidth: 2,
      position: { x: 0.25, unit: "fraction" },
    });
    expect(styled.paddingTop).toBe(4);
    expect(styled.paddingInlineStart).toBe(8);
    expect(styled.width).toBe(100);
    expect(styled.maxHeight).toBe("none");
    expect(styled.transform).toBe("rotate(45deg) translate(10px, 20px)");
    expect(styled.filter).toBe("blur(3px) drop-shadow(0 0 6px color-mix(in srgb, #112233 50%, transparent))");
    expect(styled.borderColor).toBe("var(--cmux-accent, var(--agent-text))");
    expect(styled.borderWidth).toBe(2);
    expect(styled["--app-x"]).toBe("25%");
    expect(styled["--app-y"]).toBe("50%");

    expect(offsetInTransform({ offset: { x: 4 }, rotation: 15 })).toBe(true);
    expect(offsetInTransform({ offset: { x: 4 } })).toBe(false);
    expect(offsetTranslate(undefined)).toBeUndefined();
    expect(glowFilter(undefined)).toBeUndefined();
    expect(scenePosition({})).toBeUndefined();
  });

  test("textStyle handles lineLimit 1, multi-line clamp, and rejects prototype keys", () => {
    const single = textStyle({ font: 14, lineLimit: 1, weight: "toString", fontDesign: "constructor" });
    expect(single.fontSize).toBe(14);
    expect(single.fontWeight).toBeUndefined();
    expect(single.fontFamily).toBeUndefined();
    expect(single.whiteSpace).toBe("nowrap");

    const multi = textStyle({ font: "body", lineLimit: 3, weight: "semibold", fontDesign: "rounded" });
    expect(multi.display).toBe("-webkit-box");
    expect(multi.WebkitLineClamp).toBe(3);
    expect(multi.fontWeight).toBe(600);
    expect(multi.fontFamily).toBe("var(--cmux-app-scene-font-rounded)");
  });
});

describe("Wave 77 — appearance codeFontFamily & syntaxBackdrops", () => {
  test("codeFontFamily fast path and single-pass deduping preserve exact output", () => {
    expect(codeFontFamily("JetBrains Mono")).toBe(`"JetBrains Mono", ${TERMINAL_FONT_FALLBACK_STACK}`);
    expect(codeFontFamily("  ", [])).toBe(`"Menlo", ${TERMINAL_FONT_FALLBACK_STACK}`);
    expect(
      codeFontFamily("SF Mono", [" ", null, "SF Mono", "Fira Code", "Fira Code", "JetBrains Mono", "Fira Code"]),
    ).toBe(`"SF Mono", "Fira Code", "JetBrains Mono", ${TERMINAL_FONT_FALLBACK_STACK}`);
    expect(codeFontFamily("SF Mono", ["Fira Code"])).toBe(`"SF Mono", "Fira Code", ${TERMINAL_FONT_FALLBACK_STACK}`);
  });

  test("syntaxBackdrops returns opaque fallback when window is opaque", () => {
    expect(syntaxBackdrops({ background: "#112233" }, "dark")).toEqual(["#112233"]);
    expect(syntaxBackdrops({}, "light")).toEqual(["#ffffff"]);
  });
});

describe("Wave 77 — chatDisplay applyChatDisplay & hold scheduling", () => {
  test("applyChatDisplay sets style variables and data attributes without Object.entries churn", () => {
    const props = new Map<string, string>();
    const attrs = new Map<string, string>();
    const fakeRoot = {
      style: {
        setProperty(name: string, value: string) {
          props.set(name, value);
        },
        removeProperty(name: string) {
          props.delete(name);
        },
      },
      setAttribute(name: string, value: string) {
        attrs.set(name, value);
      },
      removeAttribute(name: string) {
        attrs.delete(name);
      },
    } as unknown as HTMLElement;

    applyChatDisplay(fakeRoot, DEFAULT_CHAT_DISPLAY, "high", "off");
    expect(props.size).toBeGreaterThan(0);
    expect(attrs.has("data-transcript-color")).toBe(false);

    applyChatDisplay(fakeRoot, { ...DEFAULT_CHAT_DISPLAY, replyFontSize: 16 }, "off", "off");
    expect(attrs.get("data-transcript-reply-size")).toBe("");
    setChatDisplay({});
  });
});

describe("Wave 77 — commandActions single-pass paths", () => {
  test("readFiles deduplicates baseNames for 2 and 3+ files, git add formats paths, and loop vars expand", () => {
    const read2 = commandAction("cat src/a.ts lib/b.ts");
    expect(read2).toEqual({
      key: "command.readFiles",
      values: { n: 2, files: "a.ts, b.ts" },
      files: ["src/a.ts", "lib/b.ts"],
    });

    const readDup2 = commandAction("cat src/a.ts lib/a.ts");
    expect(readDup2?.values).toEqual({ n: 2, files: "a.ts" });

    const read3 = commandAction("cat a/x.ts b/y.ts c/x.ts d/z.ts");
    expect(read3?.values).toEqual({ n: 4, files: "x.ts, y.ts, z.ts" });

    const add = commandAction("git add src/foo.ts test/bar.ts");
    expect(add).toEqual({ key: "command.git.add", values: { paths: "foo.ts, bar.ts" } });

    const loopRead = commandAction("for f in a.md b.md; do cat $f; done");
    expect(loopRead).toEqual({
      key: "command.readFiles",
      values: { n: 2, files: "a.md, b.md" },
      files: ["a.md", "b.md"],
      loop: true,
    });
  });
});

describe("Wave 77 — harnessSwitch applySwitch & withSettling", () => {
  const baseSnapshot = {
    sessionId: "sess-1",
    rows: [],
    catalog: [
      {
        id: "claude",
        name: "Claude Code",
        models: [{ id: "claude-opus", name: "Opus", efforts: ["low", "medium", "high"] }],
      },
    ],
    summary: {
      sessionId: "sess-1",
      turnCount: 1,
      cwd: "/repo",
      harness: "claude",
      model: "claude-opus",
      configOptions: [{ id: "reasoning_effort", category: "thought_level", currentValue: "medium", options: [] }],
    },
  } as unknown as AcpmuxSnapshot;

  test("withSettling returns original snapshot reference when nothing pending changes", () => {
    const view: SwitchView = {
      settling: {
        sessionId: "sess-1",
        options: [{ configId: "reasoning_effort", from: "low", value: "high" }],
        prompts: [],
      },
    };
    const out = applySwitch(baseSnapshot, view);
    expect(out).toBe(baseSnapshot);
  });

  test("withSettling applies matching config option and keeps unchanged entries", () => {
    const view: SwitchView = {
      settling: {
        sessionId: "sess-1",
        options: [{ configId: "reasoning_effort", from: "medium", value: "high" }],
      },
    };
    const out = applySwitch(baseSnapshot, view);
    expect(out).not.toBe(baseSnapshot);
    expect(out.summary?.configOptions?.[0]?.currentValue).toBe("high");
  });

  test("applySwitch projects held effort and fast options in a single pass without Object.entries", () => {
    const view: SwitchView = {
      intent: {
        id: 1,
        harness: "claude",
        cwd: "/repo",
        shown: false,
        phase: "waiting",
        config: {
          model: "claude-opus",
          options: { reasoning_effort: "high", fast_mode: "on" },
        },
        queued: [],
      },
    };
    const out = applySwitch({ ...baseSnapshot, summary: undefined }, view);
    const effort = out.summary?.configOptions?.find((o) => o.id === "reasoning_effort");
    const fast = out.summary?.configOptions?.find((o) => o.id === "fast_mode");
    expect(effort?.currentValue).toBe("high");
    expect(fast?.currentValue).toBe("on");
  });
});
