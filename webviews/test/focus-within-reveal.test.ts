// l10n-allow-file: test diagnostics.
// Hover-revealed controls never stay shown by `:focus-within`. A page in the app keeps DOM focus
// when another pane or app takes the keyboard (src/chat/transcript/pageKey.ts), and a click
// leaves focus on what it pressed, so a reveal held by `:focus-within` stays drawn after the person
// has gone elsewhere (Leo, 2026-11-12, on a queued prompt's Steer, trash and ⋯: "if i click into
// the app or click into you for the workspace like focus anything the composer just the window the
// pane it should fade away"). The keyboard's reach is `:has(:focus-visible)` instead, and in a page
// that installs pageKey.ts, under `:root:not([data-page-inactive])`: the build gates `:focus-visible`
// on a key having earned it (FOCUS-RING, src/ui/focusModality.ts) only for rings, never for an
// opacity or visibility reveal, so the page's key state is what fades a reveal when another pane or
// app takes the keyboard.
//
// Detector: every style rule whose selector holds `:focus-within` and whose block sets `opacity: 1`
// or `visibility: visible` is listed; ALLOWED names the ones that reveal on purpose, with why.
import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import path from "node:path";

const webviews = path.resolve(import.meta.dir, "..");

/** Rules that show a control on focus by design, and why a stale focus there is right. */
const ALLOWED: Record<string, string> = {
  // A chief card is picked by focusing it (a click or a key); its actions are the picked card's.
  ".acpmux-chief-card:focus-within .acpmux-chief-card-actions": "the focused card is the picked one",
  ".acpmux-chief-card:focus-within .acpmux-chief-card-dismiss": "the focused card is the picked one",
};

/** Reveals made before this detector, each to move to `:has(:focus-visible)` (or into ALLOWED with
 * its reason); the list only shrinks. */
const KNOWN = new Set([
  // Landed on base after this list (2026-11-23 scan, cmux#50446); each still to move to :has(:focus-visible).
  "src/chat/transcript/conversation/conversation.css: .cv-user:focus-within .cv-user__queued-hover",
  "src/chat/transcript/harnessUpdates.css: .acpmux-harness-update:is(:hover, :focus-within) .acpmux-harness-update-run[data-reveal]",
  "src/chat/transcript/header/header.css: .acpmux-header-tools[data-header-icons=contextualPeek]:is(:hover,:focus-within) [data-header-dormant]",
  "src/chat/transcript/header/header.css: .acpmux-header-tools[data-header-icons=contextualPeek]:is(:has([data-popup-open]),:focus-within) [data-header-dormant]",
  "src/chat/transcript/threadMinimap/threadMinimap.css: .acpmux-minimap__rail:is([data-hovering], :focus-within, [data-show]) .acpmux-minimap__show",
  "src/styles.css: .file-header:is(:hover, :focus-within) :is(.file-review-viewed, .file-header-menu-button, .file-review-stage, .file-review-revert)",
  "src/styles.css: .file-header:is(:has([data-popup-open]), :focus-within) :is(.file-review-viewed, .file-header-menu-button, .file-review-stage, .file-review-revert)",
  "src/chat/transcript/TaskGoalStrip.css: .acpmux-goal[data-look]:is(:focus-within, [data-open]) .acpmux-goal-actions",
  "src/chat/transcript/chips/chips.css: .cv-media__actions:focus-within",
  "src/chat/transcript/composerAttachments.css: .acpmux-attachment:focus-within .acpmux-attachment-remove",
  "src/chat/transcript/conversation/AgentMessageRow.css: .cv-agentmsg__line:is(:hover, :focus-within) .cv-command__ok",
  "src/chat/transcript/conversation/AgentMessageRow.css: .cv-sent-msg.look-hover .cv-agentmsg__open:focus-within .cv-sent__raw > .cv-received__more",
  "src/chat/transcript/conversation/CardCopy.css: .cv-card-copy:focus-within",
  "src/chat/transcript/conversation/conversation.css: .cv-user__actions:focus-within",
  "src/chat/transcript/conversation/conversation.css: .cv-received-actions:focus-within",
  "src/chat/transcript/conversation/conversation.css: .cv-table-tools:focus-within",
  "src/chat/transcript/conversation/conversation.css: .cv-codeblock--corner:focus-within .cv-codeblock__header",
  'src/chat/transcript/conversation/conversation.css: :root[data-code-actions="block-hover"] .cv-codeblock:focus-within .cv-codeblock__actions',
  'src/chat/transcript/conversation/conversation.css: :root[data-code-actions="block-hover"] .cv-edit-diff:focus-within .cv-edit-diff__header > .cv-iconbtn',
  'src/chat/transcript/conversation/conversation.css: :root[data-code-actions="block-hover"] .cv-shell:focus-within .cv-shell__actions',
  "src/chat/transcript/conversation/conversation.css: .cv-shell:focus-within .cv-shell__wrap",
  "src/chat/transcript/conversation/conversation.css: .cv-sent-actions:focus-within",
  "src/chat/transcript/conversation/conversation.css: .cv-received__hover:focus-within",
  "src/chat/transcript/conversation/conversation.css: .cv-tool-output__actions:focus-within",
  "src/chat/transcript/conversation/conversation.css: .cv-reply-actions:focus-within .cv-turn-time",
  "src/chat/transcript/conversation/conversation.css: .cv-reply-actions:focus-within",
  "src/chat/transcript/conversation/conversation.css: .cv-received:focus-within .cv-received__reply",
  "src/chat/transcript/markdownField.css: .acpmux-md-inline-chip:focus-within .acpmux-md-inline-remove",
  "src/chat/transcript/needsYou/needsYou.css: .acpmux-needs-you-item:is(:hover, :focus-within) .acpmux-needs-you-tools",
  "src/chat/transcript/session-info/sessionInfo.css: .acpmux-session-info-pr:is(:hover, :focus-within) .acpmux-session-info-pr__more",
  "src/chat/transcript/session-info/sessionInfo.css: .acpmux-session-info-source:is(:hover, :focus-within) .acpmux-session-info-source__more",
  "src/chat/transcript/session-info/sessionInfo.css: .acpmux-session-info-source:is(:has([data-popup-open]), :focus-within) .acpmux-session-info-source__more",
  "src/chat/transcript/session-info/sessionInfo.css: .acpmux-session-info-task--command:is(:hover, :focus-within) > .acpmux-session-info-stop",
  "src/chat/transcript/session-info/sessionInfo.css: .acpmux-session-info-task--command:is(:has([data-popup-open]), :focus-within) > .acpmux-session-info-stop",
  "src/chat/transcript/subagents/subagents.css: .cv-subagent-stoppable:is(:hover, :focus-within) > .cv-subagent__stop",
  "src/chat/transcript/subagents/subagents.css: .cv-subagent-done__actions:focus-within",
  "src/pages/home-channels/styles.css: .hc-msg:focus-within .hc-msg-hover-time",
  "src/pages/keybindings/styles.css: .keys-row:focus-within .keys-icon-button",
  "src/pages/settings/layout.css: .channel-build:focus-within .channel-switch",
  "src/pages/settings/styles.css: .menu-row:focus-within .menu-row-actions",
  "src/styles.css: .comment-card:focus-within .comment-card-actions",
  'src/ui/dismiss.css: [data-dismiss-host]:is(:hover, :focus-within) .ui-dismiss[data-reveal="hover"]',
  'src/ui/dismiss.css: [data-dismiss-host]:is(:has([data-popup-open]), :focus-within) .ui-dismiss[data-reveal="hover"]',
  "src/ui/motion/motion.css: .ui-reveal-host:focus-within .ui-reveal",
]);

