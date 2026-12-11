import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const css = readFileSync(join(import.meta.dir, "conversation.css"), "utf8");
const agentRowCss = readFileSync(join(import.meta.dir, "AgentMessageRow.css"), "utf8");
const gallery = readFileSync(join(import.meta.dir, "transcript.gallery.ts"), "utf8");
const desktopCss = readFileSync(join(import.meta.dir, "../../../pages/shared/desktop.css"), "utf8");
const noticeCss = readFileSync(join(import.meta.dir, "../../../ui/notice.css"), "utf8");

test("selected message surfaces are borderless while the prompt keeps stronger glass", () => {
  expect(css).toContain("--glass-tint: color-mix(in srgb, var(--cv-fg) 10%, transparent);");
  expect(css).toContain("--glass-edge: transparent;");
  // Another agent's message is one inline line on base (#27312): no card to restyle.
  expect(css).not.toContain(".cv-received__body {");
  expect(agentRowCss).toContain(".cv-agentmsg__card {");
  expect(agentRowCss).toContain("background: none;");
  expect(agentRowCss).toContain("box-shadow: none;");
});

test("gallery keeps the bordered before arm and two borderless alternatives", () => {
  expect(gallery).toContain('"message-surfaces-bordered"');
  expect(gallery).toContain('"message-surfaces-soft"');
  expect(gallery).toContain('"message-surfaces-borderless"');
  expect(css).toContain(':root[data-message-surfaces="bordered"]');
  expect(agentRowCss).toContain(':root[data-message-surfaces="soft"]');
});

test("transient surfaces share the generated role aliases", () => {
  for (const token of [
    "--role-toast-radius",
    "--transient-surface-veil",
    "--transient-surface-shadow",
    "--transient-surface-gap",
  ]) {
    expect(desktopCss).toContain(token);
  }
  expect(noticeCss).toContain("border-radius: var(--role-toast-radius);");
  // The turn error card is a transcript card, not transient glass (design/chat-surfaces.md): only its
  // actions take the transient roles.
  expect(css).not.toContain(".ui-transient-error");
  expect(css).toContain("border-radius: var(--grid-cards-radius);");
  expect(css).toContain("background: var(--transient-action-fill);");
});

/** Each rule's selector (comments stripped) and body, for a stylesheet's innermost rules. */
const rules = (sheet: string) =>
  [...sheet.replace(/\/\*[\s\S]*?\*\//g, "").matchAll(/([^{}]+)\{([^{}]*)\}/g)].map(([, selector, body]) => ({
    selector: selector!.trim().replace(/\s+/g, " "),
    body: body!,
  }));
const declared = (body: string, prop: string) =>
  [...body.matchAll(new RegExp(`(?:^|;|\\s)${prop}:\\s*([^;]+);`, "g"))].map(([, value]) => value!.trim());

test("transcript message text stays selectable while its row controls stay protected", () => {
  for (const selector of [".cv-agentmsg__words", ".cv-agentmsg__preview", ".cv-msgline__preview"]) {
    const matching = rules(agentRowCss).filter(({ selector: actual }) => actual === selector);
    expect(matching, selector).toHaveLength(1);
    expect(declared(matching[0]!.body, "user-select"), selector).toEqual(["text"]);
    expect(declared(matching[0]!.body, "-webkit-user-select"), selector).toEqual(["text"]);
  }
  const line = rules(agentRowCss).find(({ selector }) => selector === ".cv-agentmsg__line");
  expect(line).toBeDefined();
  expect(declared(line!.body, "user-select")).toEqual(["none"]);
});

test("the user bubble's rim is off in Plain, Lens and Spectrum glass", () => {
  const glass = rules(readFileSync(join(import.meta.dir, "../../../ui/glass/glass.css"), "utf8"));
  // Every mode's rim shadow is built only from these terms, and each but the edge scales with
  // --glass-rim, so --glass-rim 0 plus a clear edge on the bubble clears it in every mode.
  const scaled = ["--glass-specular", "--glass-shade", "--glass-fringe-red", "--glass-fringe-cyan", "--glass-edge-top"];
  const modes = {
    lens: glass.filter(({ selector }) => selector === ":root, .ui-glass"),
    plain: glass.filter(({ selector }) =>
      selector.startsWith(':root:not([data-glass="lens"], [data-glass="spectrum"])'),
    ),
    spectrum: glass.filter(({ selector }) => selector.startsWith(':root[data-glass="spectrum"]')),
  };
  for (const [mode, modeRules] of Object.entries(modes)) {
    expect(modeRules.length, mode).toBeGreaterThan(0);
    for (const { body } of modeRules) {
      for (const shadow of declared(body, "--glass-rim-shadow"))
        for (const [, term] of shadow.matchAll(/var\((--glass-[\w-]+)\)/g))
          expect([...scaled, "--glass-edge"], `${mode} rim term ${term}`).toContain(term);
      for (const term of scaled)
        for (const value of declared(body, term))
          if (value !== "transparent") expect(value, `${mode} ${term}`).toContain("var(--glass-rim)");
    }
  }
  const bubble = rules(css).filter(({ selector }) => /(^|\s)\.cv-user__bubble$/.test(selector));
  // The plain prompt look (#46848, data-transcript-user="plain") draws no glass at all: it is its own
  // surface, checked below, not a second copy of the glass bubble's rim.
  const plain = bubble.filter(({ selector }) => selector.includes('[data-transcript-user="plain"]'));
  const selected = bubble.filter(
    ({ selector }) => !selector.includes("data-message-surfaces") && !plain.some((rule) => rule.selector === selector),
  );
  expect(plain.flatMap(({ body }) => declared(body, "--glass-rim"))).toEqual(["0"]);
  expect(plain.flatMap(({ body }) => declared(body, "--glass-edge"))).toEqual(["transparent"]);
  expect(selected.flatMap(({ body }) => declared(body, "--glass-rim"))).toEqual(["0"]);
  // Clear unless a look names a hairline (--cv-user-bubble-edge, style-tokens.json): the default
  // stays transparent, and a look's edge is the only rim the bubble can get.
  expect(selected.flatMap(({ body }) => declared(body, "--glass-edge"))).toEqual([
    "var(--cv-user-bubble-edge, transparent)",
  ]);
  // The bubble never sets a rim shadow or a rim term of its own past the zeroed vars.
  for (const prop of ["--glass-rim-shadow", ...scaled])
    expect(
      bubble.flatMap(({ body }) => declared(body, prop)),
      prop,
    ).toEqual([]);
  // Only the bordered gallery arm brings the page's rim back.
  const bordered = bubble.filter(({ selector }) => selector.includes('[data-message-surfaces="bordered"]'));
  expect(bordered.flatMap(({ body }) => declared(body, "--glass-rim"))).toEqual(["inherit"]);
});
