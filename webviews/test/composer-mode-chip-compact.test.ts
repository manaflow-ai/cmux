// The mode chip under the box is one compact chip, shield, label and chevron, spaced as the folder and
// This Mac chips are (cmux#68791; the person: "this is bad ui, why is there so much spacing between these
// things"). The label kept the room of its longest mode (data-widest, cmux#53226), so "Auto" sat centred
// in "Bypass permissions"' width, 60 px from its chevron. That reserve holds the model chip still in a row
// where the model follows the mode; under the box the mode takes the row's free space on its trailing side
// (margin-inline-end: auto) and the model is pinned to the end, so there the chip hugs its label. And New
// Tab's shield kept a -1 px end margin from an older column rule, so its gap read 4 px against the folder's 5.
// Two guards: the stylesheet drops the reserve only in the quiet row, and in the browser lane New Tab's mode
// chip, at "Auto", is as tight as the folder chip above it
// (composer-mode-chip-compact.browser.test.ts).
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

const acpmux = path.resolve(import.meta.dir, "../src/agent-session/acpmux");
const css = (file: string) => readFileSync(path.join(acpmux, file), "utf8").replace(/\/\*[\s\S]*?\*\//g, "");
const rule = (source: string, selector: string) => {
  const at = source.indexOf(`${selector} {`);
  expect(at, `${selector} has a rule`).toBeGreaterThanOrEqual(0);
  return source.slice(source.indexOf("{", at) + 1, source.indexOf("}", at));
};

describe("the mode chip under the box hugs its label", () => {
  test("the quiet row drops the longest mode's reserve; the bar keeps it", () => {
    const location = css("composerLocation.css");
    expect(
      rule(location, ".acpmux-composer-foot .acpmux-access-trigger .acpmux-mode-text[data-widest]::after"),
    ).toMatch(/content:\s*none/);
    // The mode still takes the row's free space after it, so the model stays put as the label changes.
    expect(rule(location, ".acpmux-composer-foot .acpmux-access")).toMatch(/margin-inline-end:\s*auto/);
    // Rows where the model follows the mode keep the reserve (cmux#53226).
    expect(
      rule(
        location,
        ":is(.acpmux-composer-bar, .nt-pickers) .acpmux-access-trigger .acpmux-mode-text[data-widest]::after",
      ),
    ).toMatch(/content:\s*attr\(data-widest\)/);
  });

  test("New Tab's shield sits flush in its chip, as the folder glyph does", () => {
    expect(
      rule(
        css("newtab/screen.css"),
        "html:root .nt-screen .nt-composer .nt-foot .acpmux-access-trigger > :first-child",
      ),
    ).toMatch(/margin-inline:\s*0\s*;/);
  });
});
