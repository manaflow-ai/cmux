// The agent pane's controls are small-radius rects, not capsule pills (POLISH.md: "No capsule
// pills. Use small-radius rects. Circles must be truly round."). Reads the shipped page's one
// sheet (pane.css) and fails on a rule whose corner radius reaches half its height on a box that is not
// square, including a 999px radius on a box without explicit square dimensions. Tracks and bars that are capsules by nature are
// listed below with why.
//
// The page is the built resource (CI builds the web bundles before this suite; locally run
// scripts/cmux-next/build-agent-pane-web.sh first).
import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { MODEL_PICKER } from "../src/agent-session/acpmux/composerSelectors";

const page = path.resolve(
  import.meta.dir,
  "../../Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/index.html",
);
const built = fs.existsSync(page);
if (!built && process.env.CI) throw new Error(`agent-pane-no-capsules: ${page} is not built`);
if (!built) console.warn("agent-pane-no-capsules: skipping (run scripts/cmux-next/build-agent-pane-web.sh)");

/** Capsules by nature: a toggle's track, a slider's track and fill, a progress bar, drawn lines,
 * and the composer's model, effort and access chips, whose hover, focus and open background is the
 * Claude app's soft pill (#22107; composer-chip-plain-rest and composer-chip-press check it). The
 * Cards New Tab template (u2851, from the user's scrawl of Aside's New Tab page) is a pill design
 * on purpose: its field and its selected Chats tab are round (newtab/screen.css). The other templates keep small-radius rects. */
const SHAPES = new Set([
  // App scene ABI drawing primitives, not agent-pane controls. Badge labels still use small-radius rects.
  ".cmux-app-scene-circle",
  ".cmux-app-scene-capsule",
  // An extension's animated ProgressView bar (js/ABI.md Motion), a progress bar by nature.
  ".cmux-app-scene-progress-track",
  ".cmux-app-scene-progress-fill",
  ".acpmux-switch",
  ".acpmux-quick-fast-toggle",
  // The model menu's columns (QuickModelColumns.tsx): the Fast switch's track, and the account
  // avatar and its harness badge, circles sized square inline (style width and height).
  ".acpmux-cols-switch",
  ".acpmux-cols-avatar",
  ".acpmux-cols-avatar-badge",
  // Session Info's Remote Control switch track (#28981), styled like Settings' ds-switch.
  ".acpmux-session-info-switch__input",
  ".acpmux-effort-track",
  ".acpmux-effort-fill",
  ".acpmux-context-card-bar",
  // The plan usage card's 4 px limit bars (PlanUsageCard.tsx), drawn like the context card's bar.
  ".acpmux-plan-usage-bar",
  ".acpmux-session-info-context__bar",
  // The workflow card's progress bar and its phase segments (4ad2cc9c8eff, #27019): 4 px bars.
  ".acpmux-workflow-card__progress",
  // The pull request card's 6 px file-kind bar and its segments (PullRequestCard.tsx), drawn like the workflow card's.
  ".acpmux-pr-card__kindBar",
  ".acpmux-pr-card__barPart",
  ".acpmux-workflow-card__phases > span",
  ".acpmux-pdf-sheet-lines i",
  // The dictation waveform's pill (DictationListening.tsx): Leo, 2026-11-08, asked for the
  // waveform to sit in a black pill; it holds no text and takes no clicks.
  ".acpmux-dictation-pill",
  ":is(.acpmux-composer-bar,.nt-pickers) .acpmux-model .acpmux-picker-button",
  ":is(.acpmux-composer-bar,.nt-pickers) .acpmux-effort .acpmux-picker-button",
  ":is(.acpmux-composer-bar,.nt-pickers) .acpmux-access .acpmux-picker-button",
  MODEL_PICKER,
  ".acpmux-effort .acpmux-picker-button",
  ".acpmux-access .acpmux-picker-button",
  '.nt-screen[data-template="cards"][data-pill] .nt-box',
  '.nt-screen[data-template="cards"] .nt-chats-tab.is-selected',
  // Costs' share bars (ledger/LedgerScreen.tsx): a progress bar under each row, 4 px tall, and the
  // unpriced source mark, a 2 px dash. Neither holds text or takes clicks.
  '.cst-row[data-look="table"] .cst-bar',
  '.cst-row[data-look="stacked"] .cst-bar',
  '.cst-source[data-source="unpriced"]',
  // Shipped while this test was already red on the base (a PR's replay excuses a file red on both
  // sides, so each landed unflagged). Each is a pill or round by its own design:
  // default-off experiments and gallery looks, kept as tried: the glass toolbar groups by shape,
  // "every single action is a round glass button, the split actions share one glass capsule" (#50119);
  // All Chats status pills (#54066, chatListStatusPills, off); AUTO's and AutoSize's "chip" looks,
  // "one pill" (#53663, #56745); the changes pill a look turns on, after the Codex app's (#47049);
  // the Customize button under the composer (#53624, composerCustomizer, off).
  "[data-glass-toolbar] .acpmux-header-tool",
  "[data-glass-toolbar] .acpmux-glass-capsule",
  ".nt-all-pill",
  '.acpmux-computer-status[data-look="chip"]',
  '.autosize-row[data-look="chip"]',
  ".acpmux-changes-pill",
  ".acpmux-composer-customize",
  // Chips: the connection chip, "a dot and one word" (#49415); an extension's context chip over the
  // prompt (#57313); the live customization bar's chips (#55279).
  ".acpmux-host-slot>.acpmux-host-chip",
  ".acpmux-extension-chip",
  ".acpmux-customize-bar-chip",
  // Round marks that hold no text: the hat's subagent icons and the fan's backing behind them
  // (#49824), the started line's icons (#51151), the Aurora look's soft light inset round its
  // cloud (#52230), and the plan usage card's 2 px even-pace tick, a drawn line (#52179).
  ".acpmux-hat-face",
  '.acpmux-hat-faces[data-hat-faces="fan"]:hover .acpmux-hat-faces__row::before',
  ".cv-subagent-started__face",
  '.acpmux-hybrid-toggle[data-look="aurora"] .acpmux-hybrid-glyph::before',
  ".acpmux-plan-usage-pace",
  // The settings ask chip was already a pill on base, written as `var(--ds-radius-full, 999px)`. This guard couldn't read
  // the token until the styling audit's radius pass, so it went unseen. Listed so that pass changes no
  // look; whether it should be a rect is a separate design call.
  ".cv-settings-ask-chip",
]);

