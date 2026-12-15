// l10n-allow-file: gallery fixtures (sample prompts, replies and documents), not shipped UI.
// The side preview panel (ArtifactPanel.tsx, cx-ncc.63): a reply's HTML, SVG or Markdown fence has
// Open preview in its code card header (OpenPreview.tsx); the panel opens beside the chat with
// Preview and Code. Off the bundled pane there is no render frame, so HTML shows Code only. A document
// the chat rewrote (same kind and title) steps between its versions in the header (cx-ncc.64).
import { agentPaneEntry } from "../../../gallery/format";
import { activity, assistant, chat, summary, tool, user } from "../../../gallery/fixtures/acpmux";
import type { PlayContext } from "../../../gallery/play";

const fence = (lang: string, code: string) => "```" + lang + "\n" + code + "\n```";

const notes = `# Uploader retry

Uploads now retry **three times**, doubling from 200 ms.

| Failure | Retried |
| --- | --- |
| 5xx | yes |
| Timeout | yes |
| 4xx | no |

- Backoff caps at 1.6 s.
- A cancelled upload never retries.`;

const page = `<!doctype html>
<html>
  <body style="font-family: system-ui; padding: 24px">
    <h2>Pro plan</h2>
    <p>$20 a month, billed yearly.</p>
    <button style="padding: 8px 14px; border-radius: 8px">Upgrade</button>
  </body>
</html>`;

const reply = (prompt: string, text: string) =>
  chat([user(prompt, 6), assistant(text, 5), summary(5, { status: "completed", durationMs: 21_000 })]);

