// l10n-allow-file: gallery fixtures (a coordinator's prompts, notices and replies), not shipped UI.
// Where program notices go: a design question, not a shipped look. Leo, 2026-11-22 12:23Z, on a
// coordinator's chat where, after a finished turn, "Background task finished: Wait for both PRs' CI to
// go green", a thinking row and a glaeda-land notice sat loose and unfolded over "Sending message to
// a9f9987b… 6s": "oh, that's weird. the notices/etc, they dont properly fold in when your turn ends.
// reasonably, but... it doesn't work well. i dont know if we necessarily even want to display some of
// these in the transcript then? maybe the composer hat can deal with it. / we've sent a bunch of lanes
// out but... i think we can defo start questioning what even deserves to be part of the "tool call in
// the transcript" family".
//
// The same stretch three ways, each running (the notice's turn still sending) and ended:
//   today:  the stretch as acpmux records it, replayed through the pane's own client (fixtures/recording.ts).
//   hat:    the notices leave the transcript; the composer hat says "2 notices" and names them; the
//           turns show only what the agent did. A prototype: the hat row is drawn by the gallery's play.
//   quiet:  each notice is one muted line at the start of the turn it started, the turn's first entry,
//           and folds into its "Worked for" with the work, as another agent's message already does.
// Synthetic: names and PR numbers follow Leo's screenshot; no recorded events.
import { agentPaneEntry, type AgentPaneVariant } from "../../../gallery/format";
import { activity, assistant, chat, summary, thought, tool, user } from "../../../gallery/fixtures/acpmux";
import type { Play } from "../../../gallery/play";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { call, recordingOf, say, type GalleryStep } from "./turnGapEarlyFoldEvents";

const CHAT = "gallery-notice-placement";
const update = (fields: Record<string, unknown>) => ({ method: "session/update", params: { update: fields } });
const think = (text: string): GalleryStep => [
  "in",
  "agent_thought_chunk",
  update({ sessionUpdate: "agent_thought_chunk", content: { type: "text", text } }),
];
const sending = (id: string, to: string, status = "in_progress"): GalleryStep => [
  "in",
  "tool_call",
  update({
    sessionUpdate: "tool_call",
    toolCallId: id,
    title: `acpmux send ${to}`,
    kind: "execute",
    status,
    rawInput: { command: `acpmux send ${to} 'Both PRs trace back to a9f9987; rebase on main and re-run.'` },
  }),
];

const BG_TITLE = "Background command finished: Wait for both PRs' CI to go green (exit 0)";
const GLAEDA =
  "[notice from glaeda-land on huge-blue · WARN] glaeda land: https://github.com/manaflow-ai/glaeda/pull/36 stopped: head_moved: the head is no longer the commit the land was requested at";
const THOUGHT =
  "Checks on hq#18421 are failing: four of them. lw#8159 is clean. Both trace back to a9f9987, the landing helper's base.";
const REPLY =
  "I've given this to the helper already auditing icons. It's doing two things: the history of the diamonds on session and subagent rows, and mockups of four options side by side, in every theme and background.";

/// acpmux's notice that a background command ended (bgDoneNotice.ts): it opens a turn of its own.
const bgDone: GalleryStep = [
  "mux",
  "user_message",
  {
    text: `[notice from acpmux] ${BG_TITLE}`,
    promptId: "bg-done-bg-d2a30d8f3ac1",
    turnId: "t2",
    client: "acpmux",
    _meta: {
      provenance: {
        kind: "notice",
        from: "fromAgent",
        fromName: "acpmux",
        display: "line",
        bgTaskId: "bg-d2a30d8f3ac1",
        bgTaskDescription: "Wait for both PRs' CI to go green",
        notice: { sender: "acpmux", severity: "info", title: BG_TITLE },
      },
    },
  },
];
/// acpmux's inbox notice carrying glaeda-land's WARN (inboxNotice.ts): it opens a turn of its own too.
const inbox: GalleryStep = [
  "mux",
  "user_message",
  {
    text: `[inbox] New messages from other agents in 1 thread.\n- [blocker] 1 new in "pr/manaflow-ai/glaeda/36" from glaeda-land: ${GLAEDA} (thread topic:pr/manaflow-ai/glaeda/36)`,
    promptId: "inbox-notice-1",
    turnId: "t3",
    client: "acpmux",
    _meta: {
      provenance: {
        kind: "inbox_notice",
        noticeId: "inbox-notice-1",
        threads: [
          {
            threadId: "topic:pr/manaflow-ai/glaeda/36",
            label: '"pr/manaflow-ai/glaeda/36"',
            new: 1,
            from: ["glaeda-land"],
            blocker: true,
            severity: "warn",
            preview: GLAEDA,
            promptIds: ["p-glaeda-1"],
            messages: [
              {
                from: "glaeda-land",
                text: GLAEDA,
                notice: { sender: "glaeda-land", severity: "warn", title: GLAEDA.slice(48) },
              },
            ],
          },
        ],
      },
    },
  },
];

