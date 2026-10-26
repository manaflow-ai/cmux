// l10n-allow-file: gallery fixtures (sample lane messages and prompts), not shipped UI.
// Another agent's message that waits for the running turn (Leo, 2026-10-25: "I don't know why these
// things are queued up. It's kind of strange."): no composer-queue row. The transcript draws it at
// once as its received card after the turn, with a quiet "Read after this turn" at the line's end
// and its actions (Steer, Edit message, queueing, Delete) in the card's ⋯ menu
// (QueuedMessageCard.tsx, queuedMessages.ts). The composer's queue, its fold and its count, hold the
// person's own prompts only. A steer the agent has not read yet reads the same, "after this step".
// The note's look: A, plain dim caption text, ships; B (a clock and "After this turn") and C (a
// hairline "Queued" pill) are drawn here only, over the shipped note.
import { agentPaneEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { assistant, chat, summary, user } from "../../../gallery/fixtures/acpmux";
import { translate } from "../i18n";

const LANES: [string, string][] = [
  ["composer-caret", "Merged #24210; the caret keeps its place after paste."],
  ["sidebar-cleanup", "**Review passed** on #24214. Its only red is the gallery scope menu, red on base too."],
  ["grid-fix", "Grid reserves its height before images load; tests pass on cmux/grid-fix."],
  ["pr-owner-reviewers", "Reviewer assigned on #24221; nothing needs you."],
  ["fleet-hygiene", "Cleared 41 GB of stale DerivedData on the minis."],
  ["nightly-next", "Nightly published at 3b01de6, 12 minutes after the landing."],
  ["menu-instant", "All composer menus open on the click now; closing still fades."],
  ["l10n-sweep", "Filled 14 missing keys across 21 locales."],
  ["subsession-card", "Sub-session cards read their state from one store now."],
  ["review-astra", "VERDICT: SHIP on #24230 at 9e09de9."],
  ["coord-deputy", "Rebase onto #24233 before you push: it moves the queue rows."],
];
const queued = LANES.map(([name, text], index) => ({
  id: `a${index + 1}`,
  prompt: text,
  message: { name, sessionId: `lane-${index + 1}`, text, raw: text },
}));
const own = { id: "p1", prompt: "Then add a test for the 429 path" };
const running = [
  user("Split the retry work into lanes and report back", 9),
  assistant("Started the lanes; they will message this chat.", 8.5),
  summary(8.5, { status: "completed" }),
  user("Add retries to the fetch helper", 1),
  assistant("Reading the helper…", 0.5, { streaming: true }),
];
const elevenAndMine = chat(running, { isWorking: true, queue: [...queued, own] });
const MINIMAL = { "sidebar.minimal": true };

const ALT_ID = "queued-note-alt";
/// Draws a gallery-only note over the shipped one: its stylesheet, then `mark` on each note.
const alternate =
  (css: string, mark: (note: HTMLElement) => void): Play =>
  async (ctx) => {
    await ctx.waitFor(() => ctx.document.querySelectorAll(".cv-received__queued").length >= LANES.length);
    ctx.document.getElementById(ALT_ID)?.remove();
    const style = ctx.document.createElement("style");
    style.id = ALT_ID;
    style.textContent = css;
    ctx.document.head.append(style);
    ctx.document.querySelectorAll<HTMLElement>(".cv-received__queued").forEach(mark);
  };
const CLOCK =
  '<svg viewBox="0 0 16 16" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.3" aria-hidden="true"><circle cx="8" cy="8" r="5.5"/><path d="M8 5v3.2l2 1.3"/></svg>';
/// B: a clock before a shorter "After this turn".
const clockNote = alternate(`.cv-received__queued { display: inline-flex; align-items: center; gap: 4px; }`, (note) => {
  note.innerHTML = `${CLOCK}<span>After this turn</span>`;
});
/// C: a hairline pill that says "Queued", the rest in its tooltip.
const pillNote = alternate(
  `.cv-received__queued { padding: 0 6px; height: 16px; line-height: 16px; border-radius: 8px;
  box-shadow: inset 0 0 0 var(--cmux-hairline, 0.5px) color-mix(in srgb, var(--cv-text) 30%, transparent); }`,
  (note) => {
    note.title = note.textContent ?? "";
    note.textContent = "Queued";
  },
);

// Leo (2026-10-26), on a waiting message's header: "Why do you still have this bullshit gap between
// things? ... There is no point in having this, this right side gap area ... there is a freaking
// button, but you put it in the wrong spot. And now it overlaps." A long sender, the note, then the
// line's own Copy and its ⋯ menu, at the card's right edge, at a wide and a 300px width.
const HEADER_ID = "a-header";
const headerText =
  "nightly-next freshness: interim findings for (a) and (c), with (b)'s cause found. No single thing is to blame.";
const headerChat = chat(running, {
  isWorking: true,
  queue: [
    {
      id: HEADER_ID,
      prompt: headerText,
      message: { name: "fanout-infra-lane-with-a-long-name", sessionId: "lane-h", text: headerText, raw: headerText },
    },
    own,
  ],
});
/// Shows the header's actions by a hover (`pointer`) or from the keyboard (its own Copy), then checks
/// it: no floating Copy on the row; exactly one Copy, in the line's own actions; the note, Copy and ⋯
/// each clear of the others and inside the line, the line's last control at its right edge and the
/// line's right edge at the card's. Throws otherwise.
const headerClear =
  (via: "pointer" | "keyboard", width?: number): Play =>
  async (ctx) => {
    const card = () => ctx.document.querySelector<HTMLElement>(`[data-queued-message="${HEADER_ID}"]`);
    const row = () => card()?.closest<HTMLElement>(".acpmux-row") ?? null;
    const copyLabel = translate("turn.copy");
    await ctx.waitFor(() => card()?.querySelector(".cv-received__body"));
    if (width) Object.assign(row()!.style, { right: "auto", width: `${width}px` });
    const actions = card()!.querySelector<HTMLElement>(".cv-received__queued-actions")!;
    if (via === "pointer") await ctx.hover({ selector: `[data-queued-message="${HEADER_ID}"] .cv-received__icon` });
    else
      await ctx.focus({
        selector: `[data-queued-message="${HEADER_ID}"] .cv-received__queued-actions > button[aria-label="${copyLabel}"]`,
      });
    await ctx.waitFor(() => getComputedStyle(actions).opacity === "1", { capMs: 1500 });
    if (row()!.querySelector(".acpmux-row__copy")) throw new Error("the row still has a floating Copy");
    const copies = [...row()!.querySelectorAll<HTMLElement>(`button[aria-label="${copyLabel}"]`)];
    if (copies.length !== 1 || copies[0]!.parentElement !== actions)
      throw new Error(`expected one Copy, in the line's actions; found ${copies.length}`);
    const line = card()!.querySelector<HTMLElement>(".cv-received__line")!.getBoundingClientRect();
    const body = card()!.querySelector<HTMLElement>(".cv-received__body")!.getBoundingClientRect();
    if (Math.abs(line.right - body.right) > 1)
      throw new Error(`the line ends ${Math.round(body.right - line.right)}px before the card`);
    const parts = [
      ["the sender", card()!.querySelector<HTMLElement>(".cv-received__name")!],
      ["the note", card()!.querySelector<HTMLElement>(".cv-received__queued")!],
      ["Copy", copies[0]!],
      ["the ⋯ menu", actions.querySelector<HTMLElement>('[data-menu="queued-message"]')!],
    ] as const;
    const boxes = parts.map(([label, element]) => ({ label, box: element.getBoundingClientRect() }));
    for (const [index, a] of boxes.entries()) {
      if (!a.box.width) throw new Error(`${a.label} is not drawn`);
      if (a.box.right > line.right + 0.5 || a.box.left < line.left - 0.5) throw new Error(`${a.label} leaves the line`);
      for (const b of boxes.slice(index + 1)) {
        const overlap = Math.min(a.box.right, b.box.right) - Math.max(a.box.left, b.box.left);
        if (overlap > 0.5) throw new Error(`${a.label} overlaps ${b.label}`);
      }
    }
    const last = boxes.at(-1)!.box.right;
    if (last < line.right - 1) throw new Error(`the line keeps ${Math.round(line.right - last)}px empty at its end`);
  };

export default agentPaneEntry({
  id: "agent-pane.queued-agent-messages",
  title: "Queued messages from other agents",
  area: "Agent pane",
  height: 760,
  covers: [
    "agent-session/acpmux/conversation/QueuedMessageCard.tsx",
    "agent-session/acpmux/conversation/queuedMessages.ts",
    "agent-session/acpmux/ComposerQueue.tsx",
  ],
  variants: {
    eleven: {
      note: "Eleven agents' messages and one prompt of the person's wait for the running turn: each message is its received card after the turn with Read after this turn (A, shipped); the composer's queue is the person's one prompt, with no fold.",
      snapshot: elevenAndMine,
    },
    "eleven-minimal": {
      note: "The same in Minimal Mode: each waiting message is its one line, the note at its end.",
      display: MINIMAL,
      snapshot: elevenAndMine,
    },
    "note-clock": {
      note: "Gallery only (B): a clock and a shorter After this turn.",
      display: MINIMAL,
      snapshot: elevenAndMine,
      play: clockNote,
    },
    "note-pill": {
      note: "Gallery only (C): a hairline Queued pill, the rest in its tooltip.",
      display: MINIMAL,
      snapshot: elevenAndMine,
      play: pillNote,
    },
    menu: {
      note: "Play: a waiting message's ⋯ menu: Steer, Edit message, Turn off queueing, Delete.",
      snapshot: chat(running, { isWorking: true, queue: [queued[10]!, own] }),
      play: async (ctx) => {
        await ctx.hover({ selector: ".cv-received__line" });
        await ctx.waitFor(() => ctx.document.querySelector('[data-menu="queued-message"]'));
        ctx.document.querySelector<HTMLButtonElement>('[data-menu="queued-message"]')!.click();
        await ctx.waitFor(() => ctx.document.querySelectorAll('[role="menuitem"]').length >= 4);
      },
    },
    header: {
      note: "A waiting message with a long sender under the pointer: the sender, Read after this turn, then its own Copy and ⋯ at the card's right edge, none over another, no gap kept at the end.",
      snapshot: headerChat,
      play: headerClear("pointer"),
    },
    "header-keyboard": {
      note: "The same header reached from the keyboard (its Copy): the actions show as for a hover.",
      snapshot: headerChat,
      play: headerClear("keyboard"),
    },
    "header-narrow": {
      note: "The header in a 300px row: the sender's chip, then the note, give way, so Copy and ⋯ stay whole at the edge.",
      snapshot: headerChat,
      play: headerClear("pointer", 300),
    },
    "header-narrow-keyboard": {
      note: "The 300px header reached from the keyboard.",
      snapshot: headerChat,
      play: headerClear("keyboard", 300),
    },
    "steer-waiting": {
      note: "A message an agent steered into the running turn that the agent has not read yet: its received card with Read after this step; Send now is in its ⋯ menu. No spinner row.",
      snapshot: chat(
        [
          ...running,
          user("Reply with only: OK", 0.2, {
            incoming: {
              kind: "message",
              message: {
                name: "pr-owner-reviewers",
                sessionId: "lane-4",
                text: "Reply with only: OK",
                raw: "Reply with only: OK",
              },
            },
            untyped: true,
            steer: "waiting",
            steerPromptId: "p-steer",
          }),
        ],
        { isWorking: true },
      ),
    },
  },
});