const open = async (ctx: PlayContext) => {
  await ctx.waitFor(() => ctx.document.querySelector('button[aria-label="Open preview"]'));
  await ctx.click({ role: "button", name: "Open preview" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-artifact"));
};

const notesV1 = `# Uploader retry

Uploads now retry, doubling from 200 ms.`;

const notesV2 = `# Uploader retry

Uploads now retry **three times**, doubling from 200 ms.

- Backoff caps at 1.6 s.`;

const liveReply = (text: string, version: number, streaming = true) =>
  chat([
    user("Update the release notes while I read the preview", 1),
    assistant(`${fence("markdown", text)}\n`, 0, { id: "artifact-live", version, streaming }),
  ]);
const liveChecks = {
  layoutShiftMax: {
    value: 0.3,
    reason:
      "Opening the shared side preview intentionally narrows and moves the transcript/composer; this fixture compares the subsequent document rewrite.",
  },
};
const live = (finish = false) => ({
  checks: liveChecks,
  note: finish
    ? "The preview follows the same source through turn completion."
    : "A live rewrite updates the already-open preview; no close/reopen.",
  snapshot: liveReply(notesV1, 1),
  play: async (ctx: PlayContext) => {
    await open(ctx);
    const page = ctx.document.defaultView as Window;
    // The rewrite is the reply streaming on (and, for `finish`, its last chunk landing): the last row
    // grows at the transcript's end, a stream append the play causes through the bridge.
    const streaming = ctx.declare("stream-append");
    page.cmuxAcpmuxBridge?.receive(liveReply(notesV2, 2, !finish));
    await ctx.waitFor(() =>
      [...ctx.document.querySelectorAll(".cv-codeblock")].some((node) => node.textContent?.includes("Backoff caps")),
    );
    streaming();
  },
});

const counters = [1, 2, 3].map(
  (version) => `<title>Counter</title>
<h1>Counter</h1><p>Revision ${version}: add ${version} per click.</p>
<button onclick="this.textContent = Number(this.textContent) + ${version}">0</button>`,
);
const counterChat = chat(
  counters.flatMap((code, index) => [
    user(`Revise the counter, version ${index + 1}`, 12 - index * 3),
    assistant(fence("html", code), 11 - index * 3),
    summary(11 - index * 3, { status: "completed", durationMs: 3000 }),
  ]),
);
const counterVersion = (index: number) => ({
  note: `Interactive HTML revision ${index + 1} of 3; Run explicitly enables scripts.`,
  snapshot: counterChat,
  play: async (ctx: PlayContext) => {
    await open(ctx);
    for (let step = 0; step < index; step++) await ctx.click({ role: "button", name: "Next version" });
    await ctx.click({ role: "button", name: "Run" });
    await ctx.waitFor(() => ctx.document.querySelector(".acpmux-artifact-frame"));
  },
});

// A finished edit to counter.html (artifactWrites.ts): Gemini's replace and OpenCode's edit record the
// whole old and new file, which opens; Claude Code's Edit records only its replacement, which never does.
const editChat = (harness: string, name: string, fields: Parameters<typeof tool>[3]) =>
  chat(
    [
      user("Make the counter add 2 per click", 6),
      activity([tool(name, "edit", "completed", fields)], 5),
      summary(5, { status: "completed" }),
    ],
    { harness },
  );
const counterPage = (step: number) => `<!doctype html>
<html>
  <body style="font-family: system-ui; padding: 24px">
    <h1>Counter</h1><p>Adds ${step} per click.</p>
    <button onclick="this.textContent = Number(this.textContent) + ${step}">0</button>
  </body>
</html>`;
const expand = async (ctx: PlayContext) => {
  await ctx.click({ role: "button", name: "Worked for 42s" });
};
const editVariants = {
  "edit-complete": {
    note: "OpenCode's finished edit records the whole file: Open sits under the row.",
    snapshot: editChat("opencode", "edit", {
      inputSummary: JSON.stringify({ filePath: "counter.html", oldString: "Adds 1", newString: "Adds 2" }),
      diffs: [{ path: "counter.html", oldText: counterPage(1), newText: counterPage(2) }],
    }),
    play: expand,
  },
  "replace-complete": {
    note: "Gemini's finished replace records the whole file: Open sits under the row.",
    snapshot: editChat("gemini", "replace", {
      inputSummary: JSON.stringify({ file_path: "counter.html", old_string: "Adds 1", new_string: "Adds 2" }),
      diffs: [{ path: "counter.html", oldText: counterPage(1), newText: counterPage(2) }],
    }),
    play: expand,
  },
  "edit-complete-open": {
    note: "Open on OpenCode's finished edit shows the whole edited page.",
    snapshot: editChat("opencode", "edit", {
      inputSummary: JSON.stringify({ filePath: "counter.html", oldString: "Adds 1", newString: "Adds 2" }),
      diffs: [{ path: "counter.html", oldText: counterPage(1), newText: counterPage(2) }],
    }),
    play: async (ctx: PlayContext) => {
      await expand(ctx);
      await open(ctx);
      await ctx.click({ role: "button", name: "Run" });
    },
  },
  "edit-snippet": {
    note: "Claude Code's Edit records only its replacement, not the page: no Open.",
    snapshot: editChat("claude", "Edit counter.html", {
      inputSummary: JSON.stringify({ file_path: "counter.html", old_string: "Adds 1", new_string: "Adds 2" }),
      diffs: [{ path: "counter.html", oldText: "<p>Adds 1 per click.</p>", newText: "<p>Adds 2 per click.</p>" }],
    }),
    play: expand,
  },
};

// The panel's left edge is the split's divider (Leo, 2026-11-09: "there's this supposed divider-looking
// thing that I can't actually drag"). The shipped look draws it as a native split divider: the hairline
// at rest, a 2px focus-ring line on hover and while dragged (ui/SplitEdge). The two `edge-alt-*`
// variants are the looks it was picked over, drawn by a style the play adds: no line at rest (the edge
// shows only under the pointer, as Session Info's does), and a grip pill on the line.
const table = reply(
  "Compare the retry policies",
  `Here they are:\n\n| Failure | Retried | Backoff |\n| --- | --- | --- |\n| 5xx | yes | 200 ms, doubling |\n| Timeout | yes | 200 ms, doubling |\n| 4xx | no | none |`,
);
const openTable = async (ctx: PlayContext) => {
  await ctx.waitFor(() => ctx.document.querySelector('button[aria-label="Open table"]'));
  await ctx.click({ selector: 'button[aria-label="Open table"]' });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-artifact > .ui-split-edge"));
};
const edgeLook = (ctx: PlayContext, css: string) => {
  const style = ctx.document.createElement("style");
  style.textContent = css;
  ctx.document.head.append(style);
};
const edgeChecks = {
  layoutShiftMax: {
    value: 0.3,
    reason: "Opening the side panel narrows the chat beside it on purpose; a drag moves the split.",
  },
};
const edgeVariants = {
  "edge-rest": {
    note: "Shipped. A table opened beside the chat: the hairline between them is the split's divider, at rest.",
    checks: edgeChecks,
    snapshot: table,
    play: openTable,
  },
  "edge-hover": {
    note: "Shipped. Under the pointer the edge shows the resize cursor and a 2px line in the focus ring's color, as a native split divider does.",
    checks: edgeChecks,
    snapshot: table,
    play: async (ctx: PlayContext) => {
      await openTable(ctx);
      await ctx.hover({ selector: ".acpmux-artifact > .ui-split-edge" });
    },
  },
  "edge-dragging": {
    note: "Shipped. Mid-drag toward the chat: the panel, the chat and the composer move together each frame; the chat keeps 400px.",
    checks: edgeChecks,
    snapshot: table,
    play: async (ctx: PlayContext) => {
      await openTable(ctx);
      await ctx.pointer.down({ selector: ".acpmux-artifact > .ui-split-edge" });
      await ctx.pointer.move({ selector: ".acpmux-scroll" });
    },
  },
  "edge-saved": {
    note: "Shipped. A width dragged before (62% of the pane) opens again as it was left; a double-click on the edge puts the default back.",
    checks: edgeChecks,
    snapshot: table,
    play: async (ctx: PlayContext) => {
      ctx.document.defaultView?.localStorage.setItem("cmux.agentPane.artifact.share", "62");
      await openTable(ctx);
    },
  },
  "edge-alt-no-line": {
    note: "Not picked: no line at rest, the edge shows only under the pointer. The panel then reads as floating, not as a split.",
    checks: edgeChecks,
    snapshot: table,
    play: async (ctx: PlayContext) => {
      edgeLook(ctx, ".acpmux-artifact { box-shadow: none; }");
      await openTable(ctx);
      await ctx.hover({ selector: ".acpmux-artifact > .ui-split-edge" });
    },
  },
  "edge-alt-grip": {
    note: "Not picked: a grip pill on the line. Clear, but no other split in cmux draws one, so it reads as a different control.",
    checks: edgeChecks,
    snapshot: table,
    play: async (ctx: PlayContext) => {
      edgeLook(
        ctx,
        `.acpmux-artifact > .ui-split-edge::before { content: ""; position: absolute; top: 50%; left: 2px; width: 4px; height: 28px; margin-top: -14px; border-radius: 2px; background: var(--agent-muted); opacity: 0.6; }`,
      );
      await openTable(ctx);
    },
  },
};

export default agentPaneEntry({
  id: "agent-pane.artifact-panel",
  title: "Side preview panel",
  area: "Agent pane",
  height: 640,
  covers: [
    "agent-session/acpmux/conversation/ArtifactPanel.tsx",
    "agent-session/acpmux/conversation/artifactOutline.ts",
    "agent-session/acpmux/conversation/artifactPin.ts",
    "agent-session/acpmux/conversation/OpenPreview.tsx",
    "agent-session/acpmux/conversation/SessionArtifactShelf.tsx",
    "ui/SplitEdge.tsx",
  ],
  variants: {
    "live-stream": live(),
    "live-finished": live(true),
    "live-history": {
      ...live(),
      note: "Three saved versions remain available while the chosen live source updates.",
      snapshot: chat([
        assistant(fence("markdown", notes), 4),
        assistant(fence("markdown", notesV1), 3),
        assistant(fence("markdown", notesV2), 0, { id: "artifact-live", version: 2, streaming: true }),
      ]),
      play: open,
    },

    ...Object.fromEntries(
      [
        ["claude", "Write"],
        ["codex", "apply_patch"],
        ["pi", "write"],
        ["gemini", "write_file"],
      ].map(([harness, name]) => [
        `${harness}-write`,
        {
          snapshot: chat(
            [
              user("Write counter.html", 6),
              activity(
                [tool(name!, "edit", "completed", { diffs: [{ path: "counter.html", newText: counters[0]! }] })],
                5,
              ),
              summary(5, { status: "completed" }),
            ],
            { harness },
          ),
          play: async (ctx: PlayContext) => {
            await ctx.click({ role: "button", name: "Worked for 42s" });
            await open(ctx);
            await ctx.click({ role: "button", name: "Run" });
          },
        },
      ]),
    ),
    ...editVariants,
    ...edgeVariants,
    svg: {
      snapshot: reply(
        "Draw a circle",
        fence("svg", '<svg viewBox="0 0 100 100"><circle cx="50" cy="50" r="40" fill="seagreen"/></svg>'),
      ),
      play: open,
    },
    "interactive-v1": counterVersion(0),
    "interactive-v2": counterVersion(1),
    "interactive-v3": counterVersion(2),
    "jsx-fragment": {
      snapshot: reply(
        "Make a counter button",
        fence("jsx", '<button onClick={event => event.currentTarget.textContent = "1"}>0</button>'),
      ),
      play: async (ctx) => {
        await open(ctx);
        await ctx.click({ role: "button", name: "Run" });
      },
    },
    jsx: {
      note: "Offline React hooks in an isolated JSX artifact, after Run.",
      snapshot: reply(
        "Build a React counter",
        fence(
          "jsx",
          'import { useState } from "react"; export default function Counter() { const [n, setN] = useState(0); return <button onClick={() => setN(n + 1)}>Count {n}</button>; }',
        ),
      ),
      play: async (ctx) => {
        await open(ctx);
        await ctx.click({ role: "button", name: "Run" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-artifact-frame"));
      },
    },
    closed: {
      note: "A reply's Markdown fence: Open preview sits in its code card header.",
      snapshot: reply("Write release notes for the retry change", `Here they are:\n\n${fence("markdown", notes)}`),
    },
    markdown: {
      note: "The notes open beside the chat, rendered, with Code a tab away.",
      snapshot: reply("Write release notes for the retry change", `Here they are:\n\n${fence("markdown", notes)}`),
      play: open,
    },
    html: {
      note: "An HTML page: in the bundled pane it draws in the render frame; the gallery renders the same offline document.",
      snapshot: reply("Mock the Pro plan card", `A first pass:\n\n${fence("html", page)}`),
      play: open,
    },
    pinned: {
      note: "A person pins the preview and sees its owning conversation next to the document, with an explicit Unpin control.",
      snapshot: chat(
        [
          user("Write the retry review", 6),
          assistant(`The review is here:\n\n${fence("markdown", notes)}`, 5),
          summary(5, { status: "completed", durationMs: 21_000 }),
        ],
        { title: "Retry review" },
      ),
      play: async (ctx: PlayContext) => {
        await open(ctx);
        await ctx.click({ selector: '.acpmux-artifact-actions button[aria-label="Pin"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-artifact-source"));
      },
    },
    versions: {
      note: "The chat rewrote the notes: the panel opens on the first and steps to the rewrite with < 1/2 >.",
      snapshot: chat([
        user("Write release notes for the retry change", 9),
        assistant(`A first draft:\n\n${fence("markdown", notesV1)}`, 8),
        summary(8, { status: "completed", durationMs: 12_000 }),
        user("Add the failure table", 6),
        assistant(`Updated:\n\n${fence("markdown", notes)}`, 5),
        summary(5, { status: "completed", durationMs: 21_000 }),
      ]),
      play: open,
    },
    "chrome-outline-menu": {
      note: "Artifact viewer with Markdown TOC outline rail open and the glass overflow action menu open.",
      snapshot: chat([
        user("Write the cmux Artifacts architecture brief", 8),
        assistant(
          `Here is the architecture brief:

${fence(
  "markdown",
  `# cmux Artifacts Architecture

Persistent, versioned, session-scoped deliverables stored in \`acpmux\`.

## Storage Layer

Content-addressed blobs under \`<acpmux-home>/artifacts/blobs/<sha256>\` paired with atomic manifests.

### Asset Bundling

Local images referenced from \`/tmp\` are copied into the store so scratch cleanup never breaks a report.

## Viewer Chrome

The side panel provides version stepping, Preview/Code toggle, Reload, Markdown Outline, and a glass action menu.

### Export & Sharing

PDF export prints an inert, script-free snapshot.`,
)}`,
          7,
        ),
        summary(7, { status: "completed", durationMs: 18_000 }),
      ]),
      play: async (ctx: PlayContext) => {
        await open(ctx);
        await ctx.click({ role: "button", name: "Toggle outline" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-artifact-outline"));
        await ctx.click({ role: "button", name: "Artifact actions" });
        await ctx.waitFor(() => ctx.document.querySelector('[data-value="export-pdf"]'));
      },
    },
    "session-shelf": {
      note: "Session Artifact Shelf opened from the chat pane showing Markdown, HTML/React, and SVG deliverables.",
      snapshot: chat([
        user("Generate the architecture brief, interactive card, and system diagram", 12),
        assistant(
          `Created the architecture brief:

${fence("markdown", notes)}

Interactive card:

${fence("html", page)}

System diagram:

${fence("svg", '<svg viewBox="0 0 120 60"><rect x="4" y="4" width="112" height="52" rx="10" fill="#1e293b"/><text x="60" y="34" text-anchor="middle" fill="#e2e8f0" font-size="12">acpmux</text></svg>')}`,
          10,
        ),
        summary(10, { status: "completed", durationMs: 24_000 }),
      ]),
      play: async (ctx: PlayContext) => {
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-artifact-shelf-trigger"));
        await ctx.click({ selector: ".acpmux-artifact-shelf-trigger" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-artifact-shelf"));
      },
    },
  },
});