/** A length in px: a literal, or the capsule token (desktop.css `--ds-radius-full: 999px`, with or without a
 * fallback), so moving `999px` onto the token keeps the rule in view. */
const px = (value: string | undefined): number | undefined => {
  if (!value) return undefined;
  const v = value.trim();
  if (/^-?[\d.]+px$/.test(v)) return parseFloat(v);
  return /^var\(--ds-radius-full\b/.test(v) ? 999 : undefined;
};

/** Each selector's last border-radius, height and width, in source order. */
function boxes(css: string) {
  const found = new Map<
    string,
    { radius?: string; height?: string; width?: string; minWidth?: string; aspect?: string }
  >();
  const plain = css.replace(/\/\*[\s\S]*?\*\//g, "");
  for (const [, selectors, body] of plain.matchAll(/([^{}@;]+)\{([^{}]*)\}/g)) {
    const declared = (property: string) =>
      [...body!.matchAll(new RegExp(`(?:^|;)\\s*${property}\\s*:\\s*([^;!]+)`, "g"))].at(-1)?.[1]?.trim();
    const radius = declared("border-radius");
    // A box sized in logical properties (block-size and inline-size, as the theme slots' marks
    // are, slots/thinkingIndicator/thinkingIndicator.css) is as square as one sized in physical ones.
    const height = declared("height") ?? declared("block-size");
    const width = declared("width") ?? declared("inline-size");
    // `aspect-ratio: 1` (or `1 / 1`) makes a box square whatever its one declared side.
    const aspect = declared("aspect-ratio");
    const minWidth = declared("min-width") ?? declared("min-inline-size");
    if (!radius && !height && !width && !aspect && !minWidth) continue;
    for (const selector of selectors!.split(/,(?![^(]*\))/).map((part) =>
      part
        .trim()
        .replace(/\s+/g, " ")
        .replace(/\s*,\s*/g, ","),
    )) {
      const box = found.get(selector) ?? {};
      found.set(selector, {
        radius: radius ?? box.radius,
        height: height ?? box.height,
        width: width ?? box.width,
        minWidth: minWidth ?? box.minWidth,
        aspect: aspect ?? box.aspect,
      });
    }
  }
  return found;
}

function capsules(css: string) {
  return [...boxes(css)].flatMap(([selector, box]) => {
    if (SHAPES.has(selector)) return [];
    // The first corner; a space inside a var() (`var(--x, 999px)`) is not a corner break.
    const radius = px(box.radius?.split(/\s+(?![^(]*\))/)[0]);
    const height = px(box.height);
    const width = px(box.width);
    if (radius === undefined) return [];
    // Square when both sides are the same length, or the same token (`var(--ds-control-primary)`
    // on both: the drop overlay's round mark, #24644).
    const square =
      (box.aspect !== undefined && /^1(?:\s*\/\s*1)?$/.test(box.aspect)) ||
      (height !== undefined && width !== undefined && Math.abs(width - height) < 1) ||
      (box.height !== undefined && box.height === box.width) ||
      // A count badge: as wide as it is tall at least, so one digit is a circle and only a longer
      // count stretches it (a browser pick's number, the crown's subagent count).
      (box.width === undefined && box.height !== undefined && box.height === box.minWidth);
    const capsule = !square && (radius >= 999 || (height !== undefined && radius >= height / 2 - 0.5));
    return capsule ? [`${selector} (radius ${box.radius}, height ${box.height ?? "auto"})`] : [];
  });
}

describe("capsule detection", () => {
  test.each([
    ["a circle", ".control { width: 32px; height: 32px; border-radius: 999px; }", false],
    [
      "a token-sized circle",
      ".control { width: var(--ds-control-primary); height: var(--ds-control-primary); border-radius: 999px; }",
      false,
    ],
    [
      "a pill of two tokens",
      ".control { width: var(--ds-control-wide); height: var(--ds-control-primary); border-radius: 999px; }",
      true,
    ],
    [
      "a circle sized in logical properties",
      ".control { inline-size: 0.375em; block-size: 0.375em; border-radius: 999px; }",
      false,
    ],
    [
      "a pill sized in logical properties",
      ".control { inline-size: 2em; block-size: 1em; border-radius: 999px; }",
      true,
    ],
    ["a circle squared by aspect-ratio", ".control { width: 6px; aspect-ratio: 1; border-radius: 999px; }", false],
    ["a pill with a wide aspect-ratio", ".control { width: 30px; aspect-ratio: 3 / 1; border-radius: 999px; }", true],
    [
      "a count badge, round at one digit",
      ".badge { min-width: var(--ds-icon-16); height: var(--ds-icon-16); border-radius: 999px; }",
      false,
    ],
    ["a pill wider than its height", ".chip { min-width: 40px; height: 16px; border-radius: 999px; }", true],
    ["a small-radius rectangle", ".control { width: 60px; height: 24px; border-radius: 4px; }", false],
    ["a fully rounded rectangle", ".control { width: 60px; height: 24px; border-radius: 999px; }", true],
    ["a half-height radius", ".control { width: 60px; height: 24px; border-radius: 12px; }", true],
    ["an auto-height pill", ".control { border-radius: 999px; }", true],
    ["an auto-height pill on the capsule token", ".control { border-radius: var(--ds-radius-full, 999px); }", true],
    [
      "a circle on the capsule token",
      ".control { width: 32px; height: 32px; border-radius: var(--ds-radius-full); }",
      false,
    ],
    ["a toggle track", ".acpmux-quick-fast-toggle { width: 30px; height: 20px; border-radius: 999px; }", false],
    ["an app circle primitive", ".cmux-app-scene-circle { border-radius: 999px; }", false],
    ["an app capsule primitive", ".cmux-app-scene-capsule { border-radius: 999px; }", false],
    ["an app badge control", ".cmux-app-scene-badge-label { border-radius: 999px; }", true],
  ])("classifies %s", (_name, css, expected) => {
    expect(capsules(css).length > 0).toBe(expected);
  });
});

describe.skipIf(!built)("agent pane page", () => {
  test("rounds its controls as small-radius rects, not capsules", () => {
    const css = fs.readFileSync(path.join(path.dirname(page), "pane.css"), "utf8");
    expect(capsules(css)).toEqual([]);
  });
});
