// Every control in the composer's location strip, and every chip in its bottom row, rests in one ink:
// the shared --acpmux-chip-ink token (https://github.com/manaflow-ai/cmux/issues/72448: in a new Cloud
// chat's strip the Cloud options sliders drew bright white beside a gray "No folder" and "Cloud").
// The sliders are a picker button, which rested in the picker's primary text ink, and over art
// composerStates.css lifted every picker button's muted ink toward the text but not the location
// buttons beside it. Guards, on the shipped stylesheets:
//  - each rule that gives a strip control or a bottom-row chip its resting color reads the token, never
//    --agent-muted, --agent-text or a literal of its own;
//  - a glyph inside a strip control (or the Cloud options trigger) takes no color of its own: it inherits
//    its button's, at rest, under the pointer, open and disabled;
//  - the over-art lift covers the strip as one, with the picker buttons and the chips beside them, so the
//    token resolves to the same ink for all of them;
//  - hover, an open menu and keyboard focus draw the strip's controls in the text ink, and a disabled one
//    keeps the token.
// The browser lane (composer-strip-ink-browser.test.ts) measures the rendered row in light and dark.
import { describe, expect, test } from "bun:test";
import { readdirSync, readFileSync, statSync } from "node:fs";
import path from "node:path";

const acpmux = path.resolve(import.meta.dir, "../src/agent-session/acpmux");
const TOKEN = "var(--acpmux-chip-ink, var(--agent-muted))";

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
  for (let m = re.exec(text); m; m = re.exec(text))
    out.push({ selector: m[1]!.replace(/\s+/g, " ").trim(), body: m[2]! });
  return out;
}

/** A selector list split on its top-level commas (not the ones inside :is(), :not() or :where()). */
function parts(selector: string): string[] {
  const out: string[] = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < selector.length; i++) {
    const c = selector[i];
    if (c === "(") depth++;
    else if (c === ")") depth--;
    else if (c === "," && depth === 0) {
      out.push(selector.slice(start, i).trim());
      start = i + 1;
    }
  }
  out.push(selector.slice(start).trim());
  return out;
}

/** The last compound of a selector part: the element the rule styles (combinators inside :is() kept). */
function subject(part: string): string {
  let depth = 0;
  let start = 0;
  for (let i = 0; i < part.length; i++) {
    const c = part[i]!;
    if (c === "(") depth++;
    else if (c === ")") depth--;
    else if (depth === 0 && /[\s>+~]/.test(c)) start = i + 1;
  }
  return part.slice(start);
}

const declared = (body: string, prop: string) =>
  body
    .match(new RegExp(`(?:^|[;\\s])${prop}\\s*:\\s*([^;]+)`))?.[1]
    ?.replace(/\s+/g, " ")
    .trim();
const normal = (value: string) => value.replace(/\s+/g, "").replace(/,/g, ", ");

const all = shippedCSS(acpmux).flatMap((file) =>
  rules(readFileSync(file, "utf8")).map((rule) => ({ ...rule, file: path.relative(acpmux, file) })),
);

/** A state that changes a control's ink on purpose: hover, open, pressed, focus, a lit Plan, Full access. */
const STATE =
  /:(?:hover|focus|focus-visible|active|disabled)\b|aria-expanded|aria-pressed|data-popup-open|data-press-active|data-disabled|aria-disabled|data-gallery|data-state|data-mode|data-risk|data-full|\.acpmux-unrestricted\b/;
/** Menus and popovers the chips open are their own surfaces, not the chips. */
const POPUP = /acpmux-menu\b|ui-popup|-popover|-menu\b|acpmux-access-menu|ui-menu/;
/** An experiment arm or a look under comparison styles the chips its own way. */
const ARM = /data-footer-controls|data-composer-look|data-shell-look|data-top-strip-variant/;
/** New Tab's model chip is two-toned by design (newtab/screen.css: the name in the soft ink, the effort in the
    muted one); its button's own color is only the base its parts override. */
const TWO_TONE = /\.nt-screen\b.*\.acpmux-model\b/;

const CHIP =
  /(?:\.(?:acpmux-model|acpmux-effort|acpmux-access|acpmux-mode|acpmux-options)(?![\w-])[^,]*\.acpmux-picker-button|\.acpmux-plan(?![\w-])|\.acpmux-steer(?![\w-]))/;
const GLYPH = /(?:\.acpmux-icon|\.ui-ghost-icon|\.acpmux-cloud-options-icon|\.acpmux-cloud-options-lock|\bsvg)\b/;

