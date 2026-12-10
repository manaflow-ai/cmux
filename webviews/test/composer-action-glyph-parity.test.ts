// The composer's + draws as Stop and the mic beside it do: the same glyph size, line weight and ink at
// rest, in the chat's composer and on New Tab (cmux#68791; the person: "i still feel like the + sign is
// a little too big right now, it should match the microphone icon size right and should also be the same
// color as everything there? i feel like its a little bit of a brighter white than the other stuff
// around it"). Before, + drew the shield's 18 px box (16.3 px on New Tab) at a 1.25 line, where Stop and
// the mic draw 16 px at 1.5; and + is a picker button, so the lift over art (composerStates.css) and New
// Tab's chip ink gave it a brighter ink than the mic's. Two guards:
//  - every shipped rule that sizes or weights +'s glyph takes the action glyph tokens
//    (--acpmux-composer-trail-glyph, --acpmux-composer-trail-stroke), and +'s ink at rest is the
//    action ink (--acpmux-composer-action-ink), never a number, another box or the chips' ink;
//  - in the browser lane (composer-action-glyph-parity.browser.test.ts), the chat's running composer and
//    New Tab measure +, Stop and the mic.
import { describe, expect, test } from "bun:test";
import { readdirSync, readFileSync, statSync } from "node:fs";
import path from "node:path";

const acpmux = path.resolve(import.meta.dir, "../src/agent-session/acpmux");

function shippedCSS(dir: string): string[] {
  const out: string[] = [];
  for (const name of readdirSync(dir)) {
    const full = path.join(dir, name);
    if (statSync(full).isDirectory()) out.push(...shippedCSS(full));
    else if (name.endsWith(".css") && !name.includes(".gallery.")) out.push(full);
  }
  return out;
}

/** Each rule of a stylesheet as its selector and body, comments gone, @-rule preludes dropped. */
function rules(source: string): { selector: string; body: string }[] {
  const text = source.replace(/\/\*[\s\S]*?\*\//g, "");
  const out: { selector: string; body: string }[] = [];
  const re = /([^{}]+)\{([^{}]*)\}/g;
  for (let m = re.exec(text); m; m = re.exec(text)) out.push({ selector: m[1]!.trim(), body: m[2]! });
  return out;
}

const declared = (body: string, prop: string) =>
  body.match(new RegExp(`(?:^|[;\\s])${prop}\\s*:\\s*([^;]+)`))?.[1]?.trim();

/** A selector part that styles the composer's + button (not its menu), and whether it reaches its glyph. */
function plusPart(part: string): "glyph" | "button" | undefined {
  if (!/\.(?:acpmux-composer-plus|nt-split-plus)\b/.test(part) || /acpmux-menu|ui-popup/.test(part)) return undefined;
  if (/(?:\bsvg\b|\.acpmux-icon\b)/.test(part.slice(part.search(/acpmux-composer-plus|nt-split-plus/)))) return "glyph";
  if (/\.acpmux-picker-button\b/.test(part) && !/:(?:hover|focus|active)|aria-expanded|data-popup-open/.test(part))
    return "button";
  return undefined;
}

describe("composer + takes the action glyph tokens", () => {
  const all = shippedCSS(acpmux).flatMap((file) =>
    rules(readFileSync(file, "utf8")).map((rule) => ({ ...rule, file: path.relative(acpmux, file) })),
  );

  test("no rule draws +'s glyph at another size or line weight", () => {
    const off: string[] = [];
    let shared = 0;
    for (const { file, selector, body } of all) {
      // New Tab's icon column arms draw their own tile around each leading glyph: an experiment's arms.
      if (/data-icon-column/.test(selector)) continue;
      if (!selector.split(",").some((part) => plusPart(part) === "glyph")) continue;
      const where = `${file}: ${selector.replace(/\s+/g, " ").slice(0, 140)}`;
      for (const [prop, token] of [
        ["width", "--acpmux-composer-trail-glyph"],
        ["height", "--acpmux-composer-trail-glyph"],
        ["stroke-width", "--acpmux-composer-trail-stroke"],
      ] as const) {
        const value = declared(body, prop);
        if (value !== undefined && value !== `var(${token})`) off.push(`${where} sets ${prop}: ${value}`);
      }
      // A rule that shares its body with the mic's glyph is the shared one.
      if (/acpmux-mic/.test(selector) && declared(body, "stroke-width") === "var(--acpmux-composer-trail-stroke)")
        shared++;
    }
    expect(off).toEqual([]);
    expect(shared, "+ shares the mic's and Send's glyph rule").toBeGreaterThanOrEqual(1);
  });

  test("+ rests in the action ink the mic reads, never the chips' or a lifted ink", () => {
    const off: string[] = [];
    for (const { file, selector, body } of all) {
      if (/data-icon-column/.test(selector)) continue;
      if (!selector.split(",").some((part) => plusPart(part) === "button")) continue;
      const color = declared(body, "color");
      // Only the base look: the codex look and the footer-controls experiments draw their own round control.
      if (/data-composer-look="codex"|data-footer-controls/.test(selector)) continue;
      if (color !== undefined && !["var(--agent-muted)", "var(--acpmux-composer-action-ink)"].includes(color))
        off.push(`${file}: ${selector.replace(/\s+/g, " ").slice(0, 140)} sets color: ${color}`);
    }
    expect(off).toEqual([]);
    // The token resolves on +'s wrapper, inside the box's glass and outside the button's lift, and the
    // button takes it back as its muted ink.
    const location = all.filter((rule) => rule.file === "composerLocation.css");
    const wrapper = location.find(
      (rule) => /\.acpmux-composer-plus\s*$/.test(rule.selector) && /--acpmux-composer-action-ink\s*:/.test(rule.body),
    );
    expect(wrapper && declared(wrapper.body, "--acpmux-composer-action-ink")).toBe("var(--agent-muted)");
    const button = location.find(
      (rule) =>
        /\.acpmux-composer-plus \.acpmux-picker-button/.test(rule.selector) && /--agent-muted\s*:/.test(rule.body),
    );
    expect(button && declared(button.body, "--agent-muted")).toBe("var(--acpmux-composer-action-ink)");
  });
});
