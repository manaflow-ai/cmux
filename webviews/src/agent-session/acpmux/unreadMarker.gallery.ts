// l10n-allow-file: sample transcript and comparison notes, not shipped UI.
// The unread marker in the whole pane (design/transcript-overlays.md): the "New" line and the
// unread banner in the top-start zone, beside Session Info. The banner is off by default and Jump up
// is gone (Lawrence, 2026-11-11 standup: two up arrows, match Codex). Leo, 2026-11-10: "make it look integrated ... don't
// introduce any random stuff"; "you get jump to bottom, but then jump to, like, the last thread".
// The component looks (line, banner, light, dark and image) are agent-pane.since-divider.
// View every variant at each width, and in light and dark (?colorScheme=light / dark).
import { agentPaneEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import wallpaper from "../../gallery/fixtures/assets/liquid-glass-wallpaper.jpg?inline";
import { activity, assistant, chat, row, summary, tool, user } from "../../gallery/fixtures/acpmux";
import { SINCE_DIVIDER } from "./model";
import { jumpPairLook } from "./jumpPair.experiment";
import { jumpUpButton } from "./jumpUp.experiment";
import { sinceLook } from "./conversation/sinceLook.experiment";
import { unreadBarLook, type UnreadBarArm } from "./conversation/unreadBar.experiment";
import { JUMP_LATEST_SHOWN } from "./transcriptSelectors";

const MARK = "gallery-unread:41";

const turns = (from: number, count: number, ago: number) =>
  Array.from({ length: count }, (_, index) => [
    user(`Check retry case ${from + index}`, ago - index * 2),
    assistant(
      `Case ${from + index} passes. The client retries a temporary transport failure, keeps the original request id, and stops after the last attempt. `.repeat(
        3,
      ),
      ago - index * 2 - 1,
    ),
    summary(ago - index * 2 - 1, { status: "completed" }),
  ]).flat();

// Twelve turns the person saw, the line, then nine that ended while they were away (from 3:42).
const snapshot = chat(
  [
    ...turns(1, 12, 120),
    row(SINCE_DIVIDER, 60, {
      id: SINCE_DIVIDER,
      since: {
        key: MARK,
        seq: 41,
        turns: 9,
        recap: {
          key: "gallery-unread",
          text: "Retries now keep the request id; cases 13 to 21 pass. Next: the fuzz corpus, then the PR.",
          awayMs: 38 * 60_000,
        },
      },
    }),
    ...turns(13, 9, 58),
  ],
  { sinceKey: MARK },
);

// "N new messages" (Leo, 2026-11-15: "we needto properly do somthing like this in the gui somehow",
// of the terminal chat's rule). Each chat below is what a returning person opens: what they had seen,
// the line, then `count` messages (replies; the tool runs between them are not news and never count,
// conversation/sinceNews.ts) that came while they were away. A return lands at the line
// (`sinceLands`), so each capture shows where the new part starts.
const NEW_MARK = "gallery-new-messages:7";
const newLine = (minutes: number) =>
  row(SINCE_DIVIDER, minutes, { id: SINCE_DIVIDER, since: { key: NEW_MARK, seq: 7, turns: 1 } });
/// `count` messages after the line: a tool run and a reply per step, a turn's end every five.
const newMessages = (count: number, ago: number) =>
  Array.from({ length: count }, (_, index) => {
    const step = index + 1;
    const at = ago - index * 0.2;
    const run = activity([tool(`Run retry case ${step}`, "execute", "completed")], at);
    const reply = assistant(
      `Case ${step} passes: the client keeps the request id and stops after the last attempt.`,
      at - 0.1,
    );
    return index % 5 === 4 ? [run, reply, summary(at - 0.1, { status: "completed" })] : [run, reply];
  }).flat();
const seenTurns = turns(1, 6, 120);
const newChat = (before: ReturnType<typeof row>[], count: number) =>
  chat([...seenTurns, ...before, newLine(61), ...newMessages(count, 60)], { sinceKey: NEW_MARK, sinceLands: true });
const fewNew = newChat([user("Run the retry cases again and tell me when they pass", 62)], 3);
const manyNew = newChat([user("Run the retry cases again and tell me when they pass", 62)], 157);
const afterUser = newChat(
  [
    user("Check retry case 6", 66),
    assistant("Case 6 passes.", 65),
    summary(65, { status: "completed" }),
    user("ok now run the whole suite, then the fuzz corpus, and fix whatever breaks", 62),
  ],
  24,
);
const afterTool = newChat(
  [
    user("Run the whole suite", 66),
    activity(
      [tool("bun test src/fetch", "execute", "completed"), tool("Read src/fetch/retry.ts", "read", "completed")],
      63,
    ),
  ],
  12,
);

// Leo, 2026-11-29: "ok i just saw "8 new messages" settle in between two of my steered messages instead
// of going on the closest worked for. new or old, doesn't matter". The place the person left falls
// between two of their steers inside one turn; the line rides that turn's closest Worked for.
const betweenSteers = chat(
  [
    ...seenTurns,
    user("Run the whole suite and fix whatever breaks", 70),
    activity([tool("bun test src/fetch", "execute", "completed")], 69),
    assistant("Two retry cases fail; reading the client next.", 68),
    user("also keep the request id on retries", 67, { steer: "landed" }),
    newLine(66.5),
    user("and run the fuzz corpus after", 66, { steer: "landed" }),
    ...newMessages(8, 65),
  ],
  { sinceKey: NEW_MARK, sinceLands: true },
);

// Leo, 2026-12-03: "the recap thing and what's new line conflict". A return to a chat whose recap
// is the only news: the line (the recap on it is news, conversation/sinceNews.ts) and its two-point
// recap card at the chat's end, nothing under them. The mark drew on the card's top edge with
// "New" inside the card's top end, over its ×.
const RECAP_MARK = "gallery-recap:9";
const recapLine = (minutes: number) =>
  row(SINCE_DIVIDER, minutes, {
    id: SINCE_DIVIDER,
    since: {
      key: RECAP_MARK,
      seq: 9,
      turns: 1,
      recap: {
        key: "gallery-recap",
        text: "• I'm working through your overdue asks by fixing and landing their PRs myself, with helpers, and splitting the list with another agent.\n• Next I'm waiting on the VM image rebuild to confirm your bypass change let its push through.",
        awayMs: 42 * 60_000,
      },
    },
  });
const recapAtEnd = chat([...seenTurns, recapLine(61)], { sinceKey: RECAP_MARK, sinceLands: true });
const recapThenNew = chat([...seenTurns, recapLine(61), ...newMessages(6, 60)], {
  sinceKey: RECAP_MARK,
  sinceLands: true,
});

/// A return: the view lands at the line, not the latest message.
const landed: Play = async (ctx) => {
  await ctx.waitFor(() => ctx.document.querySelector(".cv-since[data-shown]"));
  await ctx.waitFor(() => {
    const line = ctx.document.querySelector(".cv-since");
    const view = ctx.document.querySelector(".acpmux-scroll");
    if (!line || !view) return false;
    const box = line.getBoundingClientRect();
    const frame = view.getBoundingClientRect();
    return box.top >= frame.top && box.bottom <= frame.bottom;
  });
};

const settle = async (ctx: Parameters<Play>[0]) =>
  ctx.waitFor(() => (ctx.document.querySelector<HTMLElement>(".acpmux-scroll")?.scrollHeight ?? 0) > 1_500);

const display = async (values: Record<string, unknown>) => {
  const { setChatDisplay } = await import("./chatDisplay");
  setChatDisplay(values);
};

/// Opens at the latest message, as a returning person does: the banner over the top while it is on,
/// Jump to latest hidden (at the latest message).
const atLatest =
  (values: Record<string, unknown> = {}): Play =>
  async (ctx) => {
    await display(values);
    await settle(ctx);
    if (values["agentPane.display.unreadBanner"] !== undefined)
      await ctx.waitFor(() => ctx.document.querySelector(".acpmux-since-jump"));
    else if (ctx.document.querySelector(".acpmux-since-jump")) throw new Error("the banner draws while it is off");
  };

/// Scrolled to the middle by hand: Jump to latest shows, and Jump up stays away while it does.
const midChat: Play = async (ctx) => {
  await settle(ctx);
  await ctx.scroll({ selector: ".acpmux-scroll" }, 1_400);
  await ctx.waitFor(() => ctx.document.querySelector(JUMP_LATEST_SHOWN));
};

const jumpedUp: Play = async (ctx) => {
  await settle(ctx);
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-jump-up[data-shown]"));
  await ctx.click({ selector: ".acpmux-jump-up" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-jump-up[data-back]"));
};

/// The banner pressed: the transcript brings the line in, and the banner has done its job.
const lineInView: Play = async (ctx) => {
  await display({ "agentPane.display.unreadBanner": "expanded" });
  await settle(ctx);
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-since-jump[data-shown]"));
  await ctx.click({ selector: ".acpmux-since-jump__body" });
  await ctx.waitFor(() => ctx.document.querySelector(".cv-since"));
};

const sessionInfo: Play = async (ctx) => {
  const { setHeaderState } = await import("./header/headerState");
  const { setSessionInfoOpen } = await import("./session-info/sessionInfoState");
  await display({ "agentPane.display.sessionInfo.placement": "push" });
  setHeaderState({ inspector: true });
  setSessionInfoOpen(true);
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-session-info-toggle"));
  const toggle = '.acpmux-session-info-toggle[aria-pressed="false"]';
  if (ctx.document.querySelector(toggle)) await ctx.click({ selector: toggle });
  await settle(ctx);
};

const imageBackground: Play = async (ctx) => {
  const root = ctx.document.documentElement;
  root.style.setProperty("background", `url("${wallpaper}") 0 0 / 100vw 100vh no-repeat fixed`, "important");
  root.style.setProperty("--agent-page-bg", "transparent");
  await settle(ctx);
};

// Lawrence, 2026-12-05: "we should have concept of 'new' bar for our chief; make prototypes and show
// me; think of how to manage scroll here as well". One variant per unread-bar arm (Cmd-Shift-P
// "Unread Bar: ..." in the app), on the same return: 3 new messages after the person's last prompt.
// The count arm opens at the latest message with its banner; the others open at the bar.
const barArm = (arm: UnreadBarArm) => ({
  note: `${unreadBarLook.arms[arm].label}: ${unreadBarLook.arms[arm].description}`,
  snapshot: fewNew,
  // The count arm draws the banner whatever the setting; the play waits for it.
  play: arm === "count" ? atLatest({ "agentPane.display.unreadBanner": "expanded" }) : landed,
  experiments: { [unreadBarLook.id]: arm },
});

/// Messages arrive while the reader is up in history: each reply goes through the pane's real
/// `receive`, as the app's transport sends it. The view never moves (the bar keeps its top within a
/// pixel), and Jump to latest counts what came ("3 new messages"). The reader scrolls up first: a
/// reader who sees the latest message follows new replies in every scroller, by design. The pause
/// between replies paces the fixture as an agent would; nothing waits on it.
const ARRIVALS = 3;
const arrivals: Play = async (ctx) => {
  await landed(ctx);
  const view = ctx.document.defaultView!;
  const bridge = (view as unknown as { cmuxAcpmuxBridge?: { receive(snapshot: unknown): void } }).cmuxAcpmuxBridge;
  if (!bridge) throw new Error("the pane has no bridge");
  const scroller = ctx.document.querySelector<HTMLElement>(".acpmux-scroll");
  if (!scroller) throw new Error("no transcript scroller");
  scroller.scrollTop = Math.max(0, scroller.scrollTop - 160);
  await ctx.waitFor(() => ctx.document.querySelector(JUMP_LATEST_SHOWN));
  const bar = () => ctx.document.querySelector(".cv-since")?.getBoundingClientRect().top;
  const before = bar();
  let rows = [...fewNew.rows];
  for (let index = 1; index <= ARRIVALS; index += 1) {
    await new Promise((done) => view.setTimeout(done, 1_200));
    rows = [
      ...rows,
      activity([tool(`Run fuzz batch ${index}`, "execute", "completed")], 1),
      assistant(`Fuzz batch ${index} passes: no new crashes, and the corpus grew by ${index * 40} inputs.`, 1),
    ];
    bridge.receive(structuredClone({ ...fewNew, rows }));
    await ctx.waitFor(() => ctx.document.querySelector(`.acpmux-jump-latest[data-arrivals="${index}"]`));
  }
  const after = bar();
  if (before === undefined || after === undefined || Math.abs(after - before) > 1)
    throw new Error(`the view moved while the reader was up: the bar went from ${before} to ${after}`);
};

/// The perf check, in whatever webview shows the stage (Gallery Stage in the app: WebKit). On a long
/// return (157 new messages) with the bar drawn: (1) idle, 3 s with nothing arriving: DOM mutations
/// and running animations, both 0 when nothing draws while idle; (2) a scroll up of 120 frames, 24 px
/// each: per frame, the time from the frame's start (the rAF time) to a task posted from its rAF
/// callback, which runs after the frame's scroll handlers, style, layout and paint. The numbers go in a
/// fixed note at the stage's top for the window snapshot, and in `data-unread-perf` on the root.
const perf: Play = async (ctx) => {
  // Wherever the return lands: the measurement needs a long chat with a mark, not the bar's place.
  await settle(ctx);
  const doc = ctx.document;
  const view = doc.defaultView!;
  const scroller = doc.querySelector<HTMLElement>(".acpmux-scroll");
  if (!scroller) throw new Error("no transcript scroller");
  const nextFrame = () => new Promise<number>((done) => view.requestAnimationFrame(done));
  // Let the landing settle, then count what changes with nothing arriving.
  for (let frame = 0; frame < 30; frame += 1) await nextFrame();
  let mutations = 0;
  const watcher = new view.MutationObserver((records) => (mutations += records.length));
  watcher.observe(doc.body, { subtree: true, childList: true, attributes: true, characterData: true });
  await new Promise((done) => view.setTimeout(done, 3_000));
  watcher.disconnect();
  const running = doc.getAnimations().filter((animation) => animation.playState === "running").length;
  const spans: number[] = [];
  const channel = new view.MessageChannel();
  for (let frame = 0; frame < 120; frame += 1) {
    const start = await nextFrame();
    scroller.scrollTop = Math.max(0, scroller.scrollTop - 24);
    await new Promise<void>((done) => {
      channel.port1.onmessage = () => done();
      channel.port2.postMessage(0);
    });
    spans.push(view.performance.now() - start);
  }
  spans.sort((a, b) => a - b);
  const at = (q: number) => spans[Math.min(spans.length - 1, Math.floor(q * spans.length))]!.toFixed(1);
  const result = `idle 3 s: ${mutations} DOM changes, ${running} running animations. Scroll 120 frames: p50 ${at(0.5)} ms, p95 ${at(0.95)} ms, max ${at(1)} ms`;
  doc.documentElement.dataset.unreadPerf = result;
  const note = doc.createElement("div");
  note.textContent = result;
  note.style.cssText =
    "position:fixed;top:8px;left:50%;transform:translateX(-50%);z-index:2147483647;padding:4px 10px;border-radius:6px;font:12px/1.4 -apple-system,system-ui;background:#000c;color:#fff;pointer-events:none";
  doc.body.append(note);
};

export default agentPaneEntry({
  id: "agent-pane.unread-marker",
  title: "Unread marker",
  area: "Agent pane",
  height: 640,
  widths: { narrow: 420, normal: 900, wide: 1600 },
  covers: ["agent-session/acpmux/conversation/SinceDivider.tsx", "agent-session/acpmux/VirtualTranscript.tsx#JumpUp"],
  // Jump up is off by default; `on` retains its exclusive display with Jump to latest.
  experiment: { definition: jumpUpButton, script: [{ name: "scroll to the middle", run: midChat }] },
  keywords: ["unread", "new since", "new messages", "jump to bottom", "banner"],
  variants: {
    "new-few": {
      note: 'A return with 3 new messages: "3 new messages" on the line under the person\'s last message (the shipped look, at the end of the next Worked for rule); the view opens there.',
      snapshot: fewNew,
      play: landed,
    },
    "new-many": {
      note: 'A return after a long run: "157 new messages"; the view lands at the line, the new part below.',
      snapshot: manyNew,
      play: landed,
    },
    "new-many-thin-line": {
      note: 'The thin line look (A): "157 new messages" muted at the center of the hairline, as the terminal chat draws it; no height.',
      snapshot: manyNew,
      play: landed,
      experiments: { [sinceLook.id]: "line" },
    },
    "after-user-message": {
      note: "The line straight after the person's own message (Leo's screenshot): what they asked, then where the replies they missed begin.",
      snapshot: afterUser,
      play: landed,
    },
    "recap-at-end": {
      note: "Leo, 2026-12-03: \"the recap thing and what's new line conflict\". The recap is the only news, at the chat's end: \"New\" sits over the card's top end, clear of its ×, and the card's ring is lit while the line shows.",
      snapshot: recapAtEnd,
      play: landed,
    },
    "recap-then-new": {
      note: 'The recap with new messages under it: "6 new messages" over the card\'s top end, clear of the ×; the messages follow the card.',
      snapshot: recapThenNew,
      play: landed,
    },
    "between-steers": {
      note: 'The place the person left falls between two of their steers: "8 new messages" goes on the turn\'s closest Worked for, not between the steers (Leo, 2026-11-29).',
      snapshot: betweenSteers,
      play: landed,
    },
    "after-tool-run": {
      note: "The line after a tool run the person saw: the new part starts with the next run, the count says how many replies followed.",
      snapshot: afterTool,
      play: landed,
    },
    "banner-off": {
      note: "Chosen (the default): no banner and no Jump up; only the New line in the transcript, as Codex.",
      snapshot,
      play: atLatest(),
    },
    "banner-expanded": {
      note: "Expanded (Settings > Unread Banner): the banner at the top left reads the line's count (9 new messages) since the time, with Mark read.",
      snapshot,
      play: atLatest({ "agentPane.display.unreadBanner": "expanded" }),
    },
    "banner-collapsed": {
      note: "Collapsed (the chevron, kept as the setting): a small pill with the arrow and the count; still jumps.",
      snapshot,
      play: atLatest({ "agentPane.display.unreadBanner": "collapsed" }),
    },
    "jump-pair": {
      note: 'Mid-chat: Jump to latest alone; Jump up never stacks on it (Leo, 2026-11-12: "a bit extra").',
      snapshot,
      play: midChat,
    },
    "jump-back": {
      note: "After Jump up: the view is at the line and Jump to latest takes over; Esc goes back.",
      snapshot,
      play: jumpedUp,
      // Jump up draws only in the pair looks; the default is Jump to latest alone (jumpPair.experiment.ts).
      experiments: { [jumpUpButton.id]: "on", [jumpPairLook.id]: "frosted" },
    },
    "line-in-view": {
      note: "The banner pressed: the New line over the gap (no height, its recap under it), the banner gone.",
      snapshot,
      play: lineInView,
    },
    "with-session-info": {
      note: "Session Info pushes at the end edge; the banner keeps to the column's start: no overlap.",
      snapshot,
      play: sessionInfo,
    },
    "bar-quiet": barArm("quiet"),
    "bar-labeled": barArm("labeled"),
    "bar-count": barArm("count"),
    "bar-pill": barArm("pill"),
    "bar-current": barArm("current"),
    arrivals: {
      note: 'Up at the bar while 3 replies arrive below: the view never moves, and Jump to latest says "3 new messages" (the quiet arm).',
      snapshot: fewNew,
      play: arrivals,
      experiments: { [unreadBarLook.id]: "quiet" },
    },
    perf: {
      note: "Measured in the stage's webview: DOM changes and running animations over 3 idle seconds, and per-frame time of a 120-frame scroll (p50, p95, max), on a 157-message return (the quiet arm).",
      snapshot: manyNew,
      play: perf,
      experiments: { [unreadBarLook.id]: "quiet" },
    },
    "perf-current": {
      note: "The same measurement with today's bar, for the before number.",
      snapshot: manyNew,
      play: perf,
      experiments: { [unreadBarLook.id]: "current" },
    },
    "image-background": {
      note: "Over a background image: the glass banner and the accent line, all from the theme's tokens.",
      snapshot,
      play: imageBackground,
    },
  },
});