/// Leo's 12:23Z stretch as acpmux records it: a finished turn, the background finish's turn (a thought
/// and a send), then glaeda-land's notice's turn, still sending (`ended`: it replied and ended).
const todaySteps = (ended: boolean): GalleryStep[] => [
  ["mux", "user_message", { text: "Who added the diamonds to session rows? Mock the options.", turnId: "t1" }],
  ["mux", "turn_started", { turnId: "t1" }],
  call("s1", "acpmux send icon-audit", "execute", { command: "acpmux send icon-audit 'History and 4 mockups.'" }),
  say(REPLY),
  ["mux", "turn_result", { turnId: "t1", status: "completed" }],
  bgDone,
  ["mux", "turn_started", { turnId: "t2", promptId: "bg-done-bg-d2a30d8f3ac1" }],
  think(THOUGHT),
  sending("s2", "a9f9987b", "completed"),
  say("I sent both PRs to the helper that owns them."),
  ["mux", "turn_result", { turnId: "t2", status: "completed", promptId: "bg-done-bg-d2a30d8f3ac1" }],
  inbox,
  ["mux", "turn_started", { turnId: "t3", promptId: "inbox-notice-1" }],
  ["mux", "status", { status: "running" }],
  sending("s3", "a9f9987b", ended ? "completed" : "in_progress"),
  ...(ended
    ? ([
        say("Nothing new for you: glaeda#36 got a new commit after its land was asked; the helper re-requests it."),
        ["mux", "turn_result", { turnId: "t3", status: "completed" }],
        ["mux", "status", { status: "ready" }],
      ] as GalleryStep[])
    : []),
];

const run = (title: string, command: string, status = "completed"): AcpmuxActivity =>
  tool(title, "execute", status, { command, ...(status === "completed" && { output: "ok\n", exitCode: 0 }) });
const sendRun = (status = "completed") =>
  run("Sending message to a9f9987b", "acpmux send a9f9987b 'Both PRs trace back to a9f9987.'", status);

/// The turns before the notices, as rows.
const before = (): AcpmuxRow[] => [
  user("Who added the diamonds to session rows? Mock the options.", 6),
  activity([run("Sent to icon-audit", "acpmux send icon-audit 'History and 4 mockups.'")], 5.9),
  assistant(REPLY, 5.8),
  summary(5.7, { status: "completed", durationMs: 29_000, toolCount: 1 }),
];

/// A notice as one muted line that opens its turn and folds into that turn's Worked for (turns.ts
/// `foldsPrompt`, as another agent's message does): the program's own words, one line.
const noticeLine = (name: string, title: string, minutes: number, severity: "info" | "warn" = "info"): AcpmuxRow =>
  user(title, minutes, {
    untyped: true,
    incoming: {
      kind: "message",
      message: { name, sessionId: name, text: title, raw: title, notice: { sender: name, severity, title } },
    } as unknown as AcpmuxRow["incoming"],
  });

/// `quiet`: the two notice turns, each opened by its notice line; the second still sending unless `ended`.
const quietRows = (ended: boolean): AcpmuxRow[] => [
  ...before(),
  noticeLine("acpmux", "Background task finished: Wait for both PRs' CI to go green", 3),
  activity([thought(THOUGHT), sendRun()], 2.9),
  assistant("I sent both PRs to the helper that owns them.", 2.8),
  summary(2.7, { status: "completed", durationMs: 13_000, toolCount: 1 }),
  noticeLine("glaeda-land", "glaeda land stopped on glaeda#36: its head moved", 1, "warn"),
  activity([sendRun(ended ? "completed" : "in_progress")], 0.9),
  ...(ended
    ? [
        assistant(
          "Nothing new for you: glaeda#36 got a new commit after its land was asked; the helper re-requests it.",
          0.8,
        ),
        summary(0.7, { status: "completed", durationMs: 7_000, toolCount: 1 }),
      ]
    : []),
];

