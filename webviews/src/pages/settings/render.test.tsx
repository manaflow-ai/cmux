// Render rule (lane 20 one web theme): html paints only --cmux-surface-background (the native
// bootstrap's !important rule; the page's own html rule matches it and never beats it), body and
// every container stay transparent, and only controls and interaction states use the theme's
// --input-bg / --accent-soft.
import { afterAll, expect, test } from "bun:test";
import { installDom, stylesheet } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage } = await import("./testing");

const transparent = new Set(["transparent", "rgba(0, 0, 0, 0)"]);
const surface = "var(--cmux-surface-background, transparent)";
// The bootstrap rule native injects at document start (WebTheme.bootstrapScript).
const bootstrapRule =
  "html{background:var(--cmux-surface-background) !important}body{background:transparent !important}";
// --accent marks an on control (a switch, a default button), never a surface (layout.css).
const allowedFills = new Set([
  "transparent",
  "none",
  "var(--accent-soft)",
  "var(--input-bg)",
  "var(--accent)",
  "var(--row-focus)",
  // A floating bar over the content (Appearance's Undo, Redo and Reset) is a popup surface.
  "var(--surface-popup)",
  // The design system's names for the same roles (shared/desktop.css), which --accent, --input-bg and
  // --accent-soft now resolve through: the theme accent marks an on state or a preview's accent glyph
  // (the Sidebar row layout editor, #52536); the focus colour is the drag caret, an interaction state;
  // the opaque surface is a chip or preview drawn on a row's fill (row layout chips #52536, API token
  // chips #56806). The containers check below still keeps every container transparent.
  "var(--cmux-accent, var(--ds-color-accent))",
  "var(--ds-color-focus)",
  "var(--ds-color-surface)",
  // A connection's monogram tile is its identity mark, a swatch (Connections, #56238).
  "color-mix(in srgb, var(--muted-text) 18%, transparent)",
]);
const containerTags = new Set([
  "HTML",
  "BODY",
  "DIV",
  "MAIN",
  "ASIDE",
  "NAV",
  "SECTION",
  "HEADER",
  "UL",
  "LI",
  "SPAN",
  "H1",
  "H2",
  "H3",
  "P",
  "LABEL",
  "OUTPUT",
  "FIELDSET",
]);

// Selection is interactive feedback: a checked segment may take --accent-soft. A swatch is the color
// it names (the theme studio's accent choices, a Customization Library entry's colors): Appearance
// draws them since Personalization folded into it; the theme tokens are swatches of the theme colors.
const swatches = ".accent-swatch, .swatch, .library-swatch, .theme-token";
const selectionStates = `[data-swatch], [data-checked], [aria-current], [aria-pressed='true'], .section-link[aria-current] > .section-link-content, ${swatches}`;

