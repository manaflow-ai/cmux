// l10n-allow-file: gallery fixture prompts, not shipped UI.
import { agentPaneEntry } from "../../../gallery/format";
import type { PlayContext } from "../../../gallery/play";
import { withAnnotations } from "../annotations/annotationModel";
import { assistant, chat, user } from "../../../gallery/fixtures/acpmux";

const SAMPLE_SHOT =
  "data:image/svg+xml," +
  encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" width="320" height="80" viewBox="0 0 320 80"><rect width="320" height="80" rx="8" fill="#1e2230"/><text x="16" y="45" fill="#d6dcf0" font-family="sans-serif" font-size="14">Queued inline screenshot</text></svg>',
  );
const queuedNormalBubbles = () => {
  const annotationOnly = withAnnotations("", [
    {
      id: "ann-q-1",
      text: "All 42 tests pass.",
      annotation: "Double check the timeout branch too",
      source: { messageId: "assistant-1", startOffset: 0, endOffset: 18 },
    },
  ]);
  const state = chat(
    [...earlierTurn(), user("Check the cache", 4), assistant("Checking the cache.", 3, { streaming: true })],
    {
      isWorking: true,
      queue: [
        {
          id: "q-inline-img",
          prompt: "it should just look like this",
          images: [
            { id: "img-q-1", mimeType: "image/svg+xml", name: "shot.png", width: 320, height: 80, src: SAMPLE_SHOT },
          ],
          inlineParts: [
            {
              kind: "image",
              id: "img-q-1",
              mimeType: "image/svg+xml",
              name: "shot.png",
              width: 320,
              height: 80,
              src: SAMPLE_SHOT,
              placed: true,
            },
            { kind: "text", text: " it should just look like this" },
          ],
        },
        { id: "q-ann-only", prompt: annotationOnly },
      ],
    },
  );
  return {
    ...state,
    summary: { ...state.summary!, harness: "gemini", family: "gemini", steering: false },
  };
};
const TEXT = "Use the cache directory for the next run";
// A finished turn before the running one: its prompt is the sent row the waiting steers measure
// against. The running turn's prompt sits right over the live "Working for" clock, so its action row
// is centred in the block gap (conversation.css `.acpmux-row--before-indicator`), not a sent row's gap.
const earlierTurn = () => [user("Run the tests", 8), assistant("All 42 tests pass.", 7)];
const snapshot = (steer: "waiting" | "landed" = "waiting") => {
  const state = chat(
    [
      ...earlierTurn(),
      user("Check the cache", 4),
      assistant("Checking the cache.", 3, { streaming: true }),
      user(TEXT, 1, { steer, steerPromptId: "p-footer-gallery" }),
    ],
    { isWorking: true },
  );
  return {
    ...state,
    summary: { ...state.summary!, harness: "claude-sr2", family: "claude-sr2", steering: true, backgroundsWork: true },
  };
};
// Three waiting steers, oldest first: only the newest offers Send now (#31419), the earlier ones keep
// Copy, Retry and × on hover. The three stick together as one group (#61546): the newest's last control
// ends on its bubble's right edge, the upper ones' controls sit beside their bubbles.
const stack = () => {
  const state = chat(
    [
      ...earlierTurn(),
      user("Check the cache", 4),
      assistant("Checking the cache.", 3, { streaming: true }),
      user("Use the cache dir, not tmp", 1.5, { id: "user-steer-1", steer: "waiting", steerPromptId: "p-steer-1" }),
      user("And keep the old run's logs", 1, { id: "user-steer-2", steer: "waiting", steerPromptId: "p-steer-2" }),
      user(TEXT, 0.5, { id: "user-steer-3", steer: "waiting", steerPromptId: "p-steer-3" }),
    ],
    { isWorking: true, newestOwnSteer: "user-steer-3" },
  );
  return {
    ...state,
    summary: { ...state.summary!, harness: "claude-sr2", family: "claude-sr2", steering: true, backgroundsWork: true },
  };
};
/// Every waiting steer's controls sit as a sent prompt's row does (Leo, relayed 2026-11-03: "Send now
/// × and the copy icon float loosely under the bubble. Align them to the bubble's edge"): the last
/// glyph ends on the bubble's right edge, and the glyphs are the sent row's gap under the bubble.
const checkAligned = (ctx: PlayContext) => {
  // Each row's last control's ink (Send now's words, or the last glyph) against its bubble's right
  // edge, and Copy's glyph against its bottom (never a version chevron).
  const copyGlyph = (row: Element) => {
    const bubble = row.querySelector(".cv-user__bubble")!.getBoundingClientRect();
    const copy = row.querySelector('.cv-user__actions [aria-label="Copy"] > svg')!.getBoundingClientRect();
    const send = row.querySelector(".cv-user__send-now");
    let right = [...row.querySelectorAll(".cv-user__actions .cv-iconbtn > svg")].at(-1)!.getBoundingClientRect().right;
    if (send) {
      const words = ctx.document.createRange();
      words.selectNodeContents(send);
      right = words.getBoundingClientRect().right;
    }
    return { right: right - bubble.right, top: copy.top - bubble.bottom };
  };
  // Rows in a group of the person's own messages (#61546): an upper one's actions sit beside its
  // bubble, bottom-aligned (conversation.css `.acpmux-row--before-own-message`), not under it.
  const grouped = (row: Element) => row.closest(".acpmux-row--before-own-message") !== null;
  const rows = [...ctx.document.querySelectorAll(".cv-user")].filter((row) => row.querySelector(".cv-user__bubble"));
  const sent = rows.find(
    (row) => !row.querySelector(".cv-user__pending") && !grouped(row) && !row.closest(".acpmux-row--before-indicator"),
  );
  const waiting = rows.filter((row) => row.querySelector(".cv-user__pending"));
  if (!sent || waiting.length === 0) throw new Error("no sent prompt or waiting steer to compare");
  const reference = copyGlyph(sent);
  for (const row of waiting) {
    if (grouped(row)) {
      const bubble = row.querySelector(".cv-user__bubble")!.getBoundingClientRect();
      const actions = row.querySelector(".cv-user__actions")!.getBoundingClientRect();
      if (actions.right > bubble.left || actions.bottom > bubble.bottom + 1 || actions.top < bubble.top - 1)
        throw new Error(
          `a grouped waiting steer's controls are not beside its bubble (controls ${actions.left.toFixed(1)}-${actions.right.toFixed(1)} x ${actions.top.toFixed(1)}-${actions.bottom.toFixed(1)}, bubble ${bubble.left.toFixed(1)} x ${bubble.top.toFixed(1)}-${bubble.bottom.toFixed(1)})`,
        );
      continue;
    }
    const box = copyGlyph(row);
    if (Math.abs(box.right) > 1)
      throw new Error(
        `a waiting steer's last control is not on its bubble's right edge (${box.right.toFixed(1)} px off)`,
      );
    if (Math.abs(box.top - reference.top) > 1)
      throw new Error(
        `a waiting steer's controls are not the sent row's gap under the bubble (${box.top.toFixed(1)} px, sent ${reference.top.toFixed(1)} px)`,
      );
  }
};
const preview = (gap?: string) => async (ctx: PlayContext) => {
  await ctx.hover({ text: TEXT });
  const pending = ctx.document.querySelector<HTMLElement>(".cv-user__pending");
  const footer = pending?.querySelector<HTMLElement>(".cv-message-footer-row");
  if (footer && gap) footer.style.gap = gap;
  const actions = pending?.parentElement;
  const bubble = pending?.closest(".cv-user")?.querySelector<HTMLElement>(".cv-user__bubble");
  if (actions?.querySelector(".cv-user__time, .cv-user__read, .cv-user__dot"))
    throw new Error("queue footer includes normal hover actions");
  if (pending && bubble) {
    const bubbleBox = bubble.getBoundingClientRect();
    const footerBox = actions!.getBoundingClientRect();
    // The row overhangs the bubble's right edge by its icon buttons' inset, so the last control's ink
    // sits on the edge (conversation.css `--cv-footer-overhang`, the shared `--cv-action-inset`;
    // #27580, #31683). Measured off the drawn Copy button and its glyph, so a button size change
    // cannot strand the check.
    const copy = actions!.querySelector<HTMLElement>('[aria-label="Copy"]');
    const glyph = copy?.querySelector("svg");
    const overhang = copy && glyph ? (copy.getBoundingClientRect().width - glyph.getBoundingClientRect().width) / 2 : 0;
    if (footerBox.top < bubbleBox.bottom || Math.abs(footerBox.right - overhang - bubbleBox.right) > 1)
      throw new Error("waiting steer footer is not under the bubble's right edge");
  }
  if (!gap) {
    checkAligned(ctx);
    checkOrder(ctx);
  }
};
/// Claude desktop's queued row (Leo, 2026-11-03: "the copy is always showing for no reason... plus the
/// order is wrong"): Copy first, the × then Send now last; everything but Send now only on hover.
const checkOrder = (ctx: PlayContext) => {
  const row = ctx.document.querySelector(".cv-user__pending:has(.cv-user__send-now)");
  if (!row) throw new Error("no waiting steer with Send now");
  const buttons = [...row.querySelectorAll("button")];
  if (buttons[0]?.getAttribute("aria-label") !== "Copy") throw new Error("Copy is not the queued row's first control");
  if (!buttons.at(-1)?.classList.contains("cv-user__send-now")) throw new Error("Send now is not last");
  if (!buttons.at(-2)?.classList.contains("cv-user__take-back")) throw new Error("× is not just before Send now");
};
const checkRest = async (ctx: PlayContext) => {
  const getComputedStyle = (element: Element) => ctx.document.defaultView!.getComputedStyle(element);
  await ctx.waitFor(() =>
    [...ctx.document.querySelectorAll<HTMLElement>(".cv-user__queued-hover")].every(
      (group) => getComputedStyle(group).opacity === "0",
    ),
  );
  for (const send of ctx.document.querySelectorAll<HTMLElement>(".cv-user__send-now"))
    if (getComputedStyle(send.closest(".cv-user__actions")!).opacity !== "1") throw new Error("Send now hides at rest");
};
/// G03: the queued row's actions are keyboard reachable. Focus shows the hover group in the room it
/// keeps hidden, so Send now does not move. `how` says what takes focus: the transcript's row stop
/// (↑/↓ in the transcript), or Tab onto Send now. `quiet` draws the rejected look (focus shows only
/// Send now, the group stays hidden) for comparison.
const QUEUED_ROW = "article.acpmux-user:has(.cv-user__pending)";
const focusShows =
  (how: "row" | "send-now", quiet = false) =>
  async (ctx: PlayContext) => {
    const getComputedStyle = (element: Element) => ctx.document.defaultView!.getComputedStyle(element);
    const send = ctx.find({ selector: ".cv-user__send-now" });
    const before = send.getBoundingClientRect().right;
    await ctx.focus({ selector: how === "row" ? QUEUED_ROW : ".cv-user__send-now" });
    const group = ctx.find({ selector: ".cv-user__queued-hover" }) as HTMLElement;
    if (quiet) {
      group.style.opacity = "0";
      return;
    }
    await ctx.waitFor(() => getComputedStyle(group).opacity === "1");
    if (Math.abs(send.getBoundingClientRect().right - before) > 0.5) throw new Error("Send now moved when focus came");
    checkOrder(ctx);
  };