/// `hat`: only what the agent did; each notice's turn reads as the agent's own work.
const hatRows = (ended: boolean): AcpmuxRow[] => [
  ...before(),
  activity([thought(THOUGHT), sendRun()], 2.9),
  assistant("I sent both PRs to the helper that owns them.", 2.8),
  summary(2.7, { status: "completed", durationMs: 13_000, toolCount: 1 }),
  activity([sendRun(ended ? "completed" : "in_progress")], 0.9),
  ...(ended
    ? [
        assistant(
          "Nothing new for you: glaeda#36 got a new commit after its land was asked; the helper re-requests it.",
          0.8,
        ),
        summary(0.7, { status: "completed", durationMs: 7_000, toolCount: 1 }),
      ]
    : []),
];

/// The composer hat's notices row (prototype): a count and the notices' names, above the composer, in
/// the hat's own type and color; a click would list them. Drawn by the play, as no product code has it.
const hatNotices: Play = async (ctx) => {
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-composer") !== null, { capMs: 10_000 });
  const composer = ctx.document.querySelector<HTMLElement>(".acpmux-composer")!;
  if (ctx.document.querySelector("[data-proto-hat]")) return;
  const hat = ctx.document.createElement("div");
  hat.dataset.protoHat = "";
  hat.style.cssText = [
    "display:flex",
    "align-items:center",
    "gap:8px",
    "margin:0 12px 6px",
    "padding:4px 10px",
    "border-radius:10px",
    "font:12px/18px var(--cv-font, -apple-system, system-ui)",
    "color:var(--cv-muted, color-mix(in srgb, currentColor 60%, transparent))",
    "background:color-mix(in srgb, currentColor 6%, transparent)",
    "white-space:nowrap",
    "overflow:hidden",
  ].join(";");
  const count = ctx.document.createElement("span");
  count.textContent = "2 notices";
  count.style.cssText = "font-weight:600;color:var(--cv-fg, currentColor)";
  const names = ctx.document.createElement("span");
  names.textContent = "Background task finished: CI green · glaeda-land: land stopped on glaeda#36";
  names.style.cssText = "overflow:hidden;text-overflow:ellipsis";
  hat.append(count, names);
  composer.parentElement!.insertBefore(hat, composer);
};

/// Opens every closed "Worked for" line, so the folded notice line shows.
const openWorked: Play = async (ctx) => {
  for (const line of ctx.document.querySelectorAll<HTMLElement>('.cv-worked[aria-expanded="false"]')) line.click();
  await ctx.waitFor(() => !ctx.document.querySelector('.cv-worked[aria-expanded="false"]'), { capMs: 10_000 });
};

const variant = (note: string, rows: AcpmuxRow[], working: boolean, play?: Play): AgentPaneVariant => ({
  note,
  snapshot: chat(rows, { title: "claude-sr2-coord", ...(working && { isWorking: true }) }),
  ...(play && { play }),
});
const today = (ended: boolean): AgentPaneVariant => ({
  note: ended
    ? "Today, the notice's turn ended: the background finish's line with its turn's rows loose under it, glaeda-land's notice folded into its Worked for."
    : "Today (Leo's 12:23Z): the background finish's line, its thought and send loose, glaeda-land's notice, then the send it started, running.",
  snapshot: chat([], { title: "claude-sr2-coord", ...(!ended && { isWorking: true }) }),
  recording: recordingOf(CHAT, todaySteps(ended)),
});

export default agentPaneEntry({
  id: "agent-pane.notice-placement",
  title: "Where program notices go: transcript, composer hat, or a quiet line",
  area: "Agent pane",
  height: 560,
  widths: { narrow: 520, normal: 760, wide: 900 },
  covers: ["agent-session/acpmux/conversation/bgDoneNotice.ts", "agent-session/acpmux/conversation/inboxNotice.ts"],
  keywords: ["notice", "background task finished", "glaeda-land", "composer hat", "inbox", "fold"],
  variants: {
    "today-running": today(false),
    "today-ended": today(true),
    "hat-running": variant(
      'Notices in the composer hat (prototype): "2 notices" and their names above the composer; the transcript holds only what the agent did.',
      hatRows(false),
      true,
      hatNotices,
    ),
    "hat-ended": variant("The same, the turn ended.", hatRows(true), false, hatNotices),
    "quiet-running": variant(
      "Each notice one muted line opening the turn it started; the running turn's line stays in sight.",
      quietRows(false),
      true,
    ),
    "quiet-ended": variant(
      "The same, ended: each notice folds into its turn's Worked for as its first entry.",
      quietRows(true),
      false,
    ),
    "quiet-ended-opened": variant(
      "Ended, Worked for opened: the notice line first, then the turn's work, on the tool rows' pitch.",
      quietRows(true),
      false,
      openWorked,
    ),
  },
});