function declarations(css: string): Array<{ selector: string; property: string; value: string }> {
  const out: Array<{ selector: string; property: string; value: string }> = [];
  for (const [, selector, body] of css.replace(/\/\*[\s\S]*?\*\//g, "").matchAll(/([^{}]+)\{([^{}]*)\}/g)) {
    for (const declaration of body!.split(";")) {
      const [property, ...value] = declaration.split(":");
      if (property?.trim() && value.length)
        out.push({ selector: selector!.trim(), property: property.trim(), value: value.join(":").trim() });
    }
  }
  return out;
}

const selectors = (item: { selector: string }) => item.selector.split(",").map((part) => part.trim());

test("the stylesheet paints html only with the one web theme background and keeps body transparent", () => {
  const fills = declarations(stylesheet).filter((item) => item.property === "background");
  expect(fills.filter((item) => selectors(item).includes("html")).map((item) => item.value)).toEqual([surface]);
  expect(fills.filter((item) => selectors(item).includes("body")).map((item) => item.value)).toEqual(["transparent"]);
});

test("no rule declares a background other than transparent or the two interaction tokens", () => {
  const fills = declarations(stylesheet).filter((item) => /^background(-color|-image)?$/.test(item.property));
  expect(fills.length).toBeGreaterThan(0);
  const htmlSurface = (item: { selector: string; value: string }) =>
    item.value === surface && selectors(item).every((part) => part === "html");
  // A progress bar's filled part is its value, not a surface (Settings > Updates' download bar, #33176).
  const progressValue = (item: { selector: string; value: string }) =>
    item.value === "var(--text)" &&
    selectors(item).every((part) => /::-(?:webkit-progress-value|moz-progress-bar)$/.test(part));
  // A picture of something else draws that thing's own colors, not a page surface: the row-layout
  // editor's miniature sidebar row and its marks (f61ac682, 2026-11-24), a connection's monogram
  // avatar (a6ea41ff) and a developer token's scope chip (b619541a). Named here one by one so a new
  // surface still fails.
  const pictures = new Set([
    ".tokens-chip",
    ".connections-monogram",
    ".row-layout-tabs .ui-tabs-trigger[data-customized]::after",
    ".row-layout-preview",
    ".row-layout-preview-icon",
    ".row-layout-preview-working",
    ".row-layout-preview-progress",
    ".row-layout-chip",
    ".row-layout-caret",
    '.row-layout-slot[aria-pressed="true"] .row-layout-slot-check',
  ]);
  const picture = (item: { selector: string }) => selectors(item).every((part) => pictures.has(part));
  // See-through windows back interactive tiles and glass controls with the shared underlay tokens.
  const seeThroughBacking = (item: { selector: string; value: string }) =>
    selectors(item).every((part) =>
      part.startsWith(":where(:root[data-cmux-see-through]:not([data-reduce-transparency]))"),
    ) &&
    (item.value === "var(--ui-picture-backing)" || item.value.includes("var(--ui-input-glass-underlay)"));
  expect(
    fills.filter(
      (item) =>
        !allowedFills.has(item.value) &&
        !htmlSurface(item) &&
        !progressValue(item) &&
        !picture(item) &&
        !seeThroughBacking(item),
    ),
  ).toEqual([]);
  // Containers never take a token fill; only controls and interaction states do.
  const containers =
    /^(body|#root|\.settings|\.sidebar|\.content|\.section|\.group|\.rows|\.row|\.row-main|\.result-section|\.domain-panel|\.notice|\.banner)$/;
  expect(
    fills.filter((item) => item.value !== "transparent" && selectors(item).some((part) => containers.test(part))),
  ).toEqual([]);
});

// Real host-theme propagation is exercised in settings-controls-browser.test.ts.

test("the rendered page: html carries only the surface background, body and containers none", async () => {
  // Probe: the computed-style check sees stylesheet fills, so a pass below is meaningful.
  const probe = document.createElement("style");
  probe.textContent = ".probe-fill { background-color: rgb(1, 2, 3); }";
  document.head.append(probe);
  const probeElement = document.createElement("div");
  probeElement.className = "probe-fill";
  document.body.append(probeElement);
  expect(getComputedStyle(probeElement).backgroundColor).toBe("rgb(1, 2, 3)");
  probeElement.remove();
  probe.remove();

  const bootstrap = document.createElement("style");
  bootstrap.id = "cmux-theme";
  bootstrap.textContent = bootstrapRule;
  document.head.append(bootstrap);
  document.documentElement.style.setProperty("--cmux-surface-background", "rgb(10, 20, 30)");
  const page = await renderPage({ path: "/settings/appearance" });
  try {
    // jsdom drops declarations whose value is a var(), so html reads as transparent there; the
    // stylesheet test above pins the html rule itself. What matters here: nothing else paints.
    const html = getComputedStyle(document.documentElement).backgroundColor;
    expect(["rgb(10, 20, 30)", "var(--cmux-surface-background)", ...transparent]).toContain(html);
    expect(transparent.has(getComputedStyle(document.body).backgroundColor)).toBe(true);
    const painted = [...document.body.querySelectorAll<HTMLElement>("*")]
      .filter((element) => containerTags.has(element.tagName) && !element.matches(selectionStates))
      .filter((element) => {
        const color = getComputedStyle(element).backgroundColor;
        return color !== "" && !transparent.has(color);
      })
      .map((element) => `${element.tagName}.${element.className}`);
    expect(painted).toEqual([]);
    const inline = [...document.body.querySelectorAll<HTMLElement>("[style]")]
      .filter((element) => !element.matches(swatches))
      .filter((element) => /background/i.test(element.getAttribute("style") ?? ""))
      .map((element) => element.tagName);
    expect(inline).toEqual([]);
  } finally {
    page.unmount();
    bootstrap.remove();
    document.documentElement.style.removeProperty("--cmux-surface-background");
  }
});

// The no-blue rule: the system accent never reaches the page. On controls follow appearance.accent
// through --cmux-accent, which the host sends as the text color by default (app-theme.test.ts),
// and fall back to the text color; links and the current section stay the text color.
test("on controls follow appearance.accent with a neutral fallback; links and the current section stay neutral", () => {
  const root = new Map<string, string>();
  for (const { selector, property, value } of declarations(stylesheet))
    if (selector === ":root") root.set(property, value);
  for (const name of ["--accent", "--accent-text"]) {
    expect(root.get(name)).toBeDefined();
    expect(root.get(name)).not.toContain("--cmux-app-accent");
  }
  expect(root.get("--accent")).toBe("var(--cmux-accent, var(--text))");
  expect(root.get("--accent-text")).not.toContain("accent");
});

// A status dot (Connected, Signed in, a paired device) is the shared status color of its theme:
// --success, --warning and --danger name the design tokens (--ds-color-*, light and dark in
// pages/shared/desktop.css), and no rule reads them with a fallback, so a missing role shows as a
// missing role in review instead of quietly painting the dot the text color.
test("status colors are the shared design tokens, with no fallback to the text color", () => {
  const root = new Map<string, string>();
  for (const { selector, property, value } of declarations(stylesheet))
    if (selector === ":root") root.set(property, value);
  expect(root.get("--success")).toBe("var(--ds-color-success)");
  expect(root.get("--warning")).toBe("var(--ds-color-attention)");
  expect(root.get("--danger")).toBe("var(--ds-color-danger)");
  const fallbacks = declarations(stylesheet)
    .filter((item) => /var\(--(success|warning|danger)\s*,/.test(item.value))
    .map((item) => `${item.selector} { ${item.property}: ${item.value} }`);
  expect(fallbacks).toEqual([]);
});
