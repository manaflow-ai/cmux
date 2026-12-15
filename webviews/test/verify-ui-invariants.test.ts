import { describe, expect, test } from "bun:test";
import path from "node:path";
import {
  buildBrowserInvariantInitScript,
  evaluateHitTestSamples,
  evaluateLayoutShifts,
  evaluateRuntimeHygiene,
  evaluateScrollFsl,
  findLeakedI18nKeys,
} from "../scripts/ui-invariants/engine";
import { ALL_BUILTIN_SCENARIOS, buildScenarioHtml } from "../scripts/ui-invariants/scenarios";
import { parseCliArgs, runUiInvariantsCli } from "../scripts/verify-ui-invariants";

const webviewsRoot = path.resolve(import.meta.dir, "..");

describe("UI invariant evaluators", () => {
  test("catches floating 'Add to chat' toolbar occluded by hovered row z-index: 1", () => {
    const violations = evaluateHitTestSamples("floating-toolbar-non-occlusion", '[data-testid="add-to-chat-btn"]', [
      {
        label: "center",
        x: 120,
        y: 60,
        stack: [
          { tag: "div", classes: ["transcript-row", "is-hovered"], zIndex: "1", withinTarget: false },
          { tag: "button", classes: ["add-to-chat"], zIndex: "0", withinTarget: true },
        ],
      },
    ]);
    expect(violations).toHaveLength(1);
    expect(violations[0]?.kind).toBe("hit-test-occluded");
    expect(violations[0]?.message).toContain("occluded");
    expect(violations[0]?.message).toContain("transcript-row.is-hovered[z-index=1]");
  });

  test("passes when floating toolbar is top-most across all sample points", () => {
    const violations = evaluateHitTestSamples("floating-toolbar-non-occlusion", '[data-testid="add-to-chat-btn"]', [
      {
        label: "center",
        x: 120,
        y: 60,
        stack: [
          { tag: "button", classes: ["add-to-chat"], zIndex: "200", withinTarget: true },
          { tag: "div", classes: ["transcript-row", "is-hovered"], zIndex: "1", withinTarget: false },
        ],
      },
    ]);
    expect(violations).toEqual([]);
  });

  test("catches Working for 6s <-> Thinking vertical jump and CLS", () => {
    const result = evaluateLayoutShifts(
      "status-transition-zero-cls",
      [{ value: 0.042, hadRecentInput: false, startTime: 100 }],
      [
        {
          selector: '[data-testid="anchored-reply"]',
          transition: "working->thinking",
          beforeTop: 56,
          afterTop: 74,
          beforeHeight: 44,
          afterHeight: 44,
        },
      ],
    );
    expect(result.clsScore).toBeCloseTo(0.042, 4);
    expect(result.maxAnchorJumpPx).toBe(18);
    expect(result.violations).toHaveLength(2);
    expect(result.violations.every((v) => v.kind === "layout-shift")).toBe(true);
  });

  test("passes when status transitions keep 0 CLS and sub-pixel stability", () => {
    const result = evaluateLayoutShifts(
      "status-transition-zero-cls",
      [{ value: 0.05, hadRecentInput: true, startTime: 50 }],
      [
        {
          selector: '[data-testid="anchored-reply"]',
          transition: "working->thinking",
          beforeTop: 56,
          afterTop: 56,
          beforeHeight: 44,
          afterHeight: 44,
        },
      ],
    );
    expect(result.clsScore).toBe(0);
    expect(result.violations).toEqual([]);
  });

  test("catches 120Hz scroll forced synchronous layout storms inside rAF", () => {
    const result = evaluateScrollFsl("scroll-120hz-zero-fsl", [
      { frame: 4, writeKind: "style.transform", readKind: "getBoundingClientRect", target: "div#scroll-indicator" },
      { frame: 4, writeKind: "classList.add", readKind: "scrollTop", target: "div#scroller" },
    ]);
    expect(result.totalFsl).toBe(2);
    expect(result.peakFslPerFrame).toBe(2);
    expect(result.violations).toHaveLength(1);
    expect(result.violations[0]?.kind).toBe("forced-sync-layout");
    expect(result.violations[0]?.message).toContain("style.transform -> getBoundingClientRect");
  });

  test("catches console errors, uncaught page errors, broken images, collapsed SVGs, and leaked i18n keys", () => {
    const violations = evaluateRuntimeHygiene(
      "runtime-hygiene-and-icons",
      [
        { kind: "console-error", text: "TypeError: Cannot read properties of undefined" },
        { kind: "page-error", text: "ReferenceError: foo is not defined" },
      ],
      [
        { tag: "img", selector: "img.avatar", visible: true, complete: true, naturalWidth: 0, width: 24, height: 24 },
        { tag: "svg", selector: "svg.icon", visible: true, width: 0, height: 0 },
      ],
      [
        { selector: "button.send", text: "composer.sendButton.label" },
        { selector: "span.file", text: "Edited webviews/src/App.tsx on example.com" },
      ],
    );
    expect(violations.map((v) => v.kind)).toEqual([
      "console-error",
      "page-error",
      "broken-media",
      "broken-media",
      "i18n-leak",
    ]);
    expect(findLeakedI18nKeys("settings.developer.apiTokens")).toEqual(["settings.developer.apiTokens"]);
    expect(findLeakedI18nKeys("Check src/App.tsx or docs.example.com")).toEqual([]);
  });

  test("builds scenario HTML with real repo annotations.css and valid probe init script", () => {
    for (const name of ALL_BUILTIN_SCENARIOS) {
      const clean = buildScenarioHtml(name, webviewsRoot, { injectBug: false });
      const buggy = buildScenarioHtml(name, webviewsRoot, { injectBug: true });
      expect(clean).toContain("<!doctype html>");
      expect(buggy).toContain("<!doctype html>");
    }
    const toolbarHtml = buildScenarioHtml("floating-toolbar-non-occlusion", webviewsRoot);
    expect(toolbarHtml).toContain("cv-annotation-toolbar-anchor");
    const initScript = buildBrowserInvariantInitScript();
    expect(initScript).toContain("__cmuxLayoutShifts");
    expect(initScript).toContain("__cmuxScrollFslEvents");
  });

  test("parses CLI options and respects Mac Playwright refusal", async () => {
    const parsed = parseCliArgs(["--json", "--concurrency", "2", "--scenarios", "scroll-120hz-zero-fsl"]);
    expect(parsed).toEqual({
      json: true,
      concurrency: 2,
      scenarios: ["scroll-120hz-zero-fsl"],
      injectBug: false,
      url: undefined,
      floatingSelector: undefined,
      scrollSelector: undefined,
    });
    expect(() => parseCliArgs(["--scenarios", "not-a-scenario"])).toThrow(/Unknown scenario/);

    const exitCode = await runUiInvariantsCli([], {}, "darwin");
    expect(exitCode).toBe(2);
  });
});