describe("the composer's chips rest in one ink (cmux#72448)", () => {
  test("a strip control's resting color is the shared token", () => {
    const offenders: string[] = [];
    let found = 0;
    for (const rule of all) {
      const color = declared(rule.body, "color");
      if (!color) continue;
      for (const part of parts(rule.selector)) {
        if (!part.includes(".acpmux-composer-context") || STATE.test(part)) continue;
        if (!/\.(?:acpmux-location-button|acpmux-location-readonly|acpmux-picker-button)\b/.test(subject(part)))
          continue;
        found++;
        if (normal(color) !== TOKEN) offenders.push(`${rule.file}: ${part} { color: ${color} }`);
      }
    }
    expect(found).toBeGreaterThan(0);
    expect(offenders).toEqual([]);
  });

  test("a bottom-row chip's resting color is the shared token", () => {
    const offenders: string[] = [];
    const seen = new Set<string>();
    for (const rule of all) {
      const color = declared(rule.body, "color");
      if (!color) continue;
      for (const part of parts(rule.selector)) {
        if (!CHIP.test(part) || STATE.test(part) || POPUP.test(part) || ARM.test(part) || TWO_TONE.test(part)) continue;
        const box = subject(part);
        const kind = box.match(/\.(acpmux-picker-button|acpmux-plan|acpmux-steer)(?![\w-])/)?.[1];
        if (!kind) continue;
        seen.add(
          kind === "acpmux-picker-button"
            ? (part.match(/\.acpmux-(model|effort|access|mode|options)(?![\w-])/)?.[1] ?? kind)
            : kind,
        );
        if (normal(color) !== TOKEN && color !== "inherit" && color !== "var(--acpmux-chip-ink)")
          offenders.push(`${rule.file}: ${part} { color: ${color} }`);
      }
    }
    expect(offenders).toEqual([]);
    for (const chip of ["model", "effort", "access", "mode", "options", "acpmux-plan", "acpmux-steer"])
      expect(seen).toContain(chip);
  });

  test("a glyph inside a strip control or the Cloud options trigger inherits its button's ink", () => {
    const offenders: string[] = [];
    for (const rule of all) {
      const color = declared(rule.body, "color");
      if (!color || color === "inherit" || color === "currentColor" || color === "currentcolor") continue;
      for (const part of parts(rule.selector)) {
        const inside =
          part.match(
            /\.acpmux-composer-context\b.*\.(?:acpmux-location-button|acpmux-location-readonly|acpmux-picker-button)\b(.*)$/,
          )?.[1] ?? part.match(/\.acpmux-cloud-options-trigger\b(.*)$/)?.[1];
        if (inside !== undefined && GLYPH.test(inside)) offenders.push(`${rule.file}: ${part} { color: ${color} }`);
      }
    }
    expect(offenders).toEqual([]);
    const strip = all.find((rule) => /\.acpmux-composer-context\b.*\.acpmux-cloud-options-icon/.test(rule.selector));
    expect(strip && declared(strip.body, "color")).toBe("inherit");
    const trigger = all.find((rule) =>
      /\.acpmux-cloud-options-trigger\b.*\.acpmux-cloud-options-icon/.test(rule.selector),
    );
    expect(trigger && declared(trigger.body, "color")).toBe("inherit");
  });

  test("the over-art lift covers the strip as one, with the picker buttons and the chips beside them", () => {
    const lift = all.find(
      (rule) =>
        rule.selector.includes("[data-cmux-see-through]") &&
        rule.selector.includes(".acpmux-picker-button") &&
        declared(rule.body, "--acpmux-chip-ink") !== undefined,
    );
    expect(lift).toBeDefined();
    for (const control of [
      ".acpmux-picker-button",
      ".acpmux-access-trigger",
      ".acpmux-composer-context",
      ".acpmux-plan",
      ".acpmux-steer",
    ])
      expect(lift!.selector).toContain(control);
    expect(declared(lift!.body, "--acpmux-chip-ink")).toBe("var(--agent-muted)");
    // Nothing inside the strip re-lifts one control on its own: the strip's controls share the strip's ink.
    const relift = all.filter(
      (rule) =>
        /\.acpmux-composer-context\b.*\.(?:acpmux-location-button|acpmux-picker-button|acpmux-cloud-options)/.test(
          rule.selector,
        ) &&
        (declared(rule.body, "--agent-muted") !== undefined || declared(rule.body, "--acpmux-chip-ink") !== undefined),
    );
    expect(relift.map((rule) => `${rule.file}: ${rule.selector}`)).toEqual([]);
  });

  test("hover, an open menu and focus draw the strip in the text ink; disabled keeps the token", () => {
    const strip = all.filter((rule) => rule.selector.startsWith(".acpmux-composer-context"));
    const state = (pattern: RegExp) =>
      strip.filter((rule) => pattern.test(rule.selector) && declared(rule.body, "color") !== undefined);
    const hover = state(/:hover:not\(:disabled/);
    const open = state(/aria-expanded="true"\].*data-popup-open.*:focus-visible/);
    const disabled = state(/:is\(:disabled, \[data-disabled\]/);
    expect(hover.map((rule) => declared(rule.body, "color"))).toEqual(["var(--agent-text)"]);
    expect(open.map((rule) => declared(rule.body, "color"))).toEqual(["var(--agent-text)"]);
    expect(disabled.map((rule) => normal(declared(rule.body, "color")!))).toEqual([TOKEN]);
    for (const rule of [...hover, ...open, ...disabled]) {
      expect(rule.selector).toContain(".acpmux-location-button");
      expect(rule.selector).toContain(".acpmux-picker-button");
    }
  });
});
