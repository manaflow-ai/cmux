import { describe, expect, test } from "bun:test";
import { join } from "node:path";
import { checkBrowserLaneSource } from "../scripts/check-browser-test-lanes";
import { findFixedWaits } from "../scripts/check-fixed-waits";
import { checkFrameReadsSource } from "../scripts/check-frame-reads";
import { normalizeSelector, rawSelectors, type OwnedSelector } from "../scripts/check-pane-selectors";

const fakeTest = join(import.meta.dir, "fixture.test.ts");

describe("AST check pre-filter soundness", () => {
  test("check-fixed-waits preserves escaped identifiers and skips helper passes when none exist", () => {
    expect(findFixedWaits(fakeTest, "export const x = 1;")).toEqual([]);
    expect(findFixedWaits(fakeTest, "await page.waitForTimeout(50);")).toHaveLength(1);
    expect(findFixedWaits(fakeTest, String.raw`await page.waitFor\u0054imeout(50);`)).toHaveLength(1);
    expect(
      findFixedWaits(fakeTest, `async function wait() { await new Promise((r) => setTimeout(r, 10)); }\nawait wait();`),
    ).toHaveLength(2);
  });

  test("check-browser-test-lanes and check-frame-reads preserve escaped imports and rAF calls", () => {
    expect(checkBrowserLaneSource(fakeTest, `import { test } from "bun:test";`)).toEqual([]);
    expect(checkBrowserLaneSource(fakeTest, String.raw`import { chromium } from "\u0070laywright";`)).toHaveLength(1);
    expect(
      checkFrameReadsSource(fakeTest, `import { chromium } from "playwright";\nconst ok = async () => 1;`),
    ).toEqual([]);
    expect(
      checkFrameReadsSource(
        fakeTest,
        String.raw`import { chromium } from "playwright";
const f = () => new Promise((r) => \u0072equestAnimationFrame(r));`,
      ),
    ).toHaveLength(1);
  });

  test("check-pane-selectors preserves escaped selectors and unquoted attribute normalization", () => {
    const owned = new Map<string, OwnedSelector>([
      [
        normalizeSelector('[data-testid="pane-jump-latest"]'),
        { name: "JUMP_LATEST", module: "/src/selectors.ts", value: '[data-testid="pane-jump-latest"]' },
      ],
    ]);
    expect(rawSelectors(fakeTest, `const s = ".unrelated";`, owned)).toEqual([]);
    expect(rawSelectors(fakeTest, `const s = "[data-testid=pane-jump-latest]";`, owned)).toHaveLength(1);
    expect(
      rawSelectors(fakeTest, String.raw`const s = "[data-testid=\"pane-jump-\u006catest\"]";`, owned),
    ).toHaveLength(1);
    expect(rawSelectors(fakeTest, `const s = "[data-testid=pane-jump-latest]";`, new Map())).toEqual([]);
  });
});