/// The selectors of a rule's prelude, split at its top-level commas (not those inside `:is(...)`).
function selectors(prelude: string): string[] {
  const parts: string[] = [];
  let depth = 0;
  let start = 0;
  for (let at = 0; at < prelude.length; at += 1) {
    const char = prelude[at];
    if (char === "(") depth += 1;
    else if (char === ")") depth -= 1;
    else if (char === "," && depth === 0) {
      parts.push(prelude.slice(start, at));
      start = at + 1;
    }
  }
  parts.push(prelude.slice(start));
  return parts.map((part) => part.trim().replace(/\s+/g, " ")).filter(Boolean);
}

/// Each selector that reveals by `:focus-within`, from the innermost blocks of `css`.
export function focusWithinReveals(css: string): string[] {
  const source = css.replace(/\/\*[\s\S]*?\*\//g, "");
  const found: string[] = [];
  for (const [, prelude, body] of source.matchAll(/([^{}]+)\{([^{}]*)\}/g)) {
    if (!/(?<![\w-])opacity\s*:\s*1(?![\d.])|(?<![\w-])visibility\s*:\s*visible/.test(body!)) continue;
    for (const selector of selectors(prelude!)) if (selector.includes(":focus-within")) found.push(selector);
  }
  return found;
}

test("the scanner finds a reveal held by :focus-within and leaves the keyboard's form alone", () => {
  expect(focusWithinReveals(".row:is(:hover, :focus-within) .act { opacity: 1; }")).toEqual([
    ".row:is(:hover, :focus-within) .act",
  ]);
  expect(focusWithinReveals(".row:focus-within .pr { visibility: visible; }")).toEqual([".row:focus-within .pr"]);
  expect(focusWithinReveals(".row:is(:hover, :has(:focus-visible)) .act { opacity: 1; }")).toEqual([]);
  // A focus rim or a partial fade is no reveal.
  expect(focusWithinReveals(".box:focus-within { border-color: red; opacity: 0.6; }")).toEqual([]);
  // content-visibility and fill-opacity are not a reveal (terminal-history/styles.css draws a focused turn whole).
  expect(focusWithinReveals(".t:focus-within { content-visibility: visible; fill-opacity: 1; }")).toEqual([]);
  expect(focusWithinReveals("/* .a:focus-within { opacity: 1 } */")).toEqual([]);
});

test("no webview stylesheet keeps a hover-revealed control shown by :focus-within", () => {
  const files = execFileSync("git", ["ls-files", "src/**/*.css", "src/*.css"], { cwd: webviews, encoding: "utf8" })
    .split("\n")
    .filter((file) => file && !file.includes(".gallery."));
  expect(files).toContain("src/chat/transcript/styles.css");
  const found = files.flatMap((file) =>
    focusWithinReveals(readFileSync(path.join(webviews, file), "utf8"))
      .filter((selector) => !(selector in ALLOWED))
      .map((selector) => `${file}: ${selector}`),
  );
  expect(found.filter((entry) => !KNOWN.has(entry))).toEqual([]);
  // A fixed one leaves KNOWN too, so the list never holds a reveal that is gone.
  expect([...KNOWN].filter((entry) => !found.includes(entry))).toEqual([]);
});
