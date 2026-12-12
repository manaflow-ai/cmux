// The mode chip under the box is one compact chip, shield, label and chevron, spaced as the folder and
// This Mac chips are (cmux#68791; the person: "this is bad ui, why is there so much spacing between these
// things"). The label held the room of its longest mode inside it (data-widest ::after), so "Auto" sat
// in "Bypass permissions"' width, 60 px from its chevron; cmux#68790 moved that room out of the row
// (.acpmux-mode-room). And New Tab's shield kept a -1 px end margin from an older column rule, so its gap
// read 4 px against the folder's 5. Two guards: no stylesheet gives the label its longest mode's room
// again, and New Tab's shield sits flush; in the browser lane New Tab's mode chip, at "Auto", is spaced as
// the folder chip above it (composer-mode-chip-compact.browser.test.ts).
import { describe, expect, test } from "bun:test";
import { readdirSync, readFileSync, statSync } from "node:fs";
import path from "node:path";

const acpmux = path.resolve(import.meta.dir, "../src/agent-session/acpmux");
const strip = (source: string) => source.replace(/\/\*[\s\S]*?\*\//g, "");
const css = (file: string) => strip(readFileSync(path.join(acpmux, file), "utf8"));

function shippedCSS(dir: string): string[] {
  const out: string[] = [];
  for (const name of readdirSync(dir)) {
    const full = path.join(dir, name);
    if (statSync(full).isDirectory()) out.push(...shippedCSS(full));
    else if (name.endsWith(".css") && !name.includes(".gallery.")) out.push(full);
  }
  return out;
}

describe("the mode chip hugs its label", () => {
  test("no rule draws the longest mode inside the label", () => {
    const off: string[] = [];
    for (const file of shippedCSS(acpmux)) {
      const re = /([^{}]+)\{([^{}]*)\}/g;
      const text = strip(readFileSync(file, "utf8"));
      for (let m = re.exec(text); m; m = re.exec(text)) {
        const [selector, body] = [m[1]!.trim(), m[2]!];
        if (/\.acpmux-mode-text\b[^,{]*::?(?:after|before)/.test(selector) && /content\s*:\s*attr\(/.test(body))
          off.push(`${path.relative(acpmux, file)}: ${selector.replace(/\s+/g, " ").slice(0, 140)}`);
      }
    }
    expect(off).toEqual([]);
    // The longest name's room is measured out of the row, never drawn as a gap in the chip.
    const room = css("composerLocation.css").match(/\.acpmux-mode-room\s*\{([^}]*)\}/)?.[1] ?? "";
    expect(room).toMatch(/position:\s*absolute/);
  });

  test("New Tab's shield sits flush in its chip, as the folder glyph does", () => {
    const selector = "html:root .nt-screen .nt-composer .nt-foot .acpmux-access-trigger > :first-child {";
    const screen = css("newtab/screen.css");
    const at = screen.indexOf(selector);
    expect(at, "the shield's rule").toBeGreaterThanOrEqual(0);
    expect(screen.slice(at, screen.indexOf("}", at))).toMatch(/margin-inline:\s*0\s*;/);
  });
});