export default agentPaneEntry({
  id: "agent-pane.queued-user-footer",
  title: "Queued user footer",
  area: "Agent pane",
  covers: [
    "agent-session/acpmux/conversation/PendingSteer.tsx",
    "agent-session/acpmux/conversation/UserBubble.tsx#UserBubble",
    "agent-session/acpmux/conversation/MessageActions.tsx#PromptActions",
  ],
  variants: {
    compact: {
      note: "Alternative: a compact footer with a 2px gap between controls.",
      snapshot: snapshot(),
      play: preview("2px"),
    },
    balanced: {
      note: "Chosen: Claude desktop's queued row, hovered: Copy, Retry, × and Send now last in the sent prompt's shared control slots, with no receipt or time.",
      snapshot: snapshot(),
      play: preview(),
    },
    roomy: {
      note: "Alternative: a roomier 12px control gap while keeping the footer under the bubble.",
      snapshot: snapshot(),
      play: preview("12px"),
    },
    "focus-row": {
      note: "Chosen (G03): the keyboard on the queued row (the transcript's row stop) shows Copy, Retry, × and Send now, as hover does; nothing moves.",
      snapshot: snapshot(),
      play: focusShows("row"),
    },
    "focus-send-now": {
      note: "Tab onto Send now: the rest of the group shows with it, so × and Copy are one Tab away and visible.",
      snapshot: snapshot(),
      play: focusShows("send-now"),
    },
    "focus-quiet": {
      note: "Rejected (the old look): the row has keyboard focus but only Send now shows; Copy and × stay hidden until the pointer comes.",
      snapshot: snapshot(),
      play: focusShows("row", true),
    },
    rest: {
      note: "At rest, as Claude desktop: a waiting steer shows only Send now under its bubble; Copy, Retry and × wait for hover.",
      snapshot: snapshot(),
      play: checkRest,
    },
    "send-now-help": {
      note: "The full Send now explanation wraps above its control instead of ending in an ellipsis.",
      snapshot: snapshot(),
      play: async (ctx) => {
        await ctx.hover({ selector: ".cv-user__send-now" });
        await ctx.waitFor(() => ctx.document.querySelector(".ui-tooltip-detail"));
      },
    },
    stack: {
      note: "Three waiting steers, oldest first, hovering the newest: Copy, Retry, × then Send now; only the newest offers Send now and ends on its bubble's right edge, the sent row's gap under it; the upper steers, stuck to it as one group, keep their controls beside their bubbles.",
      snapshot: stack(),
      play: async (ctx) => {
        await ctx.hover({ text: TEXT });
        checkAligned(ctx);
        checkOrder(ctx);
      },
    },
    "stack-rest": {
      note: "The same three steers at rest: only the newest's Send now shows.",
      snapshot: stack(),
      play: checkRest,
    },
    accepted: {
      note: "Send now accepted while the agent still reports waiting: only normal hover actions remain.",
      snapshot: snapshot(),
      native: { "chat.queue.edit": { ok: true, sent: "now" } },
      play: async (ctx) => {
        await ctx.hover({ text: TEXT });
        await ctx.click({ selector: ".cv-user__send-now" });
        await ctx.waitFor(() => !ctx.document.querySelector(".cv-user__pending"));
      },
    },
    read: {
      note: "The agent read the prompt: only normal hover actions, with no check or dot.",
      snapshot: snapshot("landed"),
      play: async (ctx) => ctx.hover({ text: TEXT }),
    },
    "queued-normal-bubbles": {
      note: "Pending prompts in the transcript render as normal right-aligned UserBubbles (inline images inside the bubble, visible annotation chips, Stop & send ⌘↩ under the right edge, no Queued header).",
      snapshot: queuedNormalBubbles(),
      play: async (ctx) => {
        const queued = [...ctx.document.querySelectorAll<HTMLElement>(".acpmux-queued")];
        if (queued.length !== 2) throw new Error(`expected two queued prompt rows, found ${queued.length}`);
        for (const id of ["q-inline-img", "q-ann-only"]) {
          if (!ctx.document.querySelector(`.acpmux-queued[data-prompt-id="${id}"]`))
            throw new Error(`missing queued prompt row ${id}`);
        }
        if (ctx.document.querySelector(".acpmux-queued-status"))
          throw new Error("queued prompt should not show a Queued header");
        if (!ctx.document.querySelector('[data-prompt-id="q-inline-img"] .cv-user__bubble .cv-user__inline-image'))
          throw new Error("inline image should render inside the normal user bubble");
        if (!ctx.document.querySelector('[data-prompt-id="q-ann-only"] .cv-user .cv-annotation-chip'))
          throw new Error("annotation-only queued prompt should show a visible annotation chip");
        const stopAndSend = ctx.document.querySelector<HTMLButtonElement>(".cv-user__send-now.cv-user__stop-send");
        if (!stopAndSend) throw new Error("non-steering queued prompt should offer Stop & send");
        if (stopAndSend.dataset.pendingState !== "queued")
          throw new Error("Stop & send should identify the queued pending state");
        if (!(stopAndSend.textContent?.includes("Stop") && stopAndSend.textContent.includes("send")))
          throw new Error("Stop & send control should expose its visible localized label");
        if (!ctx.document.querySelector(".cv-worked--live .cv-worked__time"))
          throw new Error("queued prompts should retain the live work clock");
        if (ctx.document.querySelector(".acpmux-queued-card"))
          throw new Error("legacy queued card should not render with normal queued bubbles");
        await ctx.hover({ selector: '[data-prompt-id="q-inline-img"] .cv-user__bubble' });
      },
    },
  },
});
