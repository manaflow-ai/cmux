// l10n-allow-file: gallery fixtures (sample drafts and chats), not shipped UI.
// The composer's states (Composer.tsx, ComposerPickers.tsx, ComposerContext.tsx: the prompt,
// the mode and model chips, the location row, Send and Stop), through the pane's own inputs: the
// `ready` answer's draft and new-chat fields, and the snapshot.
import { agentPaneEntry, type AgentPaneVariant } from "../../gallery/format";
import { minutesAgo } from "../../gallery/clock";
import {
  assistant,
  CATALOG,
  chat,
  CWD,
  noChat,
  session,
  SESSION_ID,
  summary,
  user,
} from "../../gallery/fixtures/acpmux";
import type { PlayContext } from "../../gallery/play";
import type { MarkdownFieldElement } from "./MarkdownField";
import type { AcpmuxSnapshot } from "./model";
import type { SessionPullRequest } from "./sessionList";
import { composerStatePlays } from "./composerStatePlays";
import { extensionCommandsFrom } from "./composer/extensionCommands";
import { MOCK_COMPOSER_COMMANDS } from "../../apps/scene/panelsMock";
import { SCREEN_RECORDING_POSTER_JPEG } from "../../gallery/fixtures/videoPoster";
import { LOGIN_TESTS_MP4 } from "../../gallery/fixtures/toolImages";
import { parseProbes, pickFrameTimes } from "./composer/videoFramePick";
import { COMPOSER_MD, MODEL_PICKER, PLUS_PICKER } from "./composerSelectors";
import { MODEL_PICKER_STYLE_KEY } from "./chatDisplay";

/// A screen recording on the Desktop, as the host's `video.info` reads it (AgentPaneVideoInfo.swift).
const VIDEO_PATH = "/Users/dev/Desktop/Screen Recording 2026-10-25 at 10.42.13.mov";
/// Where Record Screen… keeps a recording (AgentPaneCapture.recordingsFolder).
const RECORDING_PATH = "/Users/dev/Movies/cmux/Screen Recording 2026-11-10 10.02.11.mov";
const VIDEO_INFO = {
  durationMs: 42_400,
  width: 1920,
  height: 1080,
  poster: `data:image/jpeg;base64,${SCREEN_RECORDING_POSTER_JPEG}`,
  frames: [5300, 15900, 26500, 37100].map((atMs) => ({ atMs, data: SCREEN_RECORDING_POSTER_JPEG })),
  // Its gray probes (24×24 cells, two a second up to 48): an editor, a terminal from 12 s, a browser
  // from 30 s, so the scene pick (composer/videoFramePick.ts) finds two cuts.
  probes: Array.from({ length: 48 }, (_, index) => {
    const atMs = Math.round(((index + 0.5) * 42_400) / 48);
    const gray = atMs < 12_000 ? 40 : atMs < 30_000 ? 200 : 120;
    return { atMs, cells: btoa(String.fromCharCode(...new Uint8Array(24 * 24).fill(gray))) };
  }),
};
/// The host's `video.frames` answer for the times the page picks from those probes (1280 px in the
/// app; the poster stands in for each here).
const VIDEO_FRAMES = {
  frames: pickFrameTimes(VIDEO_INFO.durationMs, parseProbes(VIDEO_INFO) ?? []).map(({ atMs }) => ({
    atMs,
    data: SCREEN_RECORDING_POSTER_JPEG,
  })),
};

/// Drops a screenshot and the screen recording on the composer, as Finder does (Leo's capture).
function dropScreenshotAndVideo(ctx: PlayContext) {
  const view = ctx.document.defaultView!;
  const png = Uint8Array.from(
    atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="),
    (char) => char.charCodeAt(0),
  );
  const files = [
    new view.File([png], "Screenshot.png", { type: "image/png" }),
    new view.File([new Uint8Array([0, 0, 0, 0x14, 0x66, 0x74, 0x79, 0x70])], VIDEO_PATH.split("/").pop()!, {
      type: "video/quicktime",
    }),
  ];
  const drop = new view.Event("drop", { bubbles: true, cancelable: true });
  Object.defineProperty(drop, "dataTransfer", { value: { files, types: ["Files"] } });
  ctx.find({ selector: ".acpmux-md" }).dispatchEvent(drop);
}

/// The `attachments-placement` scenes (ask-bdaa08fba5): a screen recording, a screenshot and a file
/// dropped together at the caret after `draft`, in the view `view`, as Leo's capture had them (the
/// recording above the text, the screenshot in a second row). Each kind lands in the same one place.
const MIXED_PATHS = ["/Users/dev/Desktop/Screenshot.png", VIDEO_PATH, "/Users/dev/Desktop/crash-report.zip"];
const MIXED_NATIVE = {
  "chat.attach.dropped": { items: MIXED_PATHS.map((path) => ({ path, folder: false })) },
  "video.info": VIDEO_INFO,
  "video.frames": VIDEO_FRAMES,
};
async function dropMixedKinds(ctx: PlayContext, view: "inline" | "strip", caret?: number) {
  const window = ctx.document.defaultView!;
  window.cmuxAcpmuxComposer?.({ attachmentView: view });
  const field = ctx.find({ selector: ".acpmux-md-field" }) as MarkdownFieldElement;
  if (caret !== undefined) field.acpmuxMarkdownField!.setCaret(caret);
  const png = Uint8Array.from(
    atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="),
    (char) => char.charCodeAt(0),
  );
  const files = [
    new window.File([png], "Screenshot.png", { type: "image/png" }),
    new window.File([new Uint8Array([0, 0, 0, 0x14, 0x66, 0x74, 0x79, 0x70])], VIDEO_PATH.split("/").pop()!, {
      type: "video/quicktime",
    }),
    new window.File([new Uint8Array([0x50, 0x4b, 3, 4])], "crash-report.zip", { type: "application/zip" }),
  ];
  const drop = new window.Event("drop", { bubbles: true, cancelable: true });
  Object.defineProperty(drop, "dataTransfer", { value: { files, types: ["Files"] } });
  ctx.find({ selector: ".acpmux-md" }).dispatchEvent(drop);
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-video img"));
  const inText = ctx.document.querySelectorAll(".acpmux-md [data-inline-attachment] .acpmux-attachment").length;
  const inStrip = ctx.document.querySelectorAll(".acpmux-attachments .acpmux-attachment").length;
  // One place for every kind: all three in the text, or all three in the row at the top.
  if (view === "inline" ? inText !== 3 || inStrip !== 0 : inStrip !== 3)
    throw new Error(`every attachment in one place (${view}): ${inText} in the text, ${inStrip} in the strip`);
}

/// The `attachment-inline-reorder` scenes: two screenshots, 1 (blue) and 2 (amber), pasted side by
/// side at the end of the prompt's text.
async function pasteTwoScreenshots(ctx: PlayContext) {
  const view = ctx.document.defaultView!;
  view.cmuxAcpmuxComposer?.({ attachmentView: "inline" });
  const files = await Promise.all(
    ["#5b8def", "#e0a84f"].map(async (color, index) => {
      const canvas = ctx.document.createElement("canvas");
      canvas.width = 480;
      canvas.height = 300;
      const drawing = canvas.getContext("2d")!;
      drawing.fillStyle = color;
      drawing.fillRect(0, 0, 480, 300);
      drawing.fillStyle = "white";
      drawing.font = "160px system-ui";
      drawing.fillText(String(index + 1), 200, 210);
      const blob = await new Promise<Blob>((resolve) => canvas.toBlob((png) => resolve(png!), "image/png"));
      return new view.File([blob], `Screenshot ${index + 1}.png`, { type: "image/png" });
    }),
  );
  const field = ctx.find({ selector: ".acpmux-md-field" }) as MarkdownFieldElement;
  field.acpmuxMarkdownField!.setCaret("Which layout reads better?".length);
  const paste = new view.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(paste, "clipboardData", { value: { files, types: ["Files"], getData: () => "" } });
  ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
  await ctx.waitFor(() => ctx.document.querySelectorAll(".acpmux-md [data-inline-attachment] img").length === 2);
}

/// The `attachment-inline-caret` scene: a screenshot pasted between "Compare this" and "with".
async function pasteComparison(ctx: PlayContext) {
  const view = ctx.document.defaultView!;
  view.cmuxAcpmuxComposer?.({ attachmentView: "inline" });
  const field = ctx.find({ selector: ".acpmux-md-field" }) as MarkdownFieldElement;
  const handle = field.acpmuxMarkdownField!;
  handle.setCaret(13);
  const canvas = ctx.document.createElement("canvas");
  canvas.width = 320;
  canvas.height = 180;
  const drawing = canvas.getContext("2d")!;
  drawing.fillStyle = "#5783b5";
  drawing.fillRect(0, 0, 320, 180);
  drawing.fillStyle = "white";
  drawing.font = "24px system-ui";
  drawing.fillText("Before and after", 36, 96);
  const blob = await new Promise<Blob>((resolve) => canvas.toBlob((value) => resolve(value!), "image/png"));
  const paste = new view.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(paste, "clipboardData", {
    value: {
      files: [new view.File([blob], "comparison.png", { type: "image/png" })],
      types: ["Files"],
      getData: () => "",
    },
  });
  ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-md-inline img"));
  // Inline view puts the pasted image in the text only, never also in the row over it (Leo,
  // 2026-11-27: "did we fix that inline + top isn't the thing that gets displayed when you select
  // inline?"). Two frames after it drew, so a late placeholder-to-chip swap is counted too.
  await new Promise((done) => view.requestAnimationFrame(() => view.requestAnimationFrame(done)));
  const inStrip = ctx.document.querySelectorAll(".acpmux-attachments .acpmux-attachment").length;
  if (inStrip !== 0) throw new Error(`inline view: the pasted image also drew in the strip (${inStrip})`);
}

// #38135: measure the real composer throughout a paste, including the asynchronous image read.
// Hold only these fixture images' worker requests, then release the original worker unchanged.
async function pasteCompactImages(ctx: PlayContext, count: number, draft: string) {
  const view = ctx.document.defaultView!;
  view.cmuxAcpmuxComposer?.({ attachmentView: "inline" });
  const field = ctx.find({ selector: ".acpmux-md-field" }) as MarkdownFieldElement;
  const editor = ctx.find({ selector: ".acpmux-md" });
  const box = ctx.find({ selector: ".acpmux-composer-box, .nt-composer" });
  if (draft) {
    await ctx.focus({ selector: ".acpmux-md" });
    await ctx.type(draft);
  }
  await ctx.waitFor(() => field.acpmuxMarkdownField!.value() === draft);
  const measure = () => ({
    field: field.getBoundingClientRect().height,
    box: box.getBoundingClientRect().height,
  });
  const before = measure();
  const sameHeight = (phase: string) => {
    const after = measure();
    for (const key of ["field", "box"] as const)
      if (Math.abs(after[key] - before[key]) > 1)
        throw new Error(`${phase}: ${key} grew from ${before[key]}px to ${after[key]}px after pasting an image`);
    return after;
  };
  const canvas = ctx.document.createElement("canvas");
  canvas.width = 320;
  canvas.height = 180;
  const paint = canvas.getContext("2d")!;
  const files: File[] = [];
  for (let i = 0; i < count; i++) {
    // Paste intake collapses identical image bytes even when their filenames differ.
    paint.fillStyle = i === 0 ? "#5783b5" : "#b58357";
    paint.fillRect(0, 0, canvas.width, canvas.height);
    const blob = await new Promise<Blob>((done) => canvas.toBlob((value) => done(value!), "image/png"));
    files.push(new view.File([blob], `compact-image-${i}.png`, { type: "image/png" }));
  }
  const held: Array<() => void> = [];
  const original = view.Worker.prototype.postMessage;
  view.Worker.prototype.postMessage = function (
    message: unknown,
    options?: StructuredSerializeOptions | Transferable[],
  ) {
    const post = original.bind(this);
    const send = () => (Array.isArray(options) ? post(message, options) : post(message, options));
    const job = message as { kind?: string; file?: File };
    if (job.kind === "prepare" && job.file?.name.startsWith("compact-image-")) held.push(send);
    else send();
  };
  try {
    field.acpmuxMarkdownField!.focus();
    field.acpmuxMarkdownField!.setCaret(editor.textContent?.length ?? 0);
    const paste = new view.Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(paste, "clipboardData", {
      value: { files, types: ["Files"], getData: () => "" },
    });
    editor.dispatchEvent(paste);
    // The bundled gallery has no image worker (composer/imagePool.ts starts one only in the app or the
    // Vite dev server), so the read runs on the page and nothing is held: measure the loading tiles
    // when they show, and the ready ones either way.
    const loadingTiles = () =>
      ctx.document.querySelectorAll('.acpmux-md-inline-chip[data-state="loading"]:not([data-sizing])').length;
    const readyImages = () => ctx.document.querySelectorAll('.acpmux-md-inline-chip[data-state="ready"] img').length;
    let loading: ReturnType<typeof measure> | undefined;
    await ctx.waitFor(() => {
      if (loadingTiles() === count) {
        loading = measure();
        return true;
      }
      return readyImages() === count;
    });
    if (loading) {
      for (const key of ["field", "box"] as const)
        if (Math.abs(loading[key] - before[key]) > 1)
          throw new Error(`loading: ${key} grew from ${before[key]}px to ${loading[key]}px after pasting an image`);
    }
    for (const send of held.splice(0)) send();
    await ctx.waitFor(() => readyImages() === count);
    await new Promise<void>((done) => view.requestAnimationFrame(() => view.requestAnimationFrame(() => done())));
    const ready = sameHeight("ready");
    editor.setAttribute("data-image-height-proof", JSON.stringify({ before, loading, ready }));
  } finally {
    view.Worker.prototype.postMessage = original;
    for (const send of held) send();
  }
}

// Claude desktop's box (Leo 2026-10-20): no Send until there is a draft, then Send comes in after the
// mic, which moves one slot left. The plays that start a draft from an empty prompt measure that move.
const SEND_ARRIVES = {
  layoutShiftMax: {
    value: 0.003,
    reason:
      "Send comes in after the mic with the draft's first letter, moving the mic one slot left. Clean Linux Chromium runs measure 0.0026 for this intentional one-slot move; 0.003 leaves only rounding headroom.",
  },
};

/// The one model button (Leo 2026-10-20: "Opus 5.5  Medium"): it names the model and its effort and
/// opens the one menu, whose Effort row opens the levels beside it.
const MODEL_BUTTON = { selector: MODEL_PICKER };
const MODEL_DETAIL = ".acpmux-model .acpmux-model-detail:not(.acpmux-fit-label)";

/** A right-click on a queued row's text: the row's menu (Steer, Edit message, side chat, queueing, moves, Delete). */
async function openQueuedRowMenu(ctx: PlayContext, id: string) {
  const text = ctx.find({ selector: `.acpmux-queued[data-prompt-id="${id}"] .acpmux-queued-text` });
  const box = text.getBoundingClientRect();
  text.dispatchEvent(
    new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: box.left + 40, clientY: box.top + 10 }),
  );
  await ctx.waitFor(() => ctx.document.querySelector('[role="menu"] [role="menuitem"]'));
}

/// Settings > Model Picker Style set to Menu (#58140): the scenes that read the compact model menu.
/// The default, List, opens the one shared columns picker every composer opens (#55848).
const MENU_PICKER = { [MODEL_PICKER_STYLE_KEY]: "menu" };

async function openModelMenu(ctx: PlayContext) {
  await ctx.click(MODEL_BUTTON);
  await ctx.waitFor(() => ctx.document.querySelector('.acpmux-quick-menu [role="menuitemradio"]'));
}

/// Opens the model menu, then its Effort submenu; resolves with the submenu's popup.
async function openEffortMenu(ctx: PlayContext): Promise<HTMLElement> {
  await openModelMenu(ctx);
  return openEffortSubmenu(ctx);
}

/// With the model menu open, resolves with the current model's effort levels: its side dropdown
/// beside the running row (#27948) when the row has one, else the Effort submenu, opened (pressing
/// the model button again would close the menu).
async function openEffortSubmenu(ctx: PlayContext): Promise<HTMLElement> {
  const RUNNING = ".acpmux-quick-model-effort[data-running] .acpmux-quick-effort-trigger";
  const side = () => ctx.document.querySelector<HTMLElement>(RUNNING) ?? undefined;
  const row = () =>
    [...ctx.document.querySelectorAll<HTMLElement>('.acpmux-quick-menu [role="menuitem"]')].find((item) =>
      item.textContent?.trim().startsWith("Effort"),
    );
  await ctx.waitFor(() => side() ?? row());
  if (side()) {
    await ctx.focus({ selector: RUNNING });
    await ctx.press("ArrowRight");
    let dropdown: HTMLElement | undefined;
    await ctx.waitFor(() => {
      dropdown = ctx.document.querySelector<HTMLElement>(".acpmux-quick-effort-menu") ?? undefined;
      return dropdown;
    });
    return dropdown!;
  }
  // A submenu row opens on hover or from the keyboard: Base UI's submenu trigger ignores a mouse
  // press while it opens on hover. Enter on the focused row opens it, as a keyboard user does.
  await ctx.focus({ role: "menuitem", name: /^Effort/ });
  await ctx.press("Enter");
  let levels: HTMLElement | undefined;
  await ctx.waitFor(() => {
    levels = [...ctx.document.querySelectorAll<HTMLElement>(".acpmux-quick-menu")].find(
      // The submenu is the quick menu with no submenu rows of its own (the main one has Effort's).
      (menu) => !menu.querySelector(".acpmux-quick-sub") && menu.querySelector('[role="menuitemradio"]') !== null,
    );
    return levels;
  });
  return levels!;
}

const working = [user("Add retries", 1), assistant("Reading the helper…", 0.5, { streaming: true })];
const historyPageB = user("B: update the retry helper", 6);
const historyPageC = user("C: add the 429 test", 3);
const historyPageRows = [
  historyPageB,
  assistant("Updated the helper.", 5),
  historyPageC,
  assistant("Added the test.", 2),
];
const historyPageOlderRows = [
  user("A: inspect the backoff path", 9),
  assistant("Inspected the path.", 8),
  ...historyPageRows,
];
// Three prompts waiting for the running turn.
const waiting = [
  { id: "q1", prompt: "Then add a test for the 429 path" },
  { id: "q2", prompt: "And update the README" },
  { id: "q3", prompt: "Run the whole suite" },
];

// A screenshot-like picture (a title bar, a sidebar and lines of text) in `hue`, as a data URL, so
// a queued prompt's thumbnails draw without acpmux.
const shot = (hue: number, width = 1440, height = 900) =>
  `data:image/svg+xml,${encodeURIComponent(
    `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}">` +
      `<rect width="100%" height="100%" fill="hsl(${hue} 30% 16%)"/>` +
      `<rect width="100%" height="7%" fill="hsl(${hue} 30% 26%)"/>` +
      `<rect width="22%" height="100%" fill="hsl(${hue} 30% 24%)"/>` +
      [0, 1, 2, 3, 4, 5]
        .map(
          (line) =>
            `<rect x="27%" y="${14 + line * 11}%" width="${30 + ((line * 37) % 40)}%" height="3%" fill="hsl(${hue} 70% 62%)"/>`,
        )
        .join("") +
      "</svg>",
  )}`;
// Another agent's message waiting behind the turn (Leo, 2026-10-21: it drew as the person's prompt).
const QUEUED_MESSAGE =
  "**Rebase onto #23738** before you push: it moves the queue rows.\n\n- `ComposerQueue.tsx` changes\n- the gallery cases too";
const QUEUED_LANE_REPORT = [
  "**cx3-s71-jank · lane report**",
  "",
  "| case | PR | result |",
  "|---|---:|---|",
  "| queue | [#24772](https://github.com/manaflow-ai/cmux/pull/24772) | green |",
  "| transcript | [compare](https://cmux.com/compare/agent-message-style) | review |",
  "",
  "See [https://github.com/manaflow-ai/cmux/actions](https://github.com/manaflow-ai/cmux/actions) for the run.",
  "Commit 4c656ea8f42e3d1b9a7c0e6f5d4c3b2a19081716 is the current head.",
  "The queued report keeps the table readable and shows its sender above the bubble.",
].join("\n");
// A prompt queued with two screenshots (Leo, 2026-10-21: "do queued messages have pics?").
const pictured = {
  id: "q1",
  prompt: "Why does the sidebar overlap the toolbar here?",
  images: [
    { id: "a".repeat(64), mimeType: "image/svg+xml", name: "sidebar.png", src: shot(220) },
    { id: "b".repeat(64), mimeType: "image/svg+xml", name: "image.png", src: shot(150, 2458, 1180) },
  ],
};

// Leo's message (2026-11-05): three screen recordings (8, 7 and 8 frames), queued behind a
// running turn. acpmux lists each video's frames as images; the card draws
// one tile per attachment, a video at its first frame with its length, in one row ("uh this was a
// weird preview idk i guess i accidentally queued?").
const recording = (name: string, seconds: number, count: number) => ({
  frames: Array.from({ length: count }, (_, at) => ({
    id: `${name}-${at}`.padEnd(64, "0"),
    mimeType: "image/jpeg",
    name: `${name} frame at 0:0${at}.0`,
    src: `data:image/jpeg;base64,${SCREEN_RECORDING_POSTER_JPEG}`,
  })),
  part: {
    kind: "file" as const,
    name,
    mimeType: "video/quicktime",
    video: {
      durationMs: seconds * 1000,
      width: 320,
      height: 180,
      poster: `data:image/jpeg;base64,${SCREEN_RECORDING_POSTER_JPEG}`,
      frames: Array.from({ length: count }, (_, at) => ({ atMs: at * 1000, data: SCREEN_RECORDING_POSTER_JPEG })),
    },
  },
});
const recordings = [
  recording("Screen Recording 2026-11-04 at 16.01.10.mov", 16, 8),
  recording("Screen Recording 2026-11-04 at 16.02.41.mov", 23, 7),
  recording("Screen Recording 2026-11-04 at 16.03.55.mov", 9, 8),
];
const withVideos = {
  id: "q1",
  prompt: "When I click and drag a workspace on the sidebar, it, like, briefly flickers for a bit.",
  images: recordings.flatMap((video) => video.frames),
  inlineParts: [
    {
      kind: "text" as const,
      text: "When I click and drag a workspace on the sidebar, it, like, briefly flickers for a bit.",
    },
    ...recordings.map((video) => video.part),
  ],
};

// A turn that took two steers, one the agent read and one it has not yet, and a prompt sent now
// to an agent that cannot steer (it goes on with the turn).
const steerMarks = () =>
  chat(
    [
      user("Add retries", 6),
      user("Use the cache dir, not tmp", 5, { steer: "landed" }),
      assistant("Using the cache dir now.", 4),
      user("Stop and fix the space thing first", 3, { continues: true }),
      assistant("Fixing the space handling…", 2),
      user("Also keep the old flag working", 1, { steer: "waiting", steerPromptId: "p-steer" }),
      assistant("Reading the flag parser…", 0.5, { streaming: true }),
    ],
    { isWorking: true },
  );

// Two steers the agent has not read yet, one after the other: each one's Send now leads its action
// row under the bubble, and the pair is as tall as two prompts.
const waitingSteers = () =>
  chat(
    [
      user("Add retries", 6),
      assistant("Adding retries to the fetch loop…", 3, { streaming: true }),
      user("Use the cache dir, not tmp", 1, { steer: "waiting", steerPromptId: "p-steer-1" }),
      user("Also keep the old flag working", 0.5, { steer: "waiting", steerPromptId: "p-steer-2" }),
    ],
    { isWorking: true },
  );

// One steer Claude has not read yet, in a Claude Code chat under its own family name (Leo's
// claude-sr2): it steers, so Send now and the X lead the steer's action row.
const waitingSteerSr2 = () => {
  const running = chat(
    [
      user("Add retries", 6),
      assistant("Adding retries to the fetch loop…", 3, { streaming: true }),
      user("Also keep the old flag working", 0.5, { steer: "waiting", steerPromptId: "p-steer" }),
    ],
    { isWorking: true },
  );
  return {
    ...running,
    summary: {
      ...running.summary!,
      harness: "claude-sr2",
      family: "claude-sr2",
      steering: true,
      backgroundsWork: true,
    },
  };
};

// A running turn of an agent that steers (Claude Code, Codex) or not (acpmux `steering`).
const steering = (steers: boolean) => {
  const running = chat(working, { isWorking: true });
  return { ...running, summary: { ...running.summary!, steering: steers } };
};

// Leo, 2026-11-03: "this looks kinda weird when i send now and there was a previously steered
// message". An earlier steer Claude has not read, and a prompt queued after it; Send now on the
// queued prompt makes it a steer under the same promptId, and the agent reads both at its next step.
const steerThenQueued = (sentNow: boolean) => {
  const rows = [
    user("Add retries", 6),
    assistant("Adding retries to the fetch loop…", 3, { streaming: true }),
    user("Use the cache dir, not tmp", 1, {
      id: "user-steer-earlier",
      steer: "waiting",
      steerPromptId: "p-steer-earlier",
    }),
  ];
  const queued = "Then add a test for the 429 path";
  const running = sentNow
    ? chat([...rows, user(queued, 0.2, { id: "user-steer-now", steer: "waiting", steerPromptId: "p-queued-now" })], {
        isWorking: true,
        newestOwnSteer: "user-steer-now",
      })
    : chat(rows, { isWorking: true, queue: [{ id: "p-queued-now", prompt: queued }] });
  // Its own chat: what its Send now covers is kept per chat for the page's life (cmux#32846).
  return {
    ...running,
    sessionId: "steer-send-now-queued",
    summary: {
      ...running.summary!,
      harness: "claude-sr2",
      family: "claude-sr2",
      steering: true,
      backgroundsWork: true,
    },
  };
};

// A new chat in CWD beside a recent chat there with a PR (the suggested prompt's source).
const suggesting = (pr: Pick<SessionPullRequest, "state" | "checks">) =>
  noChat(
    [
      session({
        sessionId: "older",
        title: "Retry failed uploads",
        cwd: CWD,
        updatedAt: Date.now() - 60 * 60 * 1000,
        turnCount: 6,
        pullRequest: { number: 4182, title: "Retry failed uploads with backoff", ...pr } as SessionPullRequest,
      }),
    ],
    { summary: { sessionId: "", cwd: CWD, harness: "claude", model: "claude-opus-5-5", effort: "high" } },
  );

// A chat started without a project lives in cmux's agent home, one UUID folder per chat.
const AGENT_HOME = "/Users/you/Library/Application Support/cmux/agent-home/6b16a112-289d-4467-9675-8e6feee99481";

const finished = [
  user("Add retries with backoff to the fetch helper", 10),
  assistant("Done: GETs retry, POSTs only with a policy.", 9),
  summary(9, { status: "completed" }),
];

// Chips a chat kept from a draft (`chat.draftAttachments.get`, keptAttachments.ts). A paste no longer
// makes these (a PDF or an image the engine cannot draw goes to the session as its file path,
// intakeFiles.ts), but a draft kept from before still brings them back.
const TWO_PAGE_PDF = `%PDF-1.4\n1 0 obj << /Type /Page >> endobj\n2 0 obj << /Type /Page >> endobj\n%%EOF`;
const KEPT_PDF = {
  id: "kept-pdf",
  kind: "document",
  name: "design-notes.pdf",
  mimeType: "application/pdf",
  size: TWO_PAGE_PDF.length,
  data: btoa(TWO_PAGE_PDF),
  pageCount: 2,
};
const KEPT_BROKEN_IMAGE = {
  id: "kept-broken-image",
  kind: "image",
  name: "image.png",
  mimeType: "image/png",
  size: 8,
  data: btoa(String.fromCharCode(0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4)),
};

/// Pastes files into the prompt as the browser does: a paste event whose clipboardData is a real
/// DataTransfer, so the prompt's paste handler can read it (getData) as it reads a person's paste.
function pasteFiles(ctx: PlayContext, files: File[]): void {
  const view = ctx.document.defaultView!;
  const data = new view.DataTransfer();
  for (const file of files) data.items.add(file);
  const paste = new view.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(paste, "clipboardData", { value: data });
  ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
}

// A side session `/btw` opened: the question and its answer, its composer replying in it.
const sideSession = (() => {
  const side = chat(
    [
      user("Why did the retry test flake?", 2),
      assistant("The backoff timer raced the mocked clock: the first retry waited 0 ms.", 1),
    ],
    { title: "Why did the retry test flake?", model: "claude-haiku-4-5" },
  );
  return { ...side, sessions: side.sessions.map((entry) => ({ ...entry, side: true })) };
})();
// A chat beside others, for the @ picker (Leo's Claude desktop screenshot, 2026-10-19): what
// `@proje` finds among chats, folders and the chat folder's files.
function mentionChat() {
  const base = chat(finished);
  return {
    ...base,
    sessions: [
      ...base.sessions,
      session({
        sessionId: "0cfd5322-a913-4e01-b71c-aaf0edfb4de8",
        title: "Resume: projects-70 coordinator (0cfd5322)",
        cwd: "/Users/you/Projects",
        updatedAt: minutesAgo(12),
      }),
      session({
        sessionId: "ccd31935-1f2e-4a5b-8c7d-6e5f4a3b2c1d",
        title: "Resume: parity + mg-lint session (ccd31935)",
        cwd: "/Users/you/code/mg-lint",
        updatedAt: minutesAgo(30),
      }),
      session({ sessionId: "7d1c2b3a-4e5f-4061-8a9b-0c1d2e3f4a5b", title: "Fix the dock", updatedAt: minutesAgo(3) }),
    ],
  };
}
const MENTION_FILES = {
  root: CWD,
  results: [
    { path: "terminal-lab/ios/project.yml", matches: [17, 18, 19, 20, 21] },
    { path: "tools/cmux-backlog/.project-number", matches: [20, 21, 22, 23, 24] },
    { path: "tools/cmux-backlog/sync_project.py", matches: [24, 25, 26, 27, 28] },
    { path: "plans/feat-resume/claude/projects/a5107a2b.jsonl", matches: [25, 26, 27, 28, 29] },
    { path: "cmux-code/python/pyproject.toml", matches: [19, 20, 21, 22, 23] },
    { path: "cmux-lite/CmuxTransport/Sources/JSONValue.swift", matches: [] },
  ],
};

const composerControls = {
  configOptions: [
    {
      id: "thought_level",
      name: "Speed",
      category: "thought_level",
      currentValue: "medium-fast",
      options: [
        { value: "slow", name: "Slow" },
        { value: "medium-fast", name: "Medium Fast" },
        { value: "fast", name: "Fast" },
      ],
    },
  ],
  modes: {
    currentModeId: "bypassPermissions",
    availableModes: [
      { id: "ask", name: "Ask before edits", description: "Review changes before they run" },
      { id: "bypassPermissions", name: "Bypass permissions", description: "Run actions without approval" },
    ],
  },
};

// A Claude chat as Leo's app shows it (2026-10-13): the agent names its model with the vendor
// ("Claude Opus 5.5"), the access mode is the default, nothing used yet, on this Mac.
function footerChat(mode: "default" | "full-access") {
  const base = chat(finished);
  return {
    ...base,
    catalog: CATALOG.map((entry) =>
      entry.id === "claude"
        ? {
            ...entry,
            models: entry.models.map((model) =>
              model.id === "claude-opus-5-5" ? { ...model, name: "Claude Opus 5.5" } : model,
            ),
          }
        : entry,
    ),
    summary: {
      ...base.summary!,
      usage: { used: 0, size: 200_000 },
      modes: {
        currentModeId: mode,
        availableModes: [
          { id: "default", name: "Default", description: "Ask before sensitive actions." },
          { id: "full-access", name: "Full access", description: "Run actions without asking." },
        ],
      },
    },
  };
}

// A chat on a Claude profile acpmux lists under its own id (claude-sr2), its models by id only.
function profileIdsChat() {
  const base = chat(finished, { harness: "claude-sr2" });
  return {
    ...base,
    catalog: [
      ...CATALOG,
      {
        id: "claude-sr2",
        name: "Claude Code (sr2)",
        models: ["claude-opus-5-5", "claude-sonnet-5-5"].map((id) => ({ id, name: id })),
      },
    ],
    summary: {
      ...base.summary!,
      usage: { used: 84_000, size: 200_000 },
      modes: {
        currentModeId: "bypassPermissions",
        availableModes: [
          { id: "default", name: "Default", description: "Ask before sensitive actions." },
          { id: "bypassPermissions", name: "Bypass permissions", description: "Run actions without asking." },
        ],
      },
      configOptions: [
        {
          id: "effort",
          name: "Reasoning",
          category: "thought_level",
          currentValue: "default",
          options: ["default", "low", "medium", "high", "xhigh", "max"].map((value) => ({ value })),
        },
        {
          id: "fast-mode",
          name: "Fast mode",
          category: "model_config",
          currentValue: "off",
          options: [
            { value: "off", name: "Off" },
            { value: "on", name: "On" },
          ],
        },
      ],
    },
  };
}

/// A finished Claude chat that lists `/fast` as Claude Code does, its fast mode option at `fast`.
function fastChat(fast: "on" | "off"): AcpmuxSnapshot {
  const base = chat(finished, {
    commands: [
      { name: "compact", description: "Clear conversation history but keep a summary in context" },
      { name: "fast", description: "Toggle fast mode (Opus 5.5)" },
      { name: "review", description: "Review a pull request" },
    ],
  });
  return {
    ...base,
    summary: {
      ...base.summary!,
      configOptions: [
        {
          id: "fast-mode",
          name: "Fast mode",
          category: "model_config",
          currentValue: fast,
          options: [
            { value: "off", name: "Off" },
            { value: "on", name: "On" },
          ],
        },
      ],
    },
  };
}

// A new chat in a project on `branch`, before its first send.
const onBranch = (branch: string) =>
  noChat([session({ sessionId: "older", title: "An older chat" })], {
    summary: { sessionId: "", cwd: CWD, branch, harness: "claude", model: "claude-opus-5-5", effort: "high" },
  });

/// Claude Code's Ultracode switch, as acpmux's claude_stdio lists it beside the levels.
const CLAUDE_ULTRACODE_OFF = {
  id: "ultracode",
  name: "Ultracode",
  category: "model_config",
  currentValue: "off",
  options: [
    { value: "off", name: "Off" },
    { value: "on", name: "On", description: "Extra High effort plus multi-agent workflow orchestration" },
  ],
};

// The chat font setting reaches the draft as well as the conversation, in either composer.
const fontSizeVariants: Record<string, AgentPaneVariant> = Object.fromEntries(
  [14, 21, 28].flatMap((size) =>
    ["chat", "new-chat", "new-tab"].map((context) => [
      `font-size-${context}-${size}`,
      {
        note: `Chat text at ${size}px, including the draft's headings and code.`,
        display: { "agentPane.display.font.size": size },
        ready: {
          newSession: context !== "chat",
          ...(context === "new-tab"
            ? { newTab: { layout: "b", kind: "agent", cwd: CWD, home: "/Users/you", lastAgent: "claude" } }
            : {}),
          cwd: CWD,
          draft: "### Review the retry helper\nKeep `fetch` idempotent.\n\n```ts\nawait retry(request)\n```",
        },
        snapshot:
          context !== "chat"
            ? onBranch("main")
            : chat([
                assistant(
                  "# Retry plan\nThe body follows your font size.\n\n| Attempt | Wait |\n|---|---|\n| 1 | 1 second |",
                  1,
                ),
              ]),
      },
    ]),
  ),
);

/// Pastes `types` on the prompt as the system clipboard hands them over; `plain`, after Paste as
/// Plain Text (⌘⇧V), as the prompt was before rich paste (richClipboard.ts).
async function pasteTypes(ctx: PlayContext, types: Record<string, string>, settled: string, plain = false) {
  const view = ctx.document.defaultView!;
  if (plain) (ctx.find({ selector: ".acpmux-md-field" }) as MarkdownFieldElement).acpmuxMarkdownField?.plainPaste();
  const data = new view.DataTransfer();
  for (const [type, value] of Object.entries(types)) data.setData(type, value);
  const paste = new view.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(paste, "clipboardData", { value: data });
  ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-md")?.textContent?.includes(settled));
}

/// A bulleted reply as Claude's and ChatGPT's Copy put it on the clipboard (Leo's screenshots).
const BULLETED_REPLY = [
  "Continuing the landing pass:",
  "",
  "- **#21620** merged; no red of its own",
  "- **#21621** typecheck fixed where `vp check` failed",
  "- **#21200** waiting on review",
].join("\n");

/// HTML from a web page or Notes with a heading, a list and code.
const HEADING_AND_CODE_HTML =
  "<meta charset='utf-8'><h2>Retry plan</h2><ul><li>Retry only on <b>429</b> and <b>503</b></li><li>Back off from 200 ms</li></ul><pre><code class='language-ts'>await retry(send, { attempts: 3 });</code></pre>";

/// One huge paragraph on a single line: about 3,600 words, past the chip's limit (pastedText.ts
/// PASTE_CHIP_WORDS), so a paste of it is a Pasted text chip. A dictation-length paragraph (1,100
/// words) stays text in the prompt (ask-14d16a6247; Leo, 2026-11-07: "Like just don't separate
/// these out.").
const PARAGRAPH = Array.from(
  { length: 130 },
  (_, index) =>
    `Okay, but at the same time the retry helper in step ${index + 1} should back off a little longer each attempt, log why it gave up, and keep the`,
).join(" ");

/// Pastes PARAGRAPH on the prompt and waits for its card (`card`).
/// Pastes a 601-line build log into the inline prompt: its card of first lines over "Pasted text ·
/// 601 lines" (composer/TextAttachmentCard.tsx), with Keep as .txt on it. Inline is the right-click's
/// pick: Attachments at Top is the default (Leo 2026-11-25, #55723: one place for an attachment).
async function pasteBuildLog(ctx: PlayContext) {
  const view = ctx.document.defaultView!;
  view.cmuxAcpmuxComposer?.({ attachmentView: "inline" });
  const data = new view.DataTransfer();
  const log = Array.from({ length: 600 }, (_, index) => `[build] step ${index + 1}: compiling module ${index + 1}`);
  data.setData("text/plain", ["Ran a command, read a file", ...log].join("\n"));
  const paste = new view.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(paste, "clipboardData", { value: data });
  ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
  await ctx.waitFor(() => ctx.document.querySelector('.acpmux-md-inline-chip[data-preview="text"]'));
  const card = ctx.find({ selector: '.acpmux-md-inline-chip[data-preview="text"]' });
  if (!card.querySelector(".acpmux-text-card__lines")?.textContent?.startsWith("Ran a command, read a file"))
    throw new Error("the inline paste card must show the paste's first lines");
  if (!/601 lines/.test(card.querySelector(".acpmux-text-card__label")?.textContent ?? ""))
    throw new Error("the inline paste card must say its line count");
}

async function pasteParagraph(ctx: PlayContext, card: string) {
  const view = ctx.document.defaultView!;
  const data = new view.DataTransfer();
  data.setData("text/plain", PARAGRAPH);
  const paste = new view.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(paste, "clipboardData", { value: data });
  ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
  await ctx.waitFor(() => ctx.document.querySelector(card));
  if (/\b1 line\b/.test(ctx.find({ selector: card }).querySelector(".acpmux-text-card__label")?.textContent ?? ""))
    throw new Error("a one-paragraph paste must say its size, never 1 line");
}

/** The composer outcome hints' / list (composerOutcomeHints.experiment.ts): a Claude Code chat's commands. */
const OUTCOME_HINT_COMMANDS = [
  { name: "compact", description: "Clear conversation history but keep a summary in context" },
  { name: "review", description: "Review a pull request" },
  { name: "init", description: "Initialize a new CLAUDE.md file with codebase documentation" },
  { name: "skill-review", description: "Insert a review workflow", source: "skill" as const },
];

/// A Claude chat with the agent's everyday commands and two skills, for the discovery variants.
function discoveryChat(): AcpmuxSnapshot {
  return chat(finished, {
    commands: [
      { name: "clear", description: "Clear conversation history and free up context", source: "agent" },
      { name: "compact", description: "Clear conversation history but keep a summary in context", source: "agent" },
      { name: "init", description: "Initialize a new CLAUDE.md file with codebase documentation", source: "agent" },
      { name: "review", description: "Review a pull request", source: "agent" },
      { name: "release", description: "Cut a release with the team checklist", source: "skill" },
      { name: "triage", description: "Sort new issues by area and urgency", source: "skill" },
    ],
  });
}

export default agentPaneEntry({
  id: "agent-pane.composer",
  title: "Composer",
  area: "Agent pane",
  height: 420,
  widths: { narrow: 400, normal: 760, wide: 760 },
  // The transcript must not move while a play step opens a menu over it, and the composer box
  // must not move when queued prompts come and go above it.
  anchors: [
    { selector: ".acpmux-scroll" },
    { selector: ".acpmux-composer-box" },
    { selector: ".acpmux-composer-context" },
  ],
  checks: {
    anchorMovePx: {
      value: 0,
      reason: "Footer menus and the capped draft must preserve the transcript and footer geometry.",
    },
    layoutShiftMax: {
      value: 0,
      reason: "The location row is the composer card's footer and must not reflow the transcript.",
    },
    longFrameFailMs: {
      value: 33,
      reason: "Composer interactions must stay below one display frame on the gallery host.",
    },
  },
  covers: [
    "agent-session/acpmux/Composer.tsx#Composer",
    "agent-session/acpmux/ComposerBox.tsx#ComposerBox",
    "agent-session/acpmux/ComposerFoot.tsx#ComposerFoot",
    "agent-session/acpmux/conversation/PendingSteer.tsx#PendingSteer",
    "agent-session/acpmux/conversation/icons.tsx#Clock",
    "agent-session/acpmux/ComposerPickers.tsx#ComposerPickers",
    "agent-session/acpmux/ComposerPickers.tsx#Picker",
    // The `/` menu's Fast row (slash-menu-fast-on, slash-menu-fast-off).
    "agent-session/acpmux/BoltIcon.tsx#BoltIcon",
    "agent-session/acpmux/ComposerContext.tsx#ComposerContext",
    "agent-session/acpmux/composer/PromptEditor.tsx",
    "agent-session/acpmux/MarkdownField.tsx",
    "agent-session/acpmux/EmptyState.tsx",
    "agent-session/acpmux/ComposerQueue.tsx#ComposerQueue",
    "agent-session/acpmux/QueuedImages.tsx#QueuedImages",
    "agent-session/acpmux/MentionMenu.tsx#MentionMenu",
  ],
  variants: {
    ...fontSizeVariants,
    "new-chat": {
      note: "A new chat: empty prompt; the card's footer row holds the folder and computer, under a hairline.",
      ready: { newSession: true, cwd: CWD },
      snapshot: noChat([session({ sessionId: "older", title: "An older chat" })], {
        summary: { sessionId: "", cwd: CWD, harness: "claude", model: "claude-opus-5-5", effort: "high" },
      }),
    },
    // Lawrence 2026-11-19: "hovering on each of the things should show keyboard shortcuts like cmd
    // ctrl m". The host pushes its bound keys (applyShortcuts); each chip's tooltip ends with its key.
    "chip-shortcut-tooltips": {
      note: "The host's bound keys reach the page; hovering the model chip shows its tooltip with ⌃⌘M after it.",
      ready: { newSession: true, cwd: CWD },
      snapshot: noChat([session({ sessionId: "older", title: "An older chat" })], {
        summary: { sessionId: "", cwd: CWD, harness: "claude", model: "claude-opus-5-5", effort: "high" },
      }),
      play: async (ctx) => {
        const bridge = (
          ctx.document.defaultView as unknown as {
            cmuxAcpmuxBridge?: { applyShortcuts?(labels: Record<string, string>): void };
          }
        ).cmuxAcpmuxBridge;
        bridge?.applyShortcuts?.({
          "agentPane.switchModel": "⌃⌘M",
          "agentPane.composer.addMenu": "⌃⌥⌘A",
          "agentPane.composer.chooseFolder": "⌃⌥⌘O",
          "agentPane.composer.chooseComputer": "⌃⌥⌘K",
          "agentPane.composer.switchMode": "⌃⌥⌘M",
          "agentPane.composer.togglePlan": "⌃⌥⌘P",
          "agentPane.composer.agentOptions": "⌃⌥⌘G",
          "agentPane.composer.showContextUsage": "⌃⌥⌘U",
        });
        await ctx.waitFor(() => ctx.document.querySelector(`${MODEL_PICKER}[data-tooltip-shortcut="⌃⌘M"]`));
        await ctx.hover(MODEL_BUTTON);
        await ctx.waitFor(() => ctx.document.querySelector(".ui-title-tooltip:not([hidden]) .ui-tooltip-hint"));
      },
    },
    "side-session": {
      note: "A side session (/btw) is available by default: the empty prompt reads Reply in this session…, and /btw is not offered in it.",
      snapshot: sideSession,
    },
    // Leo 2026-10-18: an idle new chat suggests the open PR another chat in this checkout made, Tab
    // to take it (promptSuggestion.ts).
    "new-chat-suggest-open": {
      note: "A new chat beside a chat with an open PR: the empty prompt suggests continuing it, with a Tab keycap.",
      ready: { newSession: true, cwd: CWD },
      snapshot: suggesting({ state: "open", checks: "passing" }),
    },
    "new-chat-suggest-failing": {
      note: "The same PR with failing checks: the suggestion is to fix them.",
      ready: { newSession: true, cwd: CWD },
      snapshot: suggesting({ state: "open", checks: "failing" }),
    },
    "new-chat-suggest-draft": {
      note: "A draft PR: the suggestion is to finish it.",
      ready: { newSession: true, cwd: CWD },
      snapshot: suggesting({ state: "draft", checks: "pending" }),
    },
    "new-chat-reasoning": {
      note: "Play: a new chat on a harness no chat has shown here yet names the level acpmux starts it on (Medium) before its session reports, never nothing.",
      ready: { newSession: true, cwd: CWD },
      snapshot: noChat([], {
        catalog: CATALOG.map((entry) =>
          entry.id === "claude" ? { ...entry, start: { model: "claude-opus-5-5", effort: "medium" } } : entry,
        ),
        summary: { sessionId: "", cwd: CWD, harness: "claude", model: "claude-opus-5-5" },
      }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.waitFor(() => ctx.document.querySelector(MODEL_DETAIL)?.textContent?.trim() === "Medium");
      },
    },
    "agent-home": {
      note: "A new chat with no project (cmux's agent home): the hero asks what to build, the folder reads Choose folder.",
      ready: { newSession: true, cwd: AGENT_HOME, chooseFolder: true },
      // A new chat's session starts at once (the prewarmed process), so the snapshot and its
      // summary name the same session, as the app's do; the folder control is then the new chat's
      // folder menu (Add folder…), not the path field.
      snapshot: noChat([], {
        sessionId: "prewarmed",
        summary: {
          sessionId: "prewarmed",
          cwd: AGENT_HOME,
          harness: "claude",
          model: "claude-opus-5-5",
          effort: "high",
        },
      }),
    },
    "agent-home-path": {
      note: "Play: a chat the folder field serves (no folder list from the host): the field reads as a menu row, never a native text box.",
      ready: { newSession: true, cwd: AGENT_HOME, chooseFolder: true },
      snapshot: noChat([], {
        summary: { sessionId: "", cwd: AGENT_HOME, harness: "claude", model: "claude-opus-5-5", effort: "high" },
      }),
      play: async (ctx) => {
        await ctx.click({ selector: '[aria-label="Folder"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-location-search"));
      },
    },
    "agent-home-folders": {
      note: "Play: open the folder menu; it lists real projects, never the agent home's UUID folders.",
      ready: { newSession: true, cwd: AGENT_HOME, chooseFolder: true },
      snapshot: noChat(
        [
          session({ sessionId: "home-chat", title: "A chat with no project", cwd: AGENT_HOME }),
          session({ sessionId: "atlas", title: "Retry the fetch helper" }),
          session({ sessionId: "cmux", title: "Fix the sidebar", cwd: "/Users/you/src/cmux" }),
        ],
        { summary: { sessionId: "", cwd: AGENT_HOME, harness: "claude", model: "claude-opus-5-5", effort: "high" } },
      ),
      play: async (ctx) => {
        await ctx.click({ selector: '[aria-label="Folder"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-location-menu"));
      },
    },
    "footer-essentials": {
      note: "Leo 2026-10-13, the footer \"tells too much\": the model without its vendor, the mode as its symbol and Claude Code's own name (Manual), no context ring before any use, the folder without this Mac's name. Titles and labels keep the full text.",
      snapshot: footerChat("default"),
    },
    // The location row is a new chat's only (locationRow.ts).
    "footer-essentials-new-chat": {
      note: "A new chat's location row: the folder by name, the computer as the strip draws it.",
      ready: { newSession: true, cwd: CWD },
      snapshot: noChat([session({ sessionId: "older", title: "An older chat" })], {
        summary: { sessionId: "", cwd: CWD, harness: "claude", model: "claude-opus-5-5", effort: "high" },
      }),
    },
    // Leo's nightly (2026-10-20): a Claude chat on a second Claude profile (claude-sr2) whose
    // acpmux list names its models by id, on Claude Code's own level, with fast mode offered. The
    // button names Opus 5.5 and Medium, not "claude-opus-5-5" and "Reasoning".
    "footer-profile-ids": {
      note: "A chat on a second Claude profile whose models carry only their ids, on the agent's default level: the footer names the model by its catalog short name (Opus 5.5) and the level it resolves to (Medium).",
      snapshot: profileIdsChat(),
      play: async (ctx) => {
        const text = (selector: string) => ctx.document.querySelector(selector)?.textContent?.trim() ?? "";
        await ctx.waitFor(() => text(".acpmux-composer-foot .acpmux-model .acpmux-picker-button").includes("Opus 5.5"));
        await ctx.waitFor(() => text(`.acpmux-composer-foot ${MODEL_DETAIL}`) === "Medium");
        await ctx.waitFor(() => !text(".acpmux-composer-foot").includes("claude-opus-5-5"));
        await ctx.waitFor(
          () =>
            ctx.document.querySelector(".acpmux-context-ring")?.getAttribute("aria-label") === "42% of context used",
        );
      },
    },
    "footer-full-access": {
      note: "Full access keeps its name in the bar: a mode that is not the default always says what it is.",
      snapshot: footerChat("full-access"),
    },
    // Leo 2026-10-24: the harness belongs in the model picker's rail, not in the quiet footer row.
    "footer-harness": {
      note: "A started Claude chat: the quiet row contains only mode and model controls; the harness is chosen from the model picker rail.",
      snapshot: footerChat("full-access"),
    },
    "footer-harness-codex": {
      note: "A started Codex chat: the quiet row contains no bottom-left harness label.",
      snapshot: withSummary(chat(finished, { harness: "codex", model: "gpt-6-astra", title: "Codex chat" }), {
        modes: {
          currentModeId: "full-access",
          availableModes: [
            { id: "auto", name: "Auto", description: "Ask before commands outside the workspace." },
            { id: "full-access", name: "Full access", description: "Run commands without asking." },
          ],
        },
      }),
    },
    "footer-harness-new-chat": {
      note: "Play: a new chat keeps the harness choice in the model picker; the footer has no harness item.",
      ready: { newSession: true, cwd: CWD },
      snapshot: noChat([session({ sessionId: "older", title: "An older chat" })], {
        summary: { sessionId: "", cwd: CWD, harness: "claude", model: "claude-opus-5-5", effort: "high" },
      }),
      play: async (ctx) => {
        const item = { selector: ".acpmux-composer-foot .acpmux-model .acpmux-picker-button" };
        await ctx.waitFor(() => ctx.document.querySelector(item.selector));
        await ctx.click(item);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cols [role=tablist] [role=tab]"));
      },
    },
    "footer-harness-unpicked": {
      note: "A new chat with harnesses installed and none picked yet: the row names the installed harness the model button draws, never another.",
      ready: { newSession: true, cwd: CWD },
      snapshot: noChat([session({ sessionId: "older", title: "An older chat" })]),
    },
    // Leo 2026-10-19: no composer button draws a pill at rest (test/composer-quiet-chips.test.ts).
    // Fast mode is on, and shows only in the model button's menu (Leo 2026-10-20: no bolt).
    // The + is a bare glyph: its tooltip is Codex's short "Add files and more" (Leo, 2026-10-21).
    "plus-tooltip": {
      note: 'Play: hover the +; the tooltip reads "Add files and more".',
      snapshot: chat(finished),
      play: async (ctx) => {
        const selector = PLUS_PICKER;
        await ctx.waitFor(() => ctx.document.querySelector(selector));
        await ctx.hover({ selector });
        await ctx.waitFor(
          () => ctx.document.querySelector(".ui-title-tooltip:not([hidden])")?.textContent === "Add files and more",
        );
      },
    },
    "quiet-chips": {
      composerLook: "claude",
      note: "Every footer button at rest: +, the one model button (model and effort) and the mode, with Fast mode on and no bolt. None draws a pill until it is hovered, keyboard-focused, pressed or open.",
      snapshot: quietChips(),
    },
    // The composer's states, the New Tab page's beside them (agent-pane.new-tab composer-*):
    // test/composer-caret-focus.test.ts asserts the same.
    ...Object.fromEntries(
      Object.entries(composerStatePlays(COMPOSER_MD)).map(([state, variant]) => [
        `composer-${state}`,
        { ...variant, snapshot: quietChips() },
      ]),
    ),
    idle: {
      note: "After a turn: Send, the mode and model chips.",
      snapshot: chat(finished),
    },
    focused: {
      note: "The prompt focused: no ring drawn inside the composer box.",
      snapshot: chat(finished),
      play: async (ctx) => {
        await ctx.click({ selector: ".acpmux-md" });
        const field = ctx.find({ selector: ".acpmux-md" });
        await ctx.waitFor(() => ctx.document.activeElement === field);
        const outline = ctx.document.defaultView!.getComputedStyle(field).outlineStyle;
        if (outline !== "none") throw new Error(`the focused prompt draws an outline (${outline})`);
      },
    },
    // POLISH.md right-click contract: the prompt's own menu over selected text, never WebKit's.
    "context-menu": {
      note: "Right-click on selected prompt text: Cut, Copy, Paste, Paste as Plain Text, Attach Files…, Insert Mention.",
      ready: { draft: "Add retries with backoff to the fetch helper" },
      snapshot: chat(finished),
      play: async (ctx) => {
        const field = ctx.find({ selector: ".acpmux-md" });
        ctx.document.defaultView!.getSelection()!.selectAllChildren(field);
        const box = field.getBoundingClientRect();
        field.dispatchEvent(
          new MouseEvent("contextmenu", {
            bubbles: true,
            cancelable: true,
            clientX: box.left + 40,
            clientY: box.top + 12,
          }),
        );
        await ctx.waitFor(() => ctx.document.querySelector('[role="menu"]'));
      },
    },
    // Austin (dogfood 2026-10-20): typing "1. " drew the list number with its left edge cut off.
    // The marker hangs left of the item, and the editor scrolls, so it clips at the editor's edge.
    "ordered-list-draft": {
      note: "A numbered draft up to 10: every number draws whole inside the prompt, none cut at its left edge.",
      ready: { draft: Array.from({ length: 10 }, (_, i) => `${i + 1}. Step ${i + 1}`).join("\n") },
      snapshot: chat(finished),
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelectorAll(".acpmux-md ol > li").length === 10);
        const editor = ctx.find({ selector: ".acpmux-md" });
        const item = ctx.find({ selector: ".acpmux-md ol > li:last-child" });
        // The widest marker ("10.", in the tabular digits markers use) plus WebKit's gap before the
        // text must fit between the editor's clipping edge and the item's text.
        const probe = ctx.document.createElement("span");
        probe.textContent = "10.";
        probe.style.position = "absolute";
        probe.style.fontVariantNumeric = "tabular-nums";
        editor.parentElement!.append(probe);
        const fontSize = parseFloat(ctx.document.defaultView!.getComputedStyle(editor).fontSize);
        const marker = probe.getBoundingClientRect().width + 1.2 * fontSize;
        probe.remove();
        const room = item.getBoundingClientRect().left - editor.getBoundingClientRect().left;
        if (room < marker) throw new Error(`the list number needs ${marker}px but the prompt leaves ${room}px`);
      },
    },
    // Leo (dogfood 2026-10-08, 22-composer-image-chip.png): a pasted image draws as a cropped
    // thumbnail above the prompt, with a small × that shows on hover; a click opens the viewer.
    "image-attached": {
      note: "A pasted screenshot: a cropped thumbnail above the prompt, its small × shown on hover.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const canvas = new view.OffscreenCanvas(320, 200);
        const paint = canvas.getContext("2d")!;
        const gradient = paint.createLinearGradient(0, 0, 320, 200);
        gradient.addColorStop(0, "#f2b134");
        gradient.addColorStop(1, "#3a7bd5");
        paint.fillStyle = gradient;
        paint.fillRect(0, 0, 320, 200);
        paint.fillStyle = "#ffffff";
        paint.fillRect(40, 60, 240, 16);
        paint.fillRect(40, 92, 180, 16);
        const file = new view.File([await canvas.convertToBlob({ type: "image/png" })], "screenshot.png", {
          type: "image/png",
        });
        pasteFiles(ctx, [file]);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image img[src^='data:image/png']"));
        await ctx.hover({ selector: ".acpmux-attachment-image" });
      },
    },
    // Leo (2026-10-20): every pasted image read "image.png" on hover, and one that could not be
    // drawn showed an empty checkerboard. WebKit names pasted image data "image.png".
    "image-pasted-unnamed": {
      note: "A pasted screenshot WebKit names image.png: hover names it Screenshot with its natural size.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const canvas = new view.OffscreenCanvas(2458, 2324);
        const paint = canvas.getContext("2d")!;
        paint.fillStyle = "#1f2a44";
        paint.fillRect(0, 0, 2458, 2324);
        paint.fillStyle = "#5b8def";
        for (let line = 0; line < 10; line += 1) paint.fillRect(560, 300 + line * 180, 1200 - line * 60, 60);
        const file = new view.File([await canvas.convertToBlob({ type: "image/png" })], "image.png", {
          type: "image/png",
        });
        pasteFiles(ctx, [file]);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image img[src^='data:image/png']"));
        await ctx.hover({ selector: ".acpmux-attachment-image" });
      },
    },
    "image-failed": {
      note: "A kept draft's image whose bytes cannot be drawn: its chip says Couldn't load image and keeps its × (shown on hover).",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      native: { "chat.draftAttachments.get": [KEPT_BROKEN_IMAGE] },
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image-failed"));
        const chip = ctx.find({ selector: ".acpmux-attachment-image-failed" });
        if (chip.querySelector(".acpmux-attachment-failed-text")?.textContent !== "Couldn't load image")
          throw new Error("an image that cannot be drawn must say Couldn't load image");
        if (!chip.querySelector("button.acpmux-attachment-remove[aria-label]"))
          throw new Error("an image that cannot be drawn must keep its remove button");
        await ctx.hover({ selector: ".acpmux-attachment-image-failed" });
      },
    },
    // Leo (2026-10-21), as in Claude: a huge paste is a chip with its first words and line count,
    // the prompt as typed; a click puts it back in the prompt, × removes it (pastedText.ts).
    "text-pasted": {
      note: "A 600-line paste (3,600 words, over the 3,500-word limit): a Pasted text card (its first lines faded, Pasted text · 600 lines and its characters) over the typed prompt, × on hover.",
      ready: { draft: "Why does the build fail?" },
      snapshot: chat(finished),
      play: async (ctx) => {
        // The strip view (Settings): this state shows the strip; inline is the default.
        ctx.document.defaultView!.cmuxAcpmuxComposer?.({ attachmentView: "strip" });
        const view = ctx.document.defaultView!;
        const data = new view.DataTransfer();
        const log = Array.from(
          { length: 600 },
          (_, index) => `[build] step ${index + 1}: compiling module ${index + 1}`,
        );
        data.setData("text/plain", log.join("\n"));
        const paste = new view.Event("paste", { bubbles: true, cancelable: true });
        Object.defineProperty(paste, "clipboardData", { value: data });
        ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-pasted"));
        await ctx.hover({ selector: ".acpmux-attachment-pasted" });
      },
    },
    // Leo (2026-11-01): "bro this is a TERRIBLE text preview we need to do better for these text
    // type attachments' previews". In the inline view the paste is a small page of its first lines in
    // the prompt's line (composer/TextAttachmentCard.tsx), never its name underlined.
    "text-pasted-inline": {
      note: "A 601-line paste in the inline view (Attachments Inline): a card of its first lines, faded, over Pasted text · 601 lines, after the typed words.",
      ready: { draft: "Why does the build fail? " },
      snapshot: chat(finished),
      play: async (ctx) => {
        await pasteBuildLog(ctx);
      },
    },
    // ask-bdaa08fba5, Leo 2026-11-09: "we have inline stuff, so why is this not inline? This one went
    // above the whole thing." and "In the right-click menu for the composer ... all attachments in
    // line, or all attachments at the top like normal." One placement rule for every kind, in either
    // view. Picked: attachments-inline-mixed, the default.
    "attachments-inline-mixed": {
      note: "Picked (Attachments Inline, the default): a screen recording, a screenshot and a file dropped after the words all sit in the text where they were dropped, in one line; none goes to a tray above.",
      ready: { draft: "Why does the sidebar flicker here? " },
      snapshot: chat(finished),
      native: MIXED_NATIVE,
      play: (ctx) => dropMixedKinds(ctx, "inline"),
    },
    "attachments-inline-mixed-mid-text": {
      note: "Attachments Inline, dropped between words: the three kinds go in at the caret together and the words after them follow on, as typed.",
      ready: { draft: "Compare the recording with the build that works." },
      snapshot: chat(finished),
      native: MIXED_NATIVE,
      play: (ctx) => dropMixedKinds(ctx, "inline", "Compare the recording ".length),
    },
    "attachments-top-mixed": {
      note: "Attachments at Top (as common chat apps draw it): the same three kinds all in one row over the text, the recording, the screenshot and the file side by side; never a second row split by kind.",
      ready: { draft: "Why does the sidebar flicker here? " },
      snapshot: chat(finished),
      native: MIXED_NATIVE,
      play: (ctx) => dropMixedKinds(ctx, "strip"),
    },
    "attachments-view-menu": {
      note: "Right-click on the prompt: Attachments Inline (checked) and Attachments at Top, under the edit items. The same setting as Settings' Attachment View (agentPane.attachmentView).",
      ready: { draft: "Why does the sidebar flicker here? " },
      snapshot: chat(finished),
      native: MIXED_NATIVE,
      play: async (ctx) => {
        await dropMixedKinds(ctx, "inline");
        const field = ctx.find({ selector: ".acpmux-md" });
        const box = field.getBoundingClientRect();
        field.dispatchEvent(
          new MouseEvent("contextmenu", {
            bubbles: true,
            cancelable: true,
            clientX: box.right - 40,
            clientY: box.top + 12,
          }),
        );
        await ctx.waitFor(() => ctx.document.querySelector('[role="menu"]'));
        const menu = ctx.document.querySelector('[role="menu"]')?.textContent ?? "";
        if (!/Attachments Inline/.test(menu) || !/Attachments at Top/.test(menu))
          throw new Error("the composer's right-click must offer Attachments Inline and Attachments at Top");
      },
    },
    // Keep as .txt in the inline card's right-click menu (review of #37516): beside Edit in Prompt.
    "text-pasted-inline-menu": {
      note: "Right-click on the inline paste card: Edit in Prompt, Keep as .txt, Remove.",
      ready: { draft: "Why does the build fail? " },
      snapshot: chat(finished),
      play: async (ctx) => {
        await pasteBuildLog(ctx);
        const card = ctx.find({ selector: '.acpmux-md-inline-chip[data-preview="text"]' });
        const box = card.getBoundingClientRect();
        card.dispatchEvent(
          new MouseEvent("contextmenu", {
            bubbles: true,
            cancelable: true,
            clientX: box.left + 40,
            clientY: box.top + 20,
          }),
        );
        await ctx.waitFor(() => ctx.document.querySelector('[role="menu"]'));
        if (!/Keep as \.txt/.test(ctx.document.querySelector('[role="menu"]')?.textContent ?? ""))
          throw new Error("the inline paste card's menu must offer Keep as .txt");
      },
    },
    // Leo (2026-11-05): "we don't even render bullet points properly in our thing when we're pasting
    // that stuff in". Before: the bulleted reply goes in as literal "- " lines (Paste as Plain Text
    // keeps that); after: an ordinary paste draws the same bullets typing "- " makes.
    "paste-bulleted-reply-plain": {
      note: 'Before, and still Paste as Plain Text (⌘⇧V): a bulleted reply copied from a chat goes in as its literal lines, each starting with "- " and **bold** as typed.',
      snapshot: chat(finished),
      play: async (ctx) => {
        await pasteTypes(ctx, { "text/plain": BULLETED_REPLY }, "#21200", true);
        if (ctx.document.querySelector(".acpmux-md li")) throw new Error("Paste as Plain Text must not draw a list");
      },
    },
    "paste-bulleted-reply": {
      note: "After: the same paste draws its intro line and three bullets, bold and inline code as the reply had them.",
      snapshot: chat(finished),
      play: async (ctx) => {
        await pasteTypes(ctx, { "text/plain": BULLETED_REPLY }, "#21200");
        if (ctx.document.querySelectorAll(".acpmux-md ul > li").length !== 3)
          throw new Error("a pasted bulleted reply must draw three bullets");
      },
    },
    "paste-heading-and-code": {
      note: "HTML from a web page or Notes with a heading, a list and code: a heading, two bullets and a code block in the prompt.",
      snapshot: chat(finished),
      play: async (ctx) => {
        await pasteTypes(
          ctx,
          { "text/html": HEADING_AND_CODE_HTML, "text/plain": "Retry plan\nRetry only on 429 and 503" },
          "attempts",
        );
        if (!ctx.document.querySelector(".acpmux-md h2") || !ctx.document.querySelector(".acpmux-md pre"))
          throw new Error("a pasted heading and code block must draw as a heading and a code block");
      },
    },
    // Leo (2026-11-05): "it says pasted text one line, but there's a lot more than this ... you're
    // previewing one, two, three, four, five words out of a multi-hundred-word pasted text bit". One
    // long dictated paragraph: the card wraps it in the composer's font and says its size.
    "text-pasted-paragraph": {
      note: "One 3,600-word paragraph pasted in the inline view, past the chip's limit (a dictation-length one stays text; Leo, 2026-11-07: \"Like just don't separate these out.\"): the card wraps its first lines in the composer's font, faded, over Pasted text · 17.4K characters (never 1 line).",
      ready: { draft: "Can you tighten this up? " },
      snapshot: chat(finished),
      play: (ctx) => pasteParagraph(ctx, '.acpmux-md-inline-chip[data-preview="text"]'),
    },
    "text-pasted-paragraph-strip": {
      note: "The same paragraph in the strip view: a wider card, three wrapped lines over its size.",
      ready: { draft: "Can you tighten this up?" },
      snapshot: chat(finished),
      play: async (ctx) => {
        ctx.document.defaultView!.cmuxAcpmuxComposer?.({ attachmentView: "strip" });
        await pasteParagraph(ctx, ".acpmux-attachment-pasted");
      },
    },
    // Leo (2026-10-28): "double paste of long block text should reveal it instead of duplicating
    // the paste", "if you paste that and then paste again, then you don't have to click it. It just
    // does it." The same block pasted again opens its chip, as a click does (pastedChips.ts).
    "text-pasted-again": {
      note: "The same 600-line log pasted twice: the second paste opens the first's Pasted text chip, its text in the prompt after the typed words, and no second chip.",
      ready: { draft: "Why does the build fail? " },
      snapshot: chat(finished),
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const log = Array.from(
          { length: 600 },
          (_, index) => `[build] step ${index + 1}: compiling module ${index + 1}`,
        ).join("\n");
        const paste = () => {
          const data = new view.DataTransfer();
          data.setData("text/plain", log);
          const event = new view.Event("paste", { bubbles: true, cancelable: true });
          Object.defineProperty(event, "clipboardData", { value: data });
          ctx.find({ selector: ".acpmux-md" }).dispatchEvent(event);
        };
        // The Pasted text chip: in the prompt's line (the default inline view), or in the strip.
        const PASTED = '.acpmux-md-inline-chip[data-kind="file"], .acpmux-attachment-pasted';
        paste();
        await ctx.waitFor(() => ctx.document.querySelector(PASTED));
        paste();
        // Either way the second paste went: its text in the prompt with no chip, or a second chip.
        await ctx.waitFor(() => {
          const chips = ctx.document.querySelectorAll(PASTED).length;
          const prompt = ctx.document.querySelector(".acpmux-md")?.textContent ?? "";
          return chips > 1 || (chips === 0 && prompt.includes("step 130: compiling"));
        });
        if (ctx.document.querySelector(PASTED))
          throw new Error("the same long paste again must open its chip, never add a second");
      },
    },
    "quick-image-attached": {
      note: "Quick Composer: clicking a pasted image thumbnail opens the same image viewer as a full chat.",
      ready: { surface: "quick" },
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const canvas = new view.OffscreenCanvas(320, 200);
        const paint = canvas.getContext("2d")!;
        paint.fillStyle = "#3a7bd5";
        paint.fillRect(0, 0, 320, 200);
        paint.fillStyle = "#ffffff";
        paint.fillRect(40, 60, 240, 16);
        const file = new view.File([await canvas.convertToBlob({ type: "image/png" })], "quick-screenshot.png", {
          type: "image/png",
        });
        pasteFiles(ctx, [file]);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image img[src^='data:image/png']"));
        await ctx.click({ selector: ".acpmux-attachment-open" });
        await ctx.waitFor(() => ctx.document.querySelector('[role="dialog"]'));
      },
    },
    "pdf-attached": {
      note: "A kept draft's PDF shows a preview card, its file name, and its page count before sending.",
      snapshot: chat(finished),
      native: { "chat.draftAttachments.get": [KEPT_PDF] },
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-document"));
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-document[data-page-count='2']"));
        if (ctx.find({ selector: ".acpmux-attachment-document-name" }).textContent !== "design-notes.pdf")
          throw new Error("the PDF card must name its file");
        await ctx.click({ selector: ".acpmux-attachment-document-open" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-pdf-viewer"));
        const dialog = ctx.document.querySelector<HTMLElement>(".acpmux-pdf-viewer");
        if (!dialog || ctx.document.defaultView!.getComputedStyle(dialog).position !== "fixed")
          throw new Error("PDF preview must remain a fixed dialog over the composer");
        if (!ctx.document.querySelector(".ui-backdrop")) throw new Error("PDF preview is missing its backdrop");
      },
    },
    "file-saved-as-path": {
      note: 'Pasted files (a text file, a zip, a video) are saved by the chat\'s host; each file chip names the file and links the saved copy, and the video is the square tile with its play glyph (Leo, 2026-10-26: "Just do the square.").',
      snapshot: chat(finished),
      native: {
        "chat.upload": {
          uploads: [
            { name: "notes.md", path: "/Users/dev/Library/Application Support/cmux/Chat Uploads/1/0/notes.md" },
            {
              name: "build-logs.zip",
              path: "/Users/dev/Library/Application Support/cmux/Chat Uploads/1/1/build-logs.zip",
            },
            { name: "repro.mov", path: "/Users/dev/Library/Application Support/cmux/Chat Uploads/1/2/repro.mov" },
          ],
        },
      },
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const files = [
          new view.File(["# Notes\nRetry after 5 failures.\n"], "notes.md", { type: "text/markdown" }),
          new view.File([new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0xff])], "build-logs.zip", {
            type: "application/zip",
          }),
          new view.File([new Uint8Array([0, 0, 0, 0x18, 0xff])], "repro.mov", { type: "video/quicktime" }),
        ];
        const field = ctx.find({ selector: ".acpmux-md" });
        const paste = new view.Event("paste", { bubbles: true, cancelable: true });
        Object.defineProperty(paste, "clipboardData", { value: { files, types: ["Files"] } });
        field.dispatchEvent(paste);
        await ctx.waitFor(
          () =>
            ctx.document.querySelectorAll(".acpmux-attachment-link[data-saved]").length === 2 &&
            ctx.document.querySelector(".acpmux-attachment-video[title='repro.mov']"),
        );
        const links = ctx.document.querySelectorAll<HTMLElement>(".acpmux-attachment-link[data-saved]");
        const chips = [...links].map((chip) => ({
          name: chip.querySelector(".acpmux-attachment-link-name")?.textContent,
          note: chip.querySelector(".acpmux-attachment-link-note")?.textContent,
          path: chip.title,
        }));
        for (const name of ["notes.md", "build-logs.zip"]) {
          const chip = chips.find((entry) => entry.name === name);
          if (!chip) throw new Error(`no saved chip names ${name}`);
          if (chip.note) throw new Error(`${name}'s chip must not expose delivery mechanics`);
          if (!chip.path.endsWith(`/${name}`) || !chip.path.includes("/Chat Uploads/"))
            throw new Error(`${name}'s chip must link the copy the host saved, not ${chip.path}`);
        }
        if (ctx.find({ selector: ".acpmux-md" }).textContent?.includes("Chat Uploads"))
          throw new Error("a saved file's path must go as its chip's link, not as prompt text");
      },
    },
    "file-not-attached": {
      note: 'A pasted file no content block takes, in a chat whose host saves nothing: its failed tile keeps its name, says why in its tooltip and offers only its ×. The composer refused it, so a retry would fail the same way and none shows (Leo, 2026-11-07: "idk why we even show the retry symbol then").',
      snapshot: chat(finished),
      // A host that saves nothing refuses both the staged upload and the older single call.
      native: {
        "chat.upload.begin": { nativeError: { code: "unsupported" } },
        "chat.upload": { nativeError: { code: "unsupported" } },
      },
      play: async (ctx) => {
        // The strip view (Settings): this state shows the strip; inline is the default.
        ctx.document.defaultView!.cmuxAcpmuxComposer?.({ attachmentView: "strip" });
        const view = ctx.document.defaultView!;
        const file = new view.File([new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0xff])], "build-logs.zip", {
          type: "application/zip",
        });
        const field = ctx.find({ selector: ".acpmux-md" });
        const paste = new view.Event("paste", { bubbles: true, cancelable: true });
        Object.defineProperty(paste, "clipboardData", { value: { files: [file], types: ["Files"] } });
        field.dispatchEvent(paste);
        await ctx.waitFor(() => {
          const failed = ctx.document.querySelector<HTMLElement>(".acpmux-attachment-failed");
          return Boolean(
            failed?.querySelector(".acpmux-file-chip__name")?.textContent === "build-logs.zip" &&
            failed.getAttribute("title")?.includes("build-logs.zip") &&
            failed.querySelectorAll("button").length === 1 &&
            failed.querySelectorAll(".acpmux-attachment-remove").length === 1,
          );
        });
      },
    },
    "image-sent-as-path": {
      note: "A pasted screenshot for an agent that takes no images (promptCapabilities.image false) is saved by the host and goes as its file path; its chip says so.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: false } } }))(
        chat(finished),
      ),
      native: {
        "chat.upload": {
          uploads: [
            {
              name: "Screenshot.png",
              path: "/Users/dev/Library/Application Support/cmux/Chat Uploads/2/0/Screenshot.png",
            },
          ],
        },
      },
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const png = Uint8Array.from(
          atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="),
          (char) => char.charCodeAt(0),
        );
        const file = new view.File([png], "Screenshot.png", { type: "image/png" });
        const field = ctx.find({ selector: ".acpmux-md" });
        const paste = new view.Event("paste", { bubbles: true, cancelable: true });
        Object.defineProperty(paste, "clipboardData", { value: { files: [file], types: ["Files"] } });
        field.dispatchEvent(paste);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-link[data-saved]"));
      },
    },
    "folder-dropped-as-link": {
      note: "A folder and a zip dropped from Finder on a chat whose folder is on this Mac: the host knows where they are (chat.attach.dropped), so each chip links to the real path (the folder's name ends in a slash) and nothing is copied or uploaded. The screenshot beside them is an image as before.",
      snapshot: chat(finished),
      native: {
        "chat.attach.dropped": {
          items: [
            { path: `${CWD}/assets`, folder: true },
            { path: "/Users/dev/Downloads/build-logs.zip", folder: false },
            { path: "/Users/dev/Desktop/Screenshot.png", folder: false },
          ],
        },
      },
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const png = Uint8Array.from(
          atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="),
          (char) => char.charCodeAt(0),
        );
        // A dropped folder: WebKit hands a File whose bytes cannot be read.
        const folder = new view.File([], "assets", { type: "" });
        Object.defineProperty(folder, "arrayBuffer", { value: () => Promise.reject(new Error("a folder")) });
        const files = [
          folder,
          new view.File([new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0xff])], "build-logs.zip", {
            type: "application/zip",
          }),
          new view.File([png], "Screenshot.png", { type: "image/png" }),
        ];
        const drop = new view.Event("drop", { bubbles: true, cancelable: true });
        Object.defineProperty(drop, "dataTransfer", { value: { files, types: ["Files"] } });
        ctx.find({ selector: ".acpmux-md" }).dispatchEvent(drop);
        await ctx.waitFor(
          () => ctx.document.querySelectorAll(".acpmux-attachment-link:not([data-saved])").length === 2,
        );
        if (ctx.document.querySelector("output.acpmux-attachment-note"))
          throw new Error("a folder dropped in a chat on this Mac must link, not be refused");
      },
    },
    "video-dropped": {
      note: 'Leo, 2026-10-25: "also why dont we have previews of videos we should". A screen recording dropped from the Desktop beside a screenshot, in a chat on this Mac: the host knows its path (chat.attach.dropped) and reads its poster and length off its main thread (video.info), so its chip is the poster in the image\'s tile with a play glyph and "0:42"; a click plays it in the pane (video-playing). Before, it was a bare file name.',
      snapshot: chat(finished),
      native: {
        "chat.attach.dropped": {
          items: [
            { path: "/Users/dev/Desktop/Screenshot.png", folder: false },
            { path: VIDEO_PATH, folder: false },
          ],
        },
        "video.info": VIDEO_INFO,
        "video.frames": VIDEO_FRAMES,
      },
      play: async (ctx) => {
        dropScreenshotAndVideo(ctx);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-video img"));
      },
    },
    "video-playing": {
      note: "Leo, 2026-11-02: \"this i can't play a video preview inside cmux next? i feel like i should be able to\". A click on the dropped recording's ▶ plays it in the pane: the composer's tile is too small for a player's controls, so the player opens large over the pane, playing with sound and its scrub, mute and pause, on the URL the host streams the file by in byte ranges (`media.load`). Held still at 1 s for the capture. Before, a click handed it to Quick Look.",
      snapshot: chat(finished),
      native: {
        "chat.attach.dropped": {
          items: [
            { path: "/Users/dev/Desktop/Screenshot.png", folder: false },
            { path: VIDEO_PATH, folder: false },
          ],
        },
        "video.info": VIDEO_INFO,
        "video.frames": VIDEO_FRAMES,
        "media.load": { src: `data:video/mp4;base64,${LOGIN_TESTS_MP4}` },
      },
      play: async (ctx) => {
        dropScreenshotAndVideo(ctx);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-video img"));
        await ctx.click({ selector: ".acpmux-attachment-video-open" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-image-viewer .cv-media__frame.is-playing"));
        const video = ctx.document.querySelector<HTMLVideoElement>(".acpmux-image-viewer video")!;
        video.pause();
        video.currentTime = 1;
        await ctx.waitFor(() => !video.seeking && video.readyState >= 2);
      },
    },
    "video-unplayable": {
      note: 'Leo, 2026-11-04: "i can neither preview a vid in place nor have it pop up anymore :(". A dropped recording the host will not stream and Quick Look refuses too: a click says so on its tile, in the play glyph\'s place, instead of doing nothing.',
      snapshot: chat(finished),
      native: {
        "chat.attach.dropped": {
          items: [
            { path: "/Users/dev/Desktop/Screenshot.png", folder: false },
            { path: VIDEO_PATH, folder: false },
          ],
        },
        "video.info": VIDEO_INFO,
        "video.frames": VIDEO_FRAMES,
        "media.load": { nativeError: { code: "media_refused" } },
        "video.quickLook": { nativeError: { code: "media_refused" } },
      },
      play: async (ctx) => {
        dropScreenshotAndVideo(ctx);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-video img"));
        await ctx.click({ selector: ".acpmux-attachment-video-open" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-video-unplayable"));
      },
    },
    "video-reading": {
      note: 'Leo, 2026-11-11: "if you\'re literally just pointing to a file path, why would it ever take time to load anything anyways?". A dropped screen recording while the host still reads its poster: its play tile, in the shape it will have, is ready to send as its path at once; the poster fills it when the read lands (composer/videoAttachments.ts).',
      snapshot: chat(finished),
      native: {
        "chat.attach.dropped": {
          items: [
            { path: "/Users/dev/Desktop/Screenshot.png", folder: false },
            { path: VIDEO_PATH, folder: false },
          ],
        },
        "video.info": VIDEO_INFO,
        "video.frames": VIDEO_FRAMES,
      },
      nativeDelayMs: { "video.info": 3_600_000 },
      play: async (ctx) => {
        dropScreenshotAndVideo(ctx);
        // One loading look from the drop to the poster: the loading glass, never the neutral square
        // between (Leo, 2026-11-08: "it is bad that there are 2+ loading states").
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-video.acpmux-paste-loading"));
        if (ctx.document.querySelector(".acpmux-attachment-video-unread"))
          throw new Error("a video whose poster is on its way shows the neutral square");
      },
    },
    "attachment-loading": {
      note: "Leo, 2026-10-24: \"why don't you put a spinner on the attachment rather than this placeholder that doesn't do anything... I can't even cancel these\". A pasted screenshot is its chip as soon as its preview is made (in a worker), whatever its original's upload does; a file still uploading spins, and its × cancels it.",
      snapshot: chat(finished),
      nativeDelayMs: { "chat.upload.begin": 3_600_000 },
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const png = Uint8Array.from(
          atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="),
          (char) => char.charCodeAt(0),
        );
        const files = [
          new view.File([png], "Screenshot.png", { type: "image/png" }),
          new view.File([new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0xff])], "build-logs.zip", {
            type: "application/zip",
          }),
        ];
        const paste = new view.Event("paste", { bubbles: true, cancelable: true });
        Object.defineProperty(paste, "clipboardData", { value: { files, types: ["Files"] } });
        ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image img"));
        // Inline (the default) spins in the text at the caret; the strip spins in its chip.
        await ctx.waitFor(() =>
          ctx.document.querySelector(
            ".acpmux-md-inline-chip[data-state='loading'] .acpmux-md-inline-spinner, .acpmux-attachment-pending .acpmux-attachment-spinner",
          ),
        );
      },
    },
    ...Object.fromEntries(
      (["claude", "codex"] as const).flatMap((composerLook) =>
        (["chat", "new-tab", "quick"] as const).flatMap((surface) =>
          (["empty", "text", "pair"] as const).map((scene) => [
            `attachment-inline-compact-${composerLook}-${surface}-${scene}`,
            {
              note: "#38135: pasting images into an empty or one-line draft keeps the composer at its text height, during loading and after the thumbnails arrive.",
              composerLook,
              snapshot: surface === "new-tab" ? onBranch("main") : chat(finished),
              ready: {
                draft: "",
                ...(surface === "quick" ? { surface: "quick" } : {}),
                ...(surface === "new-tab"
                  ? {
                      newSession: true,
                      newTab: {
                        layout: "b",
                        kind: "agent",
                        cwd: CWD,
                        home: "/Users/you",
                        lastAgent: "claude",
                      },
                    }
                  : {}),
              },
              play: (ctx: PlayContext) =>
                pasteCompactImages(ctx, scene === "pair" ? 2 : 1, scene === "empty" ? "" : "Compare"),
            },
          ]),
        ),
      ),
    ),
    "attachment-inline-caret": {
      note: 'Leo: "How many motherfucking times have I said, like the macOS fucking iMessage app?" A screenshot is pasted between words at the caret. Backspace removes the atom in one press; undo restores it. The strip remains available in Settings.',
      snapshot: chat(finished),
      ready: { draft: "Compare this with the previous result." },
      play: pasteComparison,
    },
    // Leo, 2026-11-22: "when im pasting attachments or whatever, there's a breif moment where i see the
    // caret at the beginning of the composer after the preview for the attachment has already shown
    // up". The stages composer-caret-frames.browser.test.ts pastes, drops and types on, reading the
    // caret every painted frame: an empty prompt, and one with a line of text.
    "caret-frames-empty": {
      note: 'Leo, 2026-11-22: "we can\'t have that". An empty prompt the caret-frames test pastes and types on; the caret stands where it ends up in every frame after the edit.',
      snapshot: chat(finished),
    },
    "caret-frames-draft": {
      note: 'Leo, 2026-11-22: "idk if there are other places where our caret/typing/perciee is lagging liek that". A line of text the caret-frames test pastes into the middle and end of.',
      snapshot: chat(finished),
      ready: { draft: "Compare this with the previous result." },
    },
    "attachment-inline-reorder": {
      note: 'Leo, 2026-11-02: "I can\'t drag to reorder these inline attachments very easily anymore". Two screenshots in the text, the pointer away: no × shows. A press anywhere on a thumbnail and a drag moves it in the text (composer-inline-reorder.browser.test.ts).',
      snapshot: chat(finished),
      ready: { draft: "Which layout reads better?" },
      play: pasteTwoScreenshots,
    },
    // Leo, 2026-11-07: "the blinking caret to the right of attachments needs a little more space than
    // what we have right now"; 2026-11-08: "there is now too much of a gap to the right of attachments.
    // even it out a little bit more between left and right sides. just have the carets be barely to the
    // side of"; 2026-11-11: "There's still extra space on the right". The room around each chip in the
    // text (markdownField.css .acpmux-md-inline), the caret after the last of two. `trailing-8` is what
    // shipped before: all 8px after the chip, none before it. The even ones split a room between the
    // two sides: 2px a side, 3px a side, and 4px a side (the default, the sent bubble's 4px).
    ...Object.fromEntries(
      (
        [
          [
            "trailing-8",
            { start: "0px", end: "8px" },
            "Before: all 8px of room after each chip and none before it, so the caret after a chip stood 8px off and the text before it touched it.",
          ],
          ["even-2", { room: "4px" }, "2px each side of each chip: the caret all but touches it."],
          ["even-3", { room: "6px" }, "3px each side of each chip."],
          [
            "even-4",
            { room: "8px" },
            "4px each side of each chip (the default): the caret and the text stand as far from it on the left as on the right, and two chips are 8px apart, as in a sent bubble.",
          ],
        ] as const
      ).map(([name, room, note]) => [
        `attachment-inline-caret-${name}`,
        {
          note: `Leo, 2026-11-08: "even it out a little bit more between left and right sides. just have the carets be barely to the side of". ${note} The prompt's text gains no space.`,
          snapshot: chat(finished),
          ready: { draft: "Which layout reads better?" },
          play: async (ctx: PlayContext) => {
            const style = ctx.document.documentElement.style;
            if ("room" in room) style.setProperty("--acpmux-inline-room", room.room);
            else {
              style.setProperty("--acpmux-inline-room-start", room.start);
              style.setProperty("--acpmux-inline-room-end", room.end);
            }
            await pasteTwoScreenshots(ctx);
            const field = ctx.find({ selector: ".acpmux-md-field" }) as MarkdownFieldElement;
            field.acpmuxMarkdownField!.focus();
            field.acpmuxMarkdownField!.setCaret("Which layout reads better?".length + 2);
          },
        },
      ]),
    ),
    "attachment-inline-reorder-hover": {
      note: "The pointer on the first screenshot: its small × shows in the top-right corner, and only there; the rest of the thumbnail is where a drag starts.",
      snapshot: chat(finished),
      ready: { draft: "Which layout reads better?" },
      play: async (ctx) => {
        await pasteTwoScreenshots(ctx);
        await ctx.hover({ selector: ".acpmux-md [data-inline-attachment] .acpmux-attachment-image" });
      },
    },
    "attachment-inline-arrow": {
      note: 'Leo: "i dont want left arrow to be selecting them??? just jump over them treat them like it\'s one character". The screenshot pasted after "Compare this", then Left: the caret jumps to before the chip, which stays unselected. Right jumps back after it; Shift+arrow takes it as one unit.',
      snapshot: chat(finished),
      ready: { draft: "Compare this with the previous result." },
      play: async (ctx) => {
        await pasteComparison(ctx);
        const editor = ctx.find({ selector: ".acpmux-md" });
        const view = ctx.document.defaultView!;
        editor.dispatchEvent(new view.KeyboardEvent("keydown", { key: "ArrowLeft", bubbles: true, cancelable: true }));
        await ctx.waitFor(() => !ctx.document.querySelector(".acpmux-md .ProseMirror-selectednode"));
      },
    },
    "attachment-inline-image-and-file": {
      note: 'Leo: "How many motherfucking times have I said, like the macOS fucking iMessage app?" A screenshot pasted after "Compare this" and a notes file pasted after "the notes in" sit in the text where they were pasted, as iMessage places them. With the strip view, both sit above the text.',
      snapshot: chat(finished),
      ready: { draft: "Compare this with the notes in and summarize." },
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const field = ctx.find({ selector: ".acpmux-md-field" }) as MarkdownFieldElement;
        const handle = field.acpmuxMarkdownField!;
        const paste = (file: File) => {
          const event = new view.Event("paste", { bubbles: true, cancelable: true });
          Object.defineProperty(event, "clipboardData", {
            value: { files: [file], types: ["Files"], getData: () => "" },
          });
          ctx.find({ selector: ".acpmux-md" }).dispatchEvent(event);
        };
        const canvas = ctx.document.createElement("canvas");
        canvas.width = 320;
        canvas.height = 180;
        const drawing = canvas.getContext("2d")!;
        drawing.fillStyle = "#5783b5";
        drawing.fillRect(0, 0, 320, 180);
        drawing.fillStyle = "white";
        drawing.font = "24px system-ui";
        drawing.fillText("Before and after", 36, 96);
        const blob = await new Promise<Blob>((resolve) => canvas.toBlob((value) => resolve(value!), "image/png"));
        handle.setCaret("Compare this".length);
        paste(new view.File([blob], "comparison.png", { type: "image/png" }));
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image img"));
        // An atom in the text is one position of the paragraph; the strip view adds none.
        const atoms = ctx.document.querySelectorAll("[data-inline-attachment]").length;
        handle.setCaret("Compare this with the notes in".length + atoms);
        paste(new view.File(["# Notes\nRetry after 5 failures.\n"], "notes.md", { type: "text/markdown" }));
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-link[data-saved]"));
      },
    },
    // #26545's review at 2b4ccd42: in the prompt, a PDF, a video and an image that cannot be drawn
    // keep the strip chip's preview, open, play and fallback (composer/inlineAttachments.tsx).
    "attachment-inline-pdf": {
      note: "Inline view: a kept draft's PDF in the prompt's text is the strip's PDF card (sheet, name, page count), and a click on its sheet opens the PDF viewer.",
      snapshot: chat(finished),
      ready: { draft: "Summarize the design notes." },
      native: { "chat.draftAttachments.get": [KEPT_PDF] },
      play: async (ctx) => {
        ctx.document.defaultView!.cmuxAcpmuxComposer?.({ attachmentView: "inline" });
        const card = "[data-inline-attachment] .acpmux-attachment-document[data-page-count='2']";
        await ctx.waitFor(() => ctx.document.querySelector(card));
        if (ctx.find({ selector: `${card} .acpmux-attachment-document-name` }).textContent !== "design-notes.pdf")
          throw new Error("the inline PDF card must name its file");
        await ctx.click({ selector: "[data-inline-attachment] .acpmux-attachment-document-open" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-pdf-viewer"));
      },
    },
    "attachment-inline-video": {
      note: "Inline view: a dropped screen recording in the prompt's text is the strip's video tile, its poster with a play glyph and 0:42; a click plays it in Quick Look.",
      snapshot: chat(finished),
      native: {
        "chat.attach.dropped": {
          items: [
            { path: "/Users/dev/Desktop/Screenshot.png", folder: false },
            { path: VIDEO_PATH, folder: false },
          ],
        },
        "video.info": VIDEO_INFO,
        "video.frames": VIDEO_FRAMES,
      },
      play: async (ctx) => {
        ctx.document.defaultView!.cmuxAcpmuxComposer?.({ attachmentView: "inline" });
        dropScreenshotAndVideo(ctx);
        // Both in the text and drawn (the screenshot's thumbnail is made off the main thread).
        await ctx.waitFor(() => ctx.document.querySelectorAll("[data-inline-attachment] img").length === 2);
        await ctx.waitFor(() => ctx.document.querySelector("[data-inline-attachment] .acpmux-attachment-video img"));
        if (ctx.find({ selector: "[data-inline-attachment] .acpmux-attachment-video-length" }).textContent !== "0:42")
          throw new Error("the inline video tile must show its length");
        // The screenshot's loading tile became its narrower thumbnail as the waits ended: let that
        // frame's shift report before the hover is measured.
        const view = ctx.document.defaultView!;
        await new Promise((done) => view.requestAnimationFrame(() => view.requestAnimationFrame(done)));
        await ctx.hover({ selector: "[data-inline-attachment] .acpmux-attachment-video" });
      },
    },
    "attachment-inline-image-failed": {
      note: "Inline view: a kept draft's image whose bytes cannot be drawn says Couldn't load image in the prompt's text, as the strip's does, with only its x: drawing the same bytes again draws nothing more, so there is no Retry.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      ready: { draft: "What is in this screenshot?" },
      native: { "chat.draftAttachments.get": [KEPT_BROKEN_IMAGE] },
      play: async (ctx) => {
        ctx.document.defaultView!.cmuxAcpmuxComposer?.({ attachmentView: "inline" });
        const tile = "[data-inline-attachment] .acpmux-attachment-image-failed";
        await ctx.waitFor(() => ctx.document.querySelector(tile));
        const chip = ctx.find({ selector: tile });
        if (chip.querySelector(".acpmux-attachment-failed-text")?.textContent !== "Couldn't load image")
          throw new Error("an inline image that cannot be drawn must say Couldn't load image");
        if (chip.querySelectorAll("button").length !== 1)
          throw new Error("an inline image that cannot be drawn must offer no button but its remove");
        if (!chip.querySelector("button.acpmux-attachment-remove[aria-label]"))
          throw new Error("an inline image that cannot be drawn must keep its remove button");
        await ctx.hover({ selector: tile });
      },
    },
    "attachment-reorder": {
      note: "Leo, 2026-10-24: \"we ought to be able to drag and reorder images if we're seeing the non-inline attachment composer\". Three pasted screenshots; the first is being dragged past the second (it lifts and moves as the pointer goes), and the prompt sends them in the strip's order. Option-Left/Right moves a focused chip.",
      snapshot: chat(finished),
      play: async (ctx) => {
        // The strip view (Settings): this state shows the strip; inline is the default.
        ctx.document.defaultView!.cmuxAcpmuxComposer?.({ attachmentView: "strip" });
        const view = ctx.document.defaultView!;
        const files = await Promise.all(
          ["#5b8def", "#e0a84f", "#62b67a"].map(async (color, index) => {
            const canvas = ctx.document.createElement("canvas");
            canvas.width = 480;
            canvas.height = 300;
            const context = canvas.getContext("2d")!;
            context.fillStyle = color;
            context.fillRect(0, 0, 480, 300);
            const blob = await new Promise<Blob>((resolve) => canvas.toBlob((png) => resolve(png!), "image/png"));
            return new view.File([blob], `Screenshot ${index + 1}.png`, { type: "image/png" });
          }),
        );
        const paste = new view.Event("paste", { bubbles: true, cancelable: true });
        Object.defineProperty(paste, "clipboardData", { value: { files, types: ["Files"] } });
        ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
        // The strip's chips: the text keeps each one's place in a hidden atom of its own.
        await ctx.waitFor(
          () => ctx.document.querySelectorAll(".acpmux-attachments .acpmux-attachment-image img").length === 3,
        );
        const chips = [...ctx.document.querySelectorAll<HTMLElement>(".acpmux-attachments .acpmux-attachment-image")];
        const from = chips[0]!.getBoundingClientRect();
        const to = chips[1]!.getBoundingClientRect();
        const at = (x: number) => ({
          clientX: x,
          clientY: from.top + from.height / 2,
          pointerId: 1,
          button: 0,
          buttons: 1,
          bubbles: true,
        });
        chips[0]!.dispatchEvent(new view.PointerEvent("pointerdown", at(from.left + from.width / 2)));
        chips[0]!.dispatchEvent(new view.PointerEvent("pointermove", at(from.left + from.width / 2 + 8)));
        chips[0]!.dispatchEvent(new view.PointerEvent("pointermove", at(to.right - 4)));
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-slot[data-dragging]"));
      },
    },
    "attachment-failed": {
      note: 'A file whose upload failed (here the app could not save it: the disk is full) keeps loading while it is uploaded again on its own; once that has lasted (at once here) its tile says "Still trying to upload…" and why in its tooltip, with only its ×, never a Retry (Leo, 2026-11-22: "vacuous decisions like that should be just done").',
      snapshot: chat(finished),
      native: { "chat.upload.begin": { nativeError: { code: "io", userMessage: "The disk is full." } } },
      play: async (ctx) => {
        // The strip view (Settings): this state shows the strip; inline is the default.
        ctx.document.defaultView!.cmuxAcpmuxComposer?.({ attachmentView: "strip" });
        const view = ctx.document.defaultView!;
        const files = [
          // Not a picture after all: it goes as a file, and the app refuses it.
          new view.File([new Uint8Array(64).fill(7)], "Screenshot.png", { type: "image/png" }),
          new view.File([new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0xff])], "build-logs.zip", {
            type: "application/zip",
          }),
        ];
        const paste = new view.Event("paste", { bubbles: true, cancelable: true });
        Object.defineProperty(paste, "clipboardData", { value: { files, types: ["Files"] } });
        ctx.find({ selector: ".acpmux-md" }).dispatchEvent(paste);
        await ctx.waitFor(() => ctx.document.querySelectorAll(".acpmux-attachment[data-still-trying]").length === 2);
        for (const tile of ctx.document.querySelectorAll<HTMLElement>(".acpmux-attachment[data-still-trying]")) {
          const title = tile.getAttribute("title") ?? "";
          if (!title.startsWith("Still trying to upload") || !title.includes("The disk is full."))
            throw new Error(`a still-trying tile's tooltip must say so and why, not ${JSON.stringify(title)}`);
          if (tile.getAttribute("aria-busy") !== "true") throw new Error("a still-trying tile keeps loading");
          if (tile.querySelectorAll("button").length !== 1) throw new Error("a still-trying tile offers only its ×");
        }
      },
    },
    "image-original-failed": {
      note: "A pasted screenshot whose full-size original the app could not save: its preview stays staged and still sends, the original is uploaded again on its own, and once that has lasted (at once here) a small mark in its corner says so, its tooltip why; no Retry.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      native: { "chat.upload.begin": { nativeError: { code: "io", userMessage: "The disk is full." } } },
      play: async (ctx) => {
        const view = ctx.document.defaultView!;
        const canvas = new view.OffscreenCanvas(320, 200);
        const paint = canvas.getContext("2d")!;
        paint.fillStyle = "#3a7bd5";
        paint.fillRect(0, 0, 320, 200);
        paint.fillStyle = "#ffffff";
        paint.fillRect(40, 60, 240, 16);
        const file = new view.File([await canvas.convertToBlob({ type: "image/png" })], "screenshot.png", {
          type: "image/png",
        });
        pasteFiles(ctx, [file]);
        await ctx.waitFor(() =>
          ctx.document.querySelector(".acpmux-attachment-image .acpmux-attachment-original-still"),
        );
        const badge = ctx.find({ selector: ".acpmux-attachment-original-still" });
        if (!badge.getAttribute("title")?.includes("The disk is full."))
          throw new Error("the still-uploading mark's tooltip must say why the original failed");
        if (badge.closest("button") || badge.querySelector("button"))
          throw new Error("the still-uploading mark is no button: there is nothing to decide");
      },
    },
    draft: {
      note: "A draft the tab inherited (markdown, two lines).",
      ready: { draft: "Also add a **circuit breaker** after `5` failures.\nKeep the POST rule as is." },
      snapshot: chat(finished),
    },
    "long-draft": {
      note: "A long draft: the field grows to its limit, then scrolls.",
      ready: {
        draft: Array.from(
          { length: 18 },
          (_, index) => `Line ${index + 1}: keep the retry rules and the tests in sync with the docs.`,
        ).join("\n"),
      },
      snapshot: chat(finished),
    },
    "long-draft-light": {
      note: "The capped long draft in the light theme proof matrix.",
      ready: {
        draft: Array.from(
          { length: 18 },
          (_, index) => `Line ${index + 1}: keep the retry rules and the tests in sync with the docs.`,
        ).join("\n"),
      },
      snapshot: chat(finished, { summary: { ...chat(finished).summary!, ...composerControls } }),
    },
    "long-draft-dark": {
      note: "The capped long draft in the dark theme proof matrix.",
      ready: {
        draft: Array.from(
          { length: 18 },
          (_, index) => `Line ${index + 1}: keep the retry rules and the tests in sync with the docs.`,
        ).join("\n"),
      },
      snapshot: chat(finished, { summary: { ...chat(finished).summary!, ...composerControls } }),
    },
    working: {
      note: "A turn running: Send becomes Stop.",
      snapshot: chat(working, { isWorking: true }),
    },
    // Leo 2026-11-03: mid-turn the empty prompt keeps Claude desktop's placeholder; Send names the keys.
    "working-hint-steer": {
      note: "A turn running for an agent that steers: the empty prompt says Type / for commands; Send's tooltip names ↩ steer and ⌘↩ queue.",
      snapshot: steering(true),
    },
    "working-hint-queue": {
      note: "The same for an agent that cannot steer: nothing sent stops the turn, so the empty prompt says it queues.",
      snapshot: steering(false),
    },
    "working-stop": {
      note: "Play: stop a running turn; Stop leaves after the host acknowledges cancellation, and with no draft the mic alone keeps the right edge.",
      snapshot: chat(working, { isWorking: true }),
      afterCall: { "chat.cancel": chat(working, { isWorking: false }) },
      checks: {
        layoutShiftMax: {
          value: 0.001,
          reason: "Stopping updates the location picker busy state and permits its subpixel compositor adjustment.",
        },
      },
      play: async (ctx) => {
        await ctx.click({ role: "button", name: "Stop" });
        await ctx.waitFor(() => !ctx.document.querySelector(".acpmux-cancel"));
      },
    },
    "working-escape-armed": {
      note: "Play: the first Esc of the double press. Stop keeps its plain square glyph and footprint and takes the theme's accent; its name and the placeholder say Esc again stops (Leo 2026-10-21: no discs).",
      snapshot: chat(working, { isWorking: true }),
      play: async (ctx) => {
        await ctx.click({ selector: COMPOSER_MD });
        await ctx.press("Escape");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cancel[data-escape-armed] svg"));
      },
    },
    // Leo 2026-10-21: "IDK IF IM ACTUALLY STOPPING YOU". Stop (or Esc) sent, the turn not ended yet.
    "working-stopping": {
      note: "Stop or Esc was sent and the agent has not ended its turn yet: Stop turns and the empty prompt says Stopping…, until the turn ends.",
      snapshot: chat(working, { isWorking: true, stopping: true }),
    },
    "working-steer": {
      note: "A prompt typed while the turn runs: Stop's slot turns into the one Send (after the mic in Codex, ↵ before it in Claude), which puts the prompt into the turn as Return does (read when the agent's current step ends); ⌘Return queues it for after the turn; its tooltip names both keys. No second ↵ control (Leo 2026-10-31).",
      snapshot: steering(true),
      ready: { draft: "Use the new tokenizer instead" },
      play: async (ctx) => {
        await ctx.waitFor(() => {
          const sends = ctx.document.querySelectorAll(".acpmux-composer-actions :is(.acpmux-send, .acpmux-cancel)");
          const send = sends[0];
          const mic = ctx.document.querySelector(".acpmux-composer-actions .acpmux-fit-mic");
          if (sends.length !== 1 || !send || !mic || send.getAttribute("title") !== "↩ steer · ⌘↩ queue") return false;
          const sendBox = send.getBoundingClientRect();
          const micBox = mic.getBoundingClientRect();
          return ctx.document.querySelector('[data-composer-look="codex"]')
            ? sendBox.left >= micBox.right
            : sendBox.right <= micBox.left;
        });
      },
    },
    "working-queue": {
      note: "The same for an agent that cannot steer: the one Send queues, as Return and ⌘Return do.",
      snapshot: steering(false),
      ready: { draft: "Use the new tokenizer instead" },
    },
    queued: {
      note: "Two prompts waiting for the running turn on the composer's top edge, as ChatGPT and Codex draw them: one muted line each, cut with an ellipsis, a hairline between them, no header and no number. Their actions show on hover.",
      snapshot: chat(working, {
        isWorking: true,
        queue: [
          { id: "q1", prompt: "Then add a test for the 429 path" },
          { id: "q2", prompt: "And update the README" },
        ],
      }),
    },
    "queued-from-agent": {
      note: "Another agent's message waiting behind the turn: no queue row; it waits in the transcript's one collapsed group after the turn, no Read after this turn, its actions (Copy; ⋯ Send now, Dismiss) on its line (QueuedMessageCard.tsx). The person's prompt is the queue's one row, unchanged.",
      snapshot: chat(working, {
        isWorking: true,
        queue: [
          {
            id: "q1",
            prompt: QUEUED_MESSAGE,
            message: { name: "coord-deputy", sessionId: "s-deputy", text: QUEUED_MESSAGE, raw: QUEUED_MESSAGE },
          },
          { id: "q2", prompt: "And update the README" },
        ],
      }),
    },
    "queued-from-agent-open": {
      note: "Play: the waiting agent's message opened in the transcript: its whole text as Markdown in the panel under its line.",
      snapshot: chat(working, {
        isWorking: true,
        queue: [
          {
            id: "q1",
            prompt: QUEUED_MESSAGE,
            message: { name: "coord-deputy", sessionId: "s-deputy", text: QUEUED_MESSAGE, raw: QUEUED_MESSAGE },
          },
          { id: "q2", prompt: "And update the README" },
        ],
      }),
      play: async (ctx) => {
        // It waits as its own line; with others it waits in their one collapsed group (PendingMessagesCard.tsx).
        if (ctx.document.querySelector(".cv-pending__toggle")) await ctx.click({ selector: ".cv-pending__toggle" });
        await ctx.waitFor(() =>
          ctx.document.querySelector('[data-queued-message="q1"] :is(.cv-agentmsg__toggle, .cv-disclosure__toggle)'),
        );
        await ctx.click({ selector: '[data-queued-message="q1"] :is(.cv-agentmsg__toggle, .cv-disclosure__toggle)' });
        await ctx.waitFor(() =>
          ctx.document.querySelector(
            '[data-queued-message="q1"] :is(.cv-agentmsg__toggle, .cv-disclosure__toggle)[aria-expanded="true"]',
          ),
        );
      },
    },
    "queued-from-agent-lane-report": {
      note: "Leo's lane report reference waiting behind a running turn: its received line in the transcript; opened, the From line, rendered Markdown table and links, whole.",
      snapshot: chat(working, {
        isWorking: true,
        queue: [
          {
            id: "q-lane-report",
            prompt: QUEUED_LANE_REPORT,
            message: {
              name: "cx3-s71-jank",
              sessionId: "lane-jank",
              text: QUEUED_LANE_REPORT,
              raw: QUEUED_LANE_REPORT,
            },
          },
        ],
      }),
    },
    // Each queued row shows Steer, the pencil and the trash can; no ⋯ menu (2026-11-28).
    "queued-actions": {
      note: "Play: the pointer over a queued prompt shows its actions: Steer (its ↪ glyph and its word), a pencil that takes it back into the composer to edit, and a trash can that deletes it; plain glyphs, a soft pill on hover only. Focus in the row shows them too.",
      snapshot: { ...steering(true), queue: waiting.slice(0, 2) },
      play: async (ctx) => {
        await ctx.hover({ selector: '.acpmux-queued[data-prompt-id="q1"] .acpmux-queued-text' });
      },
    },
    "queued-actions-menu": {
      note: "Play: a right-click on a queued prompt opens its menu: Steer, Edit message, Open in side chat (where the chat opens side chats), Turn off queueing, the moves and Delete.",
      snapshot: { ...steering(true), queue: waiting.slice(0, 2) },
      play: async (ctx) => {
        await openQueuedRowMenu(ctx, "q1");
      },
    },
    "queued-cancel-edit": {
      note: "Play: the pencil on an unread queued prompt withdraws it from the queue and restores its text in the composer; it is a real cancel-and-edit, so the queued row disappears.",
      snapshot: chat(working, {
        isWorking: true,
        queue: [
          { id: "q1", prompt: "Then add a test for the 429 path" },
          { id: "q2", prompt: "And update the README" },
        ],
      }),
      native: { "chat.queue.remove": { removed: true } },
      play: async (ctx) => {
        await ctx.hover({ selector: '.acpmux-queued[data-prompt-id="q1"] .acpmux-queued-text' });
        await ctx.click({ selector: '.acpmux-queued[data-prompt-id="q1"] [data-action="cancel-edit"]' });
        await ctx.waitFor(
          () =>
            !ctx.document.querySelector('.acpmux-queued[data-prompt-id="q1"]') &&
            ctx.document.querySelector(".acpmux-composer-prompt .acpmux-md-root")?.textContent?.trim() ===
              "Then add a test for the 429 path",
        );
      },
    },
    "queued-images": {
      note: "A prompt queued with two screenshots: small thumbnails under its text, each opening the image viewer.",
      snapshot: chat(working, { isWorking: true, queue: [pictured, { id: "q2", prompt: "And update the README" }] }),
    },
    "queued-videos": {
      note: 'Leo\'s message with three screen recordings (23 frames), queued behind a running turn: three tiles in one row, each video one tile at its first frame with its length (Leo, 2026-11-05: "uh this was a weird preview idk i guess i accidentally queued?").',
      snapshot: chat(working, { isWorking: true, queue: [withVideos, { id: "q2", prompt: "And update the README" }] }),
    },
    "queued-images-edit": {
      note: "Play: Edit message (the right-click menu) on a queued prompt with images: each thumbnail shows its remove control; removing one and saving keeps the other.",
      snapshot: chat(working, { isWorking: true, queue: [pictured, { id: "q2", prompt: "And update the README" }] }),
      native: { "chat.queue.edit": { ok: true } },
      play: async (ctx) => {
        await openQueuedRowMenu(ctx, "q1");
        await ctx.click({ role: "menuitem", name: /^Edit message/ });
        await ctx.waitFor(() => ctx.document.querySelectorAll(".acpmux-queued-image-remove").length === 2);
      },
    },
    "queued-paused": {
      note: "A turn failed with prompts queued: the note names the turn's error, and they wait under it, in order, until Resume. A prompt sent meanwhile runs now.",
      snapshot: (() => {
        const failed = steering(true);
        return {
          ...failed,
          isWorking: false,
          rows: [
            ...failed.rows,
            {
              id: "summary-failed",
              version: 1,
              at: 1,
              kind: "turnSummary",
              status: "failed",
              error: "429 Too Many Requests: the account is rate limited",
            },
          ],
          summary: { ...failed.summary!, status: "ready", queuePaused: true },
          queue: waiting,
        };
      })(),
    },
    "queued-rate-held": {
      note: "Messages sent while the account's rate limit holds the chat wait in the queue as ordinary rows, under one note that says when they go in (the reset's clock time, local). Nothing reads Steering: they were not steered.",
      snapshot: (() => {
        const held = steering(true);
        return {
          ...held,
          isWorking: false,
          summary: { ...held.summary!, status: "ready", rateLimitedUntil: Date.now() + 29 * 60_000 },
          queue: waiting,
        };
      })(),
    },
    "queued-keyboard": {
      note: "Play: ↑ from the empty prompt reaches the last queued prompt, ↑ again the one before; Return edits it in its row (Return saves, Esc cancels). On a row, ⌥↑/⌥↓ move it and Delete removes it; ⌘Return does nothing there (Steer is the row's button).",
      snapshot: { ...steering(true), queue: waiting },
      play: async (ctx) => {
        await ctx.click({ selector: ".acpmux-composer-prompt" });
        await ctx.press("ArrowUp");
        await ctx.press("ArrowUp");
        await ctx.press("Enter");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-queued-edit"));
      },
    },
    "history-recall": {
      checks: SEND_ARRIVES,
      note: "Play: ↑ from the empty prompt brings back the chat's last prompt, ↑ again the one before, ↓ steps forward and past the newest empties the prompt, as in Codex and Claude Code. The older prompt has Markdown characters the field escapes. A prompt being typed is never replaced.",
      snapshot: chat([
        user("Fix arr[0] and the 2 * 3 case in fetch_helper_retry", 6),
        assistant("Added retries with exponential backoff.", 5),
        user("Then add a test for the 429 path", 3),
        assistant("Added the test.", 2),
      ]),
      play: async (ctx) => {
        const prompt = () =>
          ctx.document.querySelector(".acpmux-composer-prompt .acpmux-md-root")?.textContent?.trim() ?? "";
        await ctx.click({ selector: ".acpmux-composer-prompt" });
        await ctx.press("ArrowUp");
        await ctx.waitFor(() => prompt() === "Then add a test for the 429 path");
        await ctx.press("ArrowUp");
        await ctx.waitFor(() => prompt() === "Fix arr[0] and the 2 * 3 case in fetch_helper_retry");
        await ctx.press("ArrowDown");
        await ctx.waitFor(() => prompt() === "Then add a test for the 429 path");
        await ctx.press("ArrowDown");
        await ctx.waitFor(() => prompt() === "");
        await ctx.type("draft");
        await ctx.press("ArrowUp");
        await ctx.waitFor(() => prompt() === "draft");
      },
    },
    "history-recall-older-page": {
      checks: {
        layoutShiftMax: {
          value: 0.12,
          reason: "The delayed older page intentionally inserts transcript rows above the composer.",
        },
      },
      note: "Play: recall C, then an older page arrives while the field still shows it; ↑ continues with B instead of jumping to A.",
      snapshot: chat(historyPageRows),
      play: async (ctx) => {
        const prompt = () =>
          ctx.document.querySelector(".acpmux-composer-prompt .acpmux-md-root")?.textContent?.trim() ?? "";
        await ctx.click({ selector: ".acpmux-composer-prompt" });
        await ctx.press("ArrowUp");
        await ctx.waitFor(() => prompt() === "C: add the 429 test");
        // Model the transcript page arriving after the user has started browsing. Row ids for B and
        // C are kept from the mounted snapshot; only the older A turn is prepended.
        await new Promise((resolve) => setTimeout(resolve, 120));
        const bridge = (
          ctx.document.defaultView as unknown as {
            cmuxAcpmuxBridge?: { receive(snapshot: AcpmuxSnapshot): void };
          }
        ).cmuxAcpmuxBridge;
        if (!bridge) throw new Error("gallery pane bridge is unavailable");
        bridge.receive(chat(historyPageOlderRows));
        // Prove the prepend arrived before exercising recall. Without this wait, a dropped bridge
        // update would leave the original B,C snapshot in place and still make the next ↑ return B.
        await ctx.waitFor(() => ctx.document.querySelector(`[data-row-id="${historyPageOlderRows[0]!.id}"]`));
        await ctx.press("ArrowUp");
        await ctx.waitFor(() => prompt() === "B: update the retry helper");
      },
    },
    "queued-steering": {
      note: "A prompt sent now (its Steer button) to an agent that cannot steer waits first in the queue as an ordinary row (no Steering label, no Steer button) and runs next; the turn runs on. The queued prompts follow it, one muted line each.",
      snapshot: chat(working, {
        isWorking: true,
        queue: [{ id: "q0", prompt: "Stop and fix the space thing first", next: true }, ...waiting],
      }),
    },
    "steer-waiting-stack": {
      note: "Two steers the agent has not read, one after the other: each footer contains only Send now and remove until the steer is sent or read.",
      snapshot: waitingSteers(),
      play: async (ctx) => {
        await ctx.hover({ text: "Use the cache dir, not tmp" });
        const lines = [...ctx.document.querySelectorAll(".cv-user__pending")];
        if (lines.length !== 2) throw new Error(`expected two Send now marks, found ${lines.length}`);
        for (const line of lines) {
          if (line.querySelector(".cv-user__read")) throw new Error("a queue footer still has a read receipt");
          const actions = line.parentElement;
          if (!actions?.classList.contains("cv-user__actions")) throw new Error("Send now is not in the action row");
          if (actions.firstElementChild !== line) throw new Error("Send now does not lead the action row");
          if (!actions.previousElementSibling?.classList.contains("cv-user__bubble"))
            throw new Error("Send now action row is not under the bubble");
        }
      },
    },
    // Leo, 2026-10-24: "where's the, like, X button? All I see is the send now. There's no, like,
    // you know, sort of retract and send now."
    "steer-waiting-x": {
      note: "Play: hover a steer Claude has not read, in a Claude Code chat under its own family name (claude-sr2): Send now and the X (take it back to edit) are its complete action row.",
      snapshot: waitingSteerSr2(),
      play: async (ctx) => {
        await ctx.hover({ text: "Also keep the old flag working" });
        const pending = ctx.document.querySelector(".cv-user__pending");
        if (!pending?.querySelector(".cv-user__send-now")) throw new Error("no Send now on the waiting steer");
        if (!pending.querySelector(".cv-user__take-back")) throw new Error("no X on the waiting steer");
      },
    },
    // Leo, 2026-10-24: "after i clicked send now and it worked it should just disappear" and "with
    // the animation as well".
    "steer-send-now-leaves": {
      note: "Play: Send now on a steer Claude has not read: acpmux accepts delivery, and Send now and the X are replaced by normal hover actions while the steer still waits for Claude to read it. The action row keeps its line: the bubble, the row and the transcript do not move.",
      snapshot: waitingSteerSr2(),
      native: { "chat.queue.edit": { ok: true } },
      play: async (ctx) => {
        await ctx.hover({ text: "Also keep the old flag working" });
        const steer = ctx.find({ text: "Also keep the old flag working" }).closest(".cv-user");
        const actions = steer?.querySelector<HTMLElement>(".cv-user__actions");
        const before = actions?.getBoundingClientRect();
        await ctx.click({ selector: ".cv-user__send-now" });
        await ctx.waitFor(() => !ctx.document.querySelector(".cv-user__pending"));
        const after = actions?.getBoundingClientRect();
        if (!before || !after || before.top !== after.top || before.height !== after.height)
          throw new Error("the steer's action row moved when Send now left");
      },
    },
    "steer-send-now-queued-after-steer": {
      note: "Play: an earlier steer Claude has not read, and a prompt queued after it. Send now on the queued prompt makes it a steer the agent reads with the earlier one at its next step: neither offers Send now or the X again, and both show their normal hover actions.",
      snapshot: steerThenQueued(false),
      native: { "chat.queue.edit": { ok: true } },
      afterCall: { "chat.queue.edit": steerThenQueued(true) },
      play: async (ctx) => {
        await ctx.hover({ text: "Then add a test for the 429 path" });
        await ctx.click({ selector: ".acpmux-queued-steer" });
        // The queued prompt is now a steer in the transcript, under the earlier one.
        await ctx.waitFor(() =>
          [...ctx.document.querySelectorAll(".cv-user")].some((n) => n.textContent?.includes("Then add a test")),
        );
        // Neither steer offers Send now or the X again: the earlier one goes in with it.
        if (ctx.document.querySelector(".cv-user__send-now, .cv-user__take-back"))
          throw new Error("a steer sent now still shows Send now or the X");
      },
    },
    "steer-marks": {
      note: "Unread steers show only queue controls. Sent or read prompts show normal hover actions without checks or state dots.",
      snapshot: steerMarks(),
    },
    "steer-read-hover": {
      note: "Hover a read steer: only age, Copy, Retry and available message actions remain.",
      snapshot: steerMarks(),
      play: async (ctx) => {
        await ctx.hover({ text: "Use the cache dir, not tmp" });
        const steer = ctx.find({ text: "Use the cache dir, not tmp" }).closest(".cv-user");
        if (steer?.querySelector(".cv-user__pending, .cv-user__read, .cv-user__dot"))
          throw new Error("a read steer still has queue controls or state marks");
      },
    },
    "queued-long": {
      note: 'Many queued prompts fold: the next two show, then one "3 more queued" row. The cut-off one shows a tooltip on hover and opens whole on click.',
      snapshot: chat(working, {
        isWorking: true,
        queue: [
          { id: "q1", prompt: "Then add a test for the 429 path" },
          {
            id: "q2",
            prompt:
              "Once the retries land, go through every caller of the fetch helper and make sure none of them retries on its own as well, then check the upload path and the sync worker for the same pattern, write down which ones you changed and why, and summarize what changed",
          },
          { id: "q3", prompt: "And update the README" },
          { id: "q4", prompt: "Run the whole suite" },
          { id: "q5", prompt: "Open a PR" },
        ],
      }),
      play: async (ctx) => {
        // Target the queue row itself so the pointer enters the span that owns the truncation
        // check; a text target can resolve to the row or a parent in the gallery driver.
        await ctx.hover({ selector: '.acpmux-queued[data-prompt-id="q2"] .acpmux-queued-text' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-queued-text[title]"));
      },
    },
    "queued-long-open": {
      note: 'Play: "3 more queued" opens the whole queue in place, in order, and reads Show less; it closes back the same way.',
      snapshot: chat(working, {
        isWorking: true,
        queue: [
          { id: "q1", prompt: "Then add a test for the 429 path" },
          { id: "q2", prompt: "Check every caller of the fetch helper for its own retries" },
          { id: "q3", prompt: "And update the README" },
          { id: "q4", prompt: "Run the whole suite" },
          { id: "q5", prompt: "Open a PR" },
        ],
      }),
      play: async (ctx) => {
        await ctx.click({ selector: ".acpmux-queue-fold" });
        await ctx.waitFor(() => ctx.document.querySelectorAll(".acpmux-queued").length === 5);
      },
    },
    "queued-long-open-glass": {
      note: 'Play: the opened long queue in the tray strip over a see-through window (layout pass, 2026-10-20). The band and its "Show less" line are one glass surface, the card\'s tone at its 60%, inset as the tray, and the last row shows whole.',
      snapshot: chat(working, {
        isWorking: true,
        queue: [
          { id: "q1", prompt: "Then add a test for the 429 path" },
          { id: "q2", prompt: "Check every caller of the fetch helper for its own retries" },
          { id: "q3", prompt: "And update the README" },
          { id: "q4", prompt: "Run the whole suite" },
          { id: "q5", prompt: "Open a PR" },
        ],
      }),
      play: async (ctx) => {
        const root = ctx.document.documentElement;
        root.setAttribute("data-top-strip", "tray");
        root.setAttribute("data-cmux-see-through", "");
        await ctx.click({ selector: ".acpmux-queue-fold" });
        await ctx.waitFor(() => ctx.document.querySelectorAll(".acpmux-queued").length === 5);
      },
    },
    "queued-send-remove": {
      note: "Play: remove the first waiting prompt from its row, then Stop: the turn ends and the next prompt is sent. Neither moves the composer, the transcript or the rows below.",
      snapshot: chat(working, { isWorking: true, queue: waiting }),
      native: { "chat.queue.remove": { removed: true }, "chat.queue.edit": { ok: true } },
      afterCall: {
        // acpmux ends the turn and starts the next queued prompt (q2): its rows join the transcript.
        "chat.cancel": chat(
          [
            working[0]!,
            { ...working[1]!, version: 2, streaming: false },
            user("And update the README", 0),
            assistant("Looking at the README…", 0, { streaming: true }),
          ],
          { isWorking: true, queue: waiting.slice(2) },
        ),
      },
      play: async (ctx) => {
        await ctx.hover({ text: "Then add a test for the 429 path" });
        await ctx.click({ selector: '.acpmux-queued[data-prompt-id="q1"] [data-action="delete"]' });
        await ctx.waitFor(() => ctx.document.querySelectorAll(".acpmux-queued").length === 2);
        await ctx.click({ role: "button", name: "Stop" });
        await ctx.waitFor(() => ctx.document.querySelectorAll(".acpmux-queued").length === 1);
      },
    },
    "codex-model": {
      note: "Another harness and model in the chips.",
      snapshot: chat(finished, { harness: "codex", model: "gpt-6-astra", title: "Codex chat" }),
    },
    // A Codex chat on a Cloud machine (remoteEditing.ts): a team machine's wire refuses it, the
    // person's own machine (`ownerCloud`) sends.
    "codex-cloud-team": {
      note: "A Codex chat on a team Cloud machine: no Send, and a note says this agent cannot be driven from here.",
      ready: { draft: "Add retries with backoff to the fetch helper" },
      snapshot: cloudCodex(),
    },
    "codex-cloud-own": {
      note: "A Codex chat on the person's own Cloud machine: the normal composer, with Send.",
      ready: { draft: "Add retries with backoff to the fetch helper" },
      snapshot: cloudCodex(true),
    },
    // The location row is a new chat's only (locationRow.ts): these show it before the first send.
    "tray-long-branch": {
      note: "A new chat's location row keeps a long branch readable without moving the composer.",
      ready: { newSession: true, cwd: CWD },
      snapshot: onBranch("feature/composer-location-tray"),
    },
    "docked-400": {
      note: "A new chat's location row at a 400px dock width.",
      ready: { newSession: true, cwd: CWD },
      snapshot: onBranch("feature/composer-location-tray"),
    },
    "wide-760": {
      note: "The composer card and a new chat's location row at the 760px wide proof width.",
      ready: { newSession: true, cwd: CWD },
      snapshot: onBranch("feature/composer-location-tray"),
    },
    "folder-menu": {
      note: "Play: open the footer's folder menu; it draws above the whole card, opaque, rows legible.",
      ready: { newSession: true, cwd: CWD },
      snapshot: noChat([session({ sessionId: "older", title: "An older chat" })], {
        summary: { sessionId: "", cwd: CWD, harness: "claude", model: "claude-opus-5-5", effort: "high" },
      }),
      play: async (ctx) => {
        await ctx.click({ selector: ".acpmux-composer-context .acpmux-location-button" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-location-menu, [role='dialog']"));
      },
    },
    "add-menu": {
      note: "Play: open +; Attach files or images comes first and opens the file chooser, the Search section offers Search chats and Search pages, and the menu rises out of +.",
      snapshot: chat(finished, {
        commands: [{ name: "compact", description: "Clear conversation history but keep a summary in context" }],
      }),
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.waitFor(() => ctx.document.querySelector('.acpmux-composer-plus [data-value="add.files"]'));
        // The Search section: Search chats and Search pages open the app's palette pages.
        for (const id of ["agentPane.searchChats", "history.search"])
          if (!ctx.document.querySelector(`.acpmux-composer-plus [data-value="${id}"]`))
            throw new Error(`the + menu lost ${id}`);
      },
    },
    // Leo, 2026-10-31: "our + button is ass" / "inside chat and in the composer it's ass". The chat
    // advertises 30 skills (synthetic names), Plan and Goal: + lists attach, then Plan, Goal, @, then one
    // Commands and skills… row, then the searches, each row one line, in a bounded panel; no skill is
    // a row (recent ones: gallery agent-pane.composer-plus).
    "add-menu-skills": {
      note: "Play: open + in a chat with 30 skills, Plan and Goal: attach rows, then Plan, Goal, Mention, then one Commands and skills… row (no skill rows), then Search; icon, title and a muted description on one line, in a bounded panel.",
      snapshot: ((base) => ({
        ...base,
        summary: {
          ...base.summary!,
          promptCapabilities: { image: true },
          modes: {
            currentModeId: "default",
            availableModes: [
              { id: "default", name: "Ask before edits" },
              { id: "plan", name: "Plan" },
            ],
          },
        },
      }))(
        chat(finished, {
          commands: [
            { name: "goal", description: "Set a goal for this chat", source: "agent" },
            { name: "compact", description: "Clear conversation history but keep a summary in context" },
            ...Array.from({ length: 30 }, (_, index) => ({
              name: `${["cloud", "deploy", "review", "search", "docs"][index % 5]}-skill-${index + 1}`,
              description: `Sample skill ${index + 1}: a long description that runs past the menu's right edge`,
              source: "skill" as const,
            })),
          ],
        }),
      ),
      native: { "composer.capture": null },
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.waitFor(() => ctx.document.querySelector('.acpmux-composer-plus [data-value="add.files"]'));
        // test/composer-plus-menu-shape.browser.test.ts holds the shape: no skill rows, one-line rows,
        // a bounded panel. The play only opens it, so the same state draws the menu before the fix.
        const rows = [...ctx.document.querySelectorAll<HTMLElement>(".acpmux-composer-plus .acpmux-menu-item")];
        for (const id of [
          "add.files",
          "add.screenshot",
          "add.window",
          "add.recording",
          "add.mode.plan",
          "add.goal",
          "add.mention",
        ])
          if (!rows.some((row) => row.dataset.value === id)) throw new Error(`the + menu lost ${id}`);
      },
    },
    // cx-ncc.71 (Codex parity): + > Attach Screenshot… and Attach Window… take a capture through the
    // host (macOS screencapture's own region or window pick) and attach it as an image chip.
    "attach-screenshot": {
      composerLook: "claude",
      note: "Play: + > Attach Screenshot… asks the host for a region capture, attaches the image it returns and puts focus back in the prompt.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      checks: {
        anchorMovePx: {
          value: 78,
          reason:
            "The attached image's compact thumbnail row (a 64 px thumbnail 8 px under the top, the text 6 px under it; Leo, 2026-10-18) opens above the prompt, the same growth a pasted image makes.",
        },
        layoutShiftMax: { value: 0.07, reason: "The thumbnail row the capture adds above the prompt." },
      },
      native: {
        "composer.capture": {
          name: "Screenshot.png",
          mimeType: "image/png",
          data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
        },
      },
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.click({ selector: '.acpmux-composer-plus [data-value="add.screenshot"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image img[src^='data:image/png']"));
        // Back in the prompt, to type about the capture (the + menu does not take focus back).
        await ctx.waitFor(() => ctx.document.activeElement?.closest(".acpmux-composer-prompt"));
        const log = (ctx.document.defaultView as unknown as { cmuxGalleryLog: { method: string; params?: unknown }[] })
          .cmuxGalleryLog;
        const asked = log.find(({ method }) => method === "composer.capture");
        if ((asked?.params as { mode?: string } | undefined)?.mode !== "screen")
          throw new Error(`capture asked ${JSON.stringify(asked)}`);
      },
    },
    "attach-window-cancelled": {
      note: "Play: + > Attach Window… that the person cancels attaches nothing, shows no error and puts focus back in the prompt.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      native: { "composer.capture": null },
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.click({ selector: '.acpmux-composer-plus [data-value="add.window"]' });
        const log = (ctx.document.defaultView as unknown as { cmuxGalleryLog: { method: string; params?: unknown }[] })
          .cmuxGalleryLog;
        await ctx.waitFor(() =>
          log.some(
            ({ method, params }) => method === "composer.capture" && (params as { mode?: string })?.mode === "window",
          ),
        );
        await new Promise((resolve) => setTimeout(resolve, 200));
        if (ctx.document.querySelector(".acpmux-attachment-image, .acpmux-attachment-note"))
          throw new Error("a cancelled capture attached something or showed a note");
        if (!ctx.document.activeElement?.closest(".acpmux-composer-prompt"))
          throw new Error("a cancelled capture left focus off the prompt");
      },
    },
    // Leo, 2026-11-07 (ask-b640c4d6fa): "could we also have a more native screenshot/screensharer
    // (ergonomic one)/video recording of the app type thing/route?" + > Record Screen… opens the
    // system's Screenshot toolbar in its video mode (AgentPaneCapture.swift); the host keeps the
    // movie in ~/Movies/cmux and answers its path, which goes in as a video chip.
    "record-screen": {
      note: "Play: + > Record Screen… asks the host for a recording (mode video); the movie it kept comes back by its path and goes in as a video chip with its poster and length, wearing cmux as its source, and focus goes back to the prompt.",
      snapshot: chat(finished),
      checks: {
        anchorMovePx: {
          value: 30,
          reason:
            "The recording's video chip goes in at the caret and the prompt grows by its row, the same growth a dropped recording makes.",
        },
        layoutShiftMax: { value: 0.02, reason: "The video chip's row the recording adds to the prompt." },
      },
      native: {
        "composer.capture": {
          path: RECORDING_PATH,
          name: RECORDING_PATH.split("/").pop(),
          mimeType: "video/quicktime",
          source: { name: "cmux" },
        },
        "video.info": VIDEO_INFO,
        "video.frames": VIDEO_FRAMES,
      },
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.click({ selector: '.acpmux-composer-plus [data-value="add.recording"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-video img"));
        await ctx.waitFor(() => ctx.document.activeElement?.closest(".acpmux-composer-prompt"));
        const log = (ctx.document.defaultView as unknown as { cmuxGalleryLog: { method: string; params?: unknown }[] })
          .cmuxGalleryLog;
        const asked = log.find(({ method }) => method === "composer.capture");
        if ((asked?.params as { mode?: string } | undefined)?.mode !== "video")
          throw new Error(`capture asked ${JSON.stringify(asked)}`);
        if (
          !log.some(({ method, params }) => method === "video.info" && JSON.stringify(params).includes("Movies/cmux"))
        )
          throw new Error("the recording's poster was not read from where the host kept it");
      },
    },
    "record-screen-cancelled": {
      note: "Play: + > Record Screen… that the person closes without recording attaches nothing, shows no error and puts focus back in the prompt.",
      snapshot: chat(finished),
      native: { "composer.capture": { cancelled: true } },
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.click({ selector: '.acpmux-composer-plus [data-value="add.recording"]' });
        const log = (ctx.document.defaultView as unknown as { cmuxGalleryLog: { method: string; params?: unknown }[] })
          .cmuxGalleryLog;
        await ctx.waitFor(() => log.some(({ method }) => method === "composer.capture"));
        await new Promise((resolve) => setTimeout(resolve, 200));
        if (ctx.document.querySelector(".acpmux-attachment-video, .acpmux-attachment-image, .acpmux-attachment-note"))
          throw new Error("a cancelled recording attached something or showed a note");
        if (!ctx.document.activeElement?.closest(".acpmux-composer-prompt"))
          throw new Error("a cancelled recording left focus off the prompt");
      },
    },
    "record-screen-still": {
      note: "Play: in the toolbar Record Screen… opens, the person takes a still instead; the host answers it as a screenshot and it goes in as an image chip.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      checks: {
        anchorMovePx: {
          value: 78,
          reason: "The attached image's thumbnail row opens above the prompt, the same growth Attach Screenshot makes.",
        },
        layoutShiftMax: { value: 0.07, reason: "The thumbnail row the capture adds above the prompt." },
      },
      native: {
        "composer.capture": {
          name: "Screenshot 2026-11-10 10.02.11.png",
          mimeType: "image/png",
          data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
          source: { name: "cmux" },
        },
      },
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.click({ selector: '.acpmux-composer-plus [data-value="add.recording"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image img[src^='data:image/png']"));
      },
    },
    "record-screen-cloud-chat": {
      note: "Play: a Cloud chat's + menu offers Attach Screenshot… but no Record Screen…: a recording goes by its path on this Mac, which the Cloud machine cannot read.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        cloudCodex(),
      ),
      native: { "composer.capture": null },
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.waitFor(() => ctx.document.querySelector('.acpmux-composer-plus [data-value="add.screenshot"]'));
        if (ctx.document.querySelector('.acpmux-composer-plus [data-value="add.recording"]'))
          throw new Error("a Cloud chat offered Record Screen…");
      },
    },
    "attach-screenshot-oversized": {
      note: "Play: + > Attach Screenshot… of a capture over the 5 MiB image cap attaches it like a pasted image: its thumbnail, with the full original saved to the chat for the agent. Never refused for its size.",
      snapshot: ((base) => ({ ...base, summary: { ...base.summary!, promptCapabilities: { image: true } } }))(
        chat(finished),
      ),
      checks: {
        anchorMovePx: {
          value: 78,
          reason: "The attached image's thumbnail row opens above the prompt, the same growth a pasted image makes.",
        },
        layoutShiftMax: { value: 0.07, reason: "The thumbnail row the capture adds above the prompt." },
      },
      native: {
        // A noise PNG no encoder shrinks under the cap, made when the pane asks for it.
        "composer.capture": () => {
          const canvas = document.createElement("canvas");
          // 1800 x 1300 opaque noise: about 7 MB of RGB that no PNG filter or deflate shrinks.
          canvas.width = 1800;
          canvas.height = 1300;
          const context = canvas.getContext("2d")!;
          const pixels = context.createImageData(canvas.width, canvas.height);
          let seed = 0x9e3779b9;
          for (let at = 0; at < pixels.data.length; at += 4) {
            seed ^= seed << 13;
            seed ^= seed >>> 17;
            seed ^= seed << 5;
            pixels.data[at] = seed & 255;
            pixels.data[at + 1] = (seed >>> 8) & 255;
            pixels.data[at + 2] = (seed >>> 16) & 255;
            pixels.data[at + 3] = 255;
          }
          context.putImageData(pixels, 0, 0);
          const data = canvas.toDataURL("image/png").slice("data:image/png;base64,".length);
          return { name: "Screenshot 2026-10-11 14.32.05.png", mimeType: "image/png", data };
        },
      },
      play: async (ctx) => {
        await ctx.click({ selector: PLUS_PICKER });
        await ctx.click({ selector: '.acpmux-composer-plus [data-value="add.screenshot"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-attachment-image img"));
        const log = (ctx.document.defaultView as unknown as { cmuxGalleryLog: { method: string; params?: unknown }[] })
          .cmuxGalleryLog;
        // The original streams to the chat through the staged upload, as a pasted image's does.
        await ctx.waitFor(() => log.some(({ method }) => method === "chat.upload.finish"), { capMs: 30_000 });
        const begun = log.find(({ method }) => method === "chat.upload.begin")?.params as
          | { name?: string; size?: number }
          | undefined;
        if (begun?.name !== "Screenshot 2026-10-11 14.32.05.png" || !(Number(begun.size) > 5 * 1024 * 1024))
          throw new Error(`the capture's original was not saved: ${JSON.stringify(begun)}`);
        if (ctx.document.querySelector(".acpmux-attachment-note"))
          throw new Error("an oversized capture must not show a refusal note");
      },
    },
    "context-breakdown": {
      note: "Play: rest the pointer on the context ring after a first message on Codex; the glass card shows the share and tokens used and the window as a bar.",
      snapshot: chat(finished, {
        summary: {
          sessionId: "gallery-context",
          harness: "codex",
          model: "gpt-5.5",
          cwd: CWD,
          turnCount: 1,
          usage: { used: 25_300, size: 258_400 },
        },
      }),
      play: async (ctx) => {
        await ctx.hover({ selector: "button.acpmux-context-ring" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-context-card"));
      },
    },
    "slash-menu": {
      note: "Play: type / in the prompt; the agent's command menu opens.",
      snapshot: chat(finished, {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "init", description: "Initialize a new CLAUDE.md file with codebase documentation" },
          { name: "review", description: "Review a pull request" },
        ],
      }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/");
        await ctx.waitFor(() => ctx.document.querySelector("[role='listbox'], [role='menu']"));
      },
    },
    "composer-outcome-hints-now": {
      note: "Current arm: the composer keeps its existing placeholder and menu rows.",
      experiments: { "composer-outcome-hints": "now" },
      snapshot: chat(finished, {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "review", description: "Review a pull request" },
        ],
      }),
    },
    "composer-outcome-hints-agent": {
      note: "Agent-only arm: the empty composer names Claude Code.",
      experiments: { "composer-outcome-hints": "agent" },
      snapshot: chat(finished, {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "review", description: "Review a pull request" },
        ],
      }),
    },
    "composer-outcome-hints-modes": {
      note: "Agent + modes arm: the empty composer names Claude Code and shows / and @.",
      experiments: { "composer-outcome-hints": "modes" },
      snapshot: chat(finished, {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "review", description: "Review a pull request" },
        ],
      }),
    },
    "composer-outcome-hints-outcomes": {
      note: "Outcome arm: type / to see every command's description and the highlighted row's Return action.",
      experiments: { "composer-outcome-hints": "outcomes" },
      snapshot: chat(finished, {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "review", description: "Review a pull request" },
          { name: "skill-review", description: "Insert a review workflow", source: "skill" },
        ],
      }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
      },
    },
    // Leo 2026-11-22 09:50Z: "50020 prob dont do as default bc we can err on the side of being more
    // minimal/assuming people more or less know what to do. but this is good as tips". The tip arms
    // keep today's placeholder and rows; the tip itself (arm `tip`) is ui.feature-tip's composer-hints.
    "composer-outcome-hints-hint": {
      note: "Tip (b) at rest: today's placeholder and rows, a quiet ? before the context ring.",
      experiments: { "composer-outcome-hints": "hint" },
      snapshot: chat(finished, { commands: OUTCOME_HINT_COMMANDS }),
    },
    "composer-outcome-hints-hint-shown": {
      note: "Tip (b) pressed: the long placeholder, then / shows every description and Return's keycap.",
      experiments: { "composer-outcome-hints": "hint" },
      snapshot: chat(finished, { commands: OUTCOME_HINT_COMMANDS }),
      play: async (ctx) => {
        await ctx.click({ selector: ".acpmux-composer-hints-toggle" });
        await ctx.waitFor(() => ctx.document.querySelector("[data-composer-hints='shown']"));
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu .acpmux-slash-keycap"));
      },
    },
    "composer-outcome-hints-option": {
      note: "Tip (c): today's / list; holding Option adds every description and Return's keycap, as the harness updates list shows its versions.",
      experiments: { "composer-outcome-hints": "option" },
      snapshot: chat(finished, { commands: OUTCOME_HINT_COMMANDS }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
        const view = ctx.document.defaultView!;
        view.dispatchEvent(new view.KeyboardEvent("keydown", { key: "Alt", altKey: true }));
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu .acpmux-slash-keycap"));
      },
    },
    "composer-outcome-hints-now-slash": {
      note: "Today's / list in the composer, for the tip arms' comparison.",
      experiments: { "composer-outcome-hints": "now" },
      snapshot: chat(finished, { commands: OUTCOME_HINT_COMMANDS }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
      },
    },
    // Leo 2026-10-22 (relayed by claude-sr2): "Match theirs: icon, plain name, a sentence saying what
    // selecting it does in the current state." Claude Code's `/fast` row as ChatGPT's Fast row.
    "slash-menu-fast-on": {
      note: "Play: type /fast in a Claude chat with Fast on; the row is the bolt, Fast, and what picking it does now: turn Fast off.",
      snapshot: fastChat("on"),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/fast");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
      },
    },
    "slash-menu-fast-off": {
      note: "Play: type / in a Claude chat with Fast off; the Fast row says picking it turns Fast on, among the other commands.",
      snapshot: fastChat("off"),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
      },
    },
    // Discovery without a bare "?" sheet (Leo 2026-11-22: "is there a /help? apparently not. welp. how
    // should we do things?"): the real /help, then three disposable prototypes (discoveryPrototypes.tsx)
    // mounted over the same chat for a taste pick.
    "discovery-help-sheet": {
      note: "Play: type /help and Return; the sheet lists the commands, the skills and the composer's keys, searchable.",
      snapshot: discoveryChat(),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/help");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
        await ctx.press("Enter");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-help-sheet [role='option']"));
      },
    },
    "discovery-hint-line": {
      note: "Prototype: a quiet line under the empty prompt names / @ ⌘↩ and /help.",
      snapshot: discoveryChat(),
      play: async (ctx) => {
        (await import("./discoveryPrototypes")).mountHintLine(ctx.document);
        await ctx.waitFor(() => ctx.document.querySelector("[data-prototype='hint-line']"));
      },
    },
    "discovery-modifier-overlay": {
      note: "Prototype: holding ⌘ a beat shows the composer's keys over the box; letting go hides them.",
      snapshot: discoveryChat(),
      play: async (ctx) => {
        (await import("./discoveryPrototypes")).mountModifierOverlay(ctx.document);
        await ctx.waitFor(() => ctx.document.querySelector("[data-prototype='modifier-overlay'] kbd"));
      },
    },
    "discovery-help-button": {
      note: "Prototype: a quiet ? before the context ring; pressing it opens /help.",
      snapshot: discoveryChat(),
      play: async (ctx) => {
        (await import("./discoveryPrototypes")).mountHelpButton(ctx.document);
        await ctx.waitFor(() => ctx.document.querySelector("[data-prototype='help-button']"));
        // What pressing it does: the same sheet as /help.
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/help");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
        await ctx.press("Enter");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-help-sheet [role='option']"));
      },
    },
    "slash-menu-full": {
      note: "Play: type / with an agent's full command list; in a small window the list goes past the window's edge (cx-6k6cg).",
      snapshot: chat(finished, {
        commands: [
          { name: "add-dir", description: "Add a new working directory" },
          { name: "agents", description: "Manage agent configurations" },
          { name: "clear", description: "Clear conversation history and free up context" },
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "config", description: "Open the config panel" },
          { name: "cost", description: "Show the total cost and duration of the current session" },
          { name: "doctor", description: "Diagnose and verify your installation" },
          { name: "init", description: "Initialize a new CLAUDE.md file with codebase documentation" },
          { name: "memory", description: "Edit memory files" },
          { name: "permissions", description: "Manage allow and deny tool permission rules" },
          { name: "review", description: "Review a pull request" },
          { name: "status", description: "Show the version, model, account and connectivity" },
        ],
      }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
      },
    },
    // Extension slash commands (cmux.composer.command/1): the daemon lists them (apps.composer.list),
    // composer/extensionCommands.ts reads its answer, and they sit in the same menu as the agent's,
    // labelled with the extension's name. Picking one writes its text over the typed /word.
    "slash-menu-extension-command": {
      note: "Play: type /st in a chat with an installed extension that adds /standup; the row is labelled Standup beside other sources, and picking it writes the extension's text in the prompt.",
      snapshot: chat(finished, {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "review", description: "Review a pull request" },
          ...extensionCommandsFrom({ commands: MOCK_COMPOSER_COMMANDS }),
        ],
      }),
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.click(prompt);
        await ctx.type("/st");
        // The tag shows when the list holds more than one source (cmux's own /status matches too).
        await ctx.waitFor(() =>
          [...ctx.document.querySelectorAll("#acpmux-slash-menu [role='option']")].some(
            (option) =>
              option.querySelector(".acpmux-slash-name")?.textContent === "/standup" &&
              ["Standup", undefined].includes(option.querySelector(".acpmux-slash-source")?.textContent?.trim()),
          ),
        );
      },
    },
    "slash-menu-extension-command-picked": {
      note: "Play: pick the extension's /standup with Enter; the prompt holds the extension's text, not /standup.",
      snapshot: chat(finished, {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          ...extensionCommandsFrom({ commands: MOCK_COMPOSER_COMMANDS }),
        ],
      }),
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.click(prompt);
        await ctx.type("/standup");
        await ctx.waitFor(() => ctx.document.querySelector("#acpmux-slash-menu [role='option']"));
        await ctx.press("Enter");
        await ctx.waitFor(() => ctx.find(prompt).textContent?.includes("Write my standup") === true);
        if (ctx.find(prompt).textContent?.includes("/standup"))
          throw new Error("the extension command's pick left /standup in the prompt");
      },
    },
    "slash-menu-keyboard": {
      note: "Play: Ctrl-J/Ctrl-K and arrows move the slash-command highlight, Enter picks it, and focus stays in the prompt.",
      snapshot: chat(finished, {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "init", description: "Initialize a new CLAUDE.md file with codebase documentation" },
          { name: "review", description: "Review a pull request" },
        ],
      }),
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("/");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-expanded") === "true");
        await ctx.waitFor(() => {
          const active = ctx.find(prompt).getAttribute("aria-activedescendant");
          return Boolean(active && ctx.document.getElementById(active));
        });
        const before = ctx.find(prompt).getAttribute("aria-activedescendant");
        await ctx.press("Control+j");
        await ctx.waitFor(() => {
          const active = ctx.find(prompt).getAttribute("aria-activedescendant");
          const option = active ? ctx.document.getElementById(active) : null;
          return Boolean(active && active !== before && option?.getAttribute("aria-selected") === "true");
        });
        await ctx.press("Control+k");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-activedescendant") === before);
        const active = ctx.find(prompt).getAttribute("aria-activedescendant");
        const selected = active ? ctx.document.getElementById(active)?.querySelector(".acpmux-slash-name") : null;
        const command = selected?.textContent?.trim();
        if (!command) throw new Error("slash command highlight has no command label");
        await ctx.press("Enter");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-expanded") === "false");
        if (ctx.document.activeElement !== ctx.find(prompt)) throw new Error("slash command pick lost prompt focus");
        if (!ctx.find(prompt).textContent?.includes(`${command} `))
          throw new Error("slash command pick did not update prompt");
      },
    },
    "slash-menu-skills-and-input": {
      note: "Play: the shared slash picker combines harness commands, skills and prompts; Shift-Enter keeps editing and Enter sends.",
      snapshot: chat(finished, {
        commands: [
          { name: "review", description: "Review the current changes", source: "agent" },
          { name: "$cmux-browser", description: "Use cmux browser controls", source: "skill" },
          { name: "daily-plan", description: "Plan the next work block", source: "prompt" },
        ],
      }),
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("/");
        // cmux's own commands (at least /import) share the menu, so find the fixture rows by name.
        const row = (name: string) =>
          [...ctx.document.querySelectorAll("#acpmux-slash-menu [role='option']")].find(
            (option) => option.querySelector(".acpmux-slash-name")?.textContent === `/${name}`,
          );
        const label = (name: string) => row(name)?.querySelector(".acpmux-slash-source")?.textContent ?? "";
        await ctx.waitFor(() => !!row("review") && !!row("$cmux-browser") && !!row("daily-plan"));
        if (label("$cmux-browser") !== "Skill") throw new Error("the skill row has no Skill label");
        if (label("daily-plan") !== "Prompt") throw new Error("the prompt row has no Prompt label");
        if (label("review") !== "") throw new Error("a harness command is labeled");
        await ctx.press("Escape");
        await ctx.press("Backspace");
        await ctx.waitFor(() => (ctx.find(prompt).textContent ?? "").trim() === "");
        await ctx.type("first line");
        await ctx.press("Shift+Enter");
        await ctx.type("second line");
        if (!ctx.find(prompt).textContent?.includes("first line"))
          throw new Error("Shift-Enter did not keep the draft");
        await ctx.press("Enter");
        await ctx.waitFor(() => (ctx.find(prompt).textContent ?? "").trim() === "");
      },
    },
    "search-files-key": {
      note: "Play: Search Files… (from the command palette in an agent chat, cx-ncc.69) opens the chat folder's file search with the keyboard in its field.",
      snapshot: chat(finished),
      play: async (ctx) => {
        // The prompt has the keyboard when the key comes in, as in a chat.
        await ctx.focus({ selector: "[contenteditable='true']" });
        const page = ctx.document.defaultView as unknown as { cmuxAcpmuxBridge?: { command?(name: string): void } };
        page.cmuxAcpmuxBridge?.command?.("searchFiles");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-file-search") !== null);
        await ctx.waitFor(() => ctx.document.activeElement === ctx.document.querySelector(".acpmux-file-search input"));
      },
    },
    "mention-picker": {
      checks: SEND_ARRIVES,
      note: "Play: type @read in the prompt (four letters list files); Ctrl-J/Ctrl-K move the file highlight, and Return writes @README.md into the prompt.",
      snapshot: chat(finished),
      native: {
        "file.search": {
          root: CWD,
          results: [
            { path: "README.md", matches: [0, 1, 2, 3] },
            { path: "src/reader.ts", matches: [4, 5, 6, 7] },
          ],
        },
      },
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("Fix @read");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-expanded") === "true");
        await ctx.waitFor(() =>
          Array.from(ctx.document.querySelectorAll(".acpmux-mention-row")).some((row) =>
            row.textContent?.includes("README.md"),
          ),
        );
        // The rows replace "Searching…" and the list grows up from the composer. waitFor answers
        // that DOM change before it paints, so without these frames the growth was measured as
        // Ctrl-J's layout shift. The list has opened at once with no entrance animation since #24980.
        const frame = () => new Promise((resolve) => ctx.document.defaultView!.requestAnimationFrame(resolve));
        await frame();
        await frame();
        const before = ctx.find(prompt).getAttribute("aria-activedescendant");
        await ctx.press("Control+j");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-activedescendant") !== before);
        await ctx.press("Control+k");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-activedescendant") === before);
        await ctx.press("Enter");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-expanded") === "false");
        if (!ctx.find(prompt).textContent?.includes("Fix @README.md"))
          throw new Error(`mention pick did not write the path: ${ctx.find(prompt).textContent}`);
        if (ctx.document.activeElement !== ctx.find(prompt)) throw new Error("mention pick lost prompt focus");
      },
    },
    "mention-escaped-path": {
      checks: SEND_ARRIVES,
      note: "Play: pick a path markdown escapes (src/__init__.py), then keep typing; the picker stays closed after the space it wrote.",
      snapshot: chat(finished),
      native: { "file.search": { root: CWD, results: [{ path: "src/__init__.py", matches: [6, 7, 8, 9] }] } },
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("Read @init");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mention-row[role=option]") !== null);
        await ctx.press("Enter");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-expanded") === "false");
        await ctx.type("now");
        await new Promise((resolve) => setTimeout(resolve, 300));
        if (!ctx.find(prompt).textContent?.includes("Read @src/__init__.py now"))
          throw new Error(`mention pick did not write the path: ${ctx.find(prompt).textContent}`);
        if (
          ctx.document.querySelector(".acpmux-mention-row") ||
          ctx.find(prompt).getAttribute("aria-expanded") === "true"
        )
          throw new Error("the picker reopened after the picked path's space");
      },
    },
    "mention-mid-word": {
      checks: SEND_ARRIVES,
      note: "Play: an @ inside a word (an email address) opens no file picker.",
      snapshot: chat(finished),
      native: { "file.search": { root: CWD, results: [{ path: "README.md" }] } },
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("mail me@rea");
        await new Promise((resolve) => setTimeout(resolve, 300));
        if (ctx.document.querySelector(".acpmux-mention-row")) throw new Error("an @ inside a word opened the picker");
      },
    },
    "mention-mixed": {
      checks: SEND_ARRIVES,
      note: "Play: type @proje beside other chats; the word names no plugin, so folders, then the chat folder's files list, matched letters bold, and no chat.",
      snapshot: mentionChat(),
      native: { "file.search": MENTION_FILES },
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("hey @proje");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mention-row[data-mention-kind='file']") !== null);
        const kinds = Array.from(
          ctx.document.querySelectorAll<HTMLElement>(".acpmux-mention-row"),
          (row) => row.dataset.mentionKind,
        );
        if (kinds.join(",") !== "folder,file,file,file,file,file,file")
          throw new Error(`the picker listed ${kinds.join(",")}`);
      },
    },
    "mention-session-pick": {
      checks: SEND_ARRIVES,
      note: "Play: type @coord, a word of another chat's title; the picker lists no chat, and says no files match.",
      snapshot: mentionChat(),
      native: { "file.search": { root: CWD, results: [] } },
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("Read @coord");
        await ctx.waitFor(
          () =>
            ctx.document.querySelector(".acpmux-mention-menu .acpmux-file-note")?.textContent === "No matching files",
        );
        const kinds = Array.from(
          ctx.document.querySelectorAll<HTMLElement>(".acpmux-mention-row"),
          (row) => row.dataset.mentionKind,
        );
        if (kinds.length > 0) throw new Error(`@coord listed ${kinds.join(",")}`);
      },
    },
    "mention-file-over-prompt-chat": {
      checks: SEND_ARRIVES,
      note: "Play: type @app.ts beside a chat named for a long prompt; no chat lists, and Return writes the file.",
      snapshot: (() => {
        const base = chat(finished);
        return {
          ...base,
          sessions: [
            ...base.sessions,
            session({
              sessionId: "5e6f7a8b-9c0d-4e1f-8a2b-3c4d5e6f7a8b",
              title:
                "Can you add a parser for the plist files and make sure the tests pass on every platform we support, then update the app docs",
              updatedAt: minutesAgo(5),
            }),
          ],
        };
      })(),
      native: { "file.search": { root: CWD, results: [{ path: "src/app.ts", matches: [4, 5, 6, 7, 8, 9] }] } },
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("Open @app.ts");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mention-row[data-mention-kind='file']") !== null);
        if (ctx.document.querySelector(".acpmux-mention-row[data-mention-kind='session']"))
          throw new Error("the picker listed a chat");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-activedescendant") === "acpmux-mention-0");
        await ctx.press("Enter");
        await ctx.waitFor(() => ctx.find(prompt).getAttribute("aria-expanded") === "false");
        if (!ctx.find(prompt).textContent?.includes("Open @src/app.ts"))
          throw new Error(`the pick wrote ${ctx.find(prompt).textContent}`);
      },
    },
    "mention-recent-chats": {
      checks: SEND_ARRIVES,
      note: "Play: a bare @ beside other chats lists the plugins, Computer Use then Browser Use, and no chat.",
      snapshot: mentionChat(),
      native: { "file.search": MENTION_FILES },
      play: async (ctx) => {
        const prompt = { selector: "[contenteditable='true']" } as const;
        await ctx.focus(prompt);
        await ctx.type("@");
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mention-row") !== null);
        const rows = Array.from(ctx.document.querySelectorAll<HTMLElement>(".acpmux-mention-row"));
        const listed = rows.map(
          (row) => `${row.dataset.mentionKind}:${row.querySelector(".acpmux-slash-name")?.textContent}`,
        );
        if (listed.join(",") !== "tool:Computer Use,tool:Browser Use")
          throw new Error(`a bare @ listed ${listed.join(",")}`);
      },
    },
    "slash-fork": {
      note: "Play: type /fork; the cmux-owned fork command appears with the harness commands.",
      snapshot: chat([...finished.slice(0, -1), summary(9, { status: "completed", seq: 12 })], {
        commands: [
          { name: "compact", description: "Clear conversation history but keep a summary in context" },
          { name: "review", description: "Review a pull request" },
        ],
      }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/fork");
        await ctx.waitFor(() =>
          Array.from(ctx.document.querySelectorAll(".acpmux-slash-name")).some((node) => node.textContent === "/fork"),
        );
      },
    },
    "slash-fork-side-always-listed": {
      note: 'Play: in a chat that cannot fork right now (no fork served here, no finished turn yet), /fork and /side are both still listed (cmux#65863: /fork read "No matching commands"); sending one says why.',
      snapshot: chat([user("hello", 2)], { canFork: false, commands: [] }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        for (const name of ["fork", "side"]) {
          await ctx.type(`/${name}`);
          await ctx.waitFor(() =>
            Array.from(ctx.document.querySelectorAll(".acpmux-slash-name")).some(
              (node) => node.textContent === `/${name}`,
            ),
          );
          for (let index = 0; index <= name.length; index += 1) await ctx.press("Backspace");
        }
      },
    },
    "slash-menu-cmux-descriptions": {
      note: "Play: type /; import starts a new chat with the transcript as its first prompt, and fork and side both fork into a side chat (one command, the same words, no argument hint).",
      snapshot: chat([...finished.slice(0, -1), summary(9, { status: "completed", seq: 12 })], { commands: [] }),
      play: async (ctx) => {
        await ctx.click({ selector: "[contenteditable='true']" });
        await ctx.type("/");
        const row = (name: string) =>
          [...ctx.document.querySelectorAll("#acpmux-slash-menu [role='option']")].find(
            (option) => option.querySelector(".acpmux-slash-name")?.textContent === `/${name}`,
          );
        await ctx.waitFor(() => !!row("import") && !!row("fork") && !!row("side"));
        // The highlighted row shows what it does; the others say it to a screen reader only.
        const said = (name: string) =>
          row(name)?.querySelector(".acpmux-slash-description")?.textContent ??
          row(name)?.getAttribute("aria-description");
        if (said("import") !== "Start a new chat with this transcript as its first prompt")
          throw new Error("/import description does not explain the transcript's first prompt");
        // /fork is /side by another name (cmux#65863), and /side reads as /fork does (#43977): the
        // same wording, and no dim argument hint between its name and its description.
        for (const name of ["fork", "side"])
          if (said(name) !== "Fork this turn into a side chat")
            throw new Error(`/${name} does not say it forks into a side chat`);
        for (const name of ["fork", "side"])
          if (row(name)?.querySelector(".acpmux-slash-hint"))
            throw new Error(`/${name} shows an argument hint the other row does not`);
      },
    },
    "reasoning-claude": {
      note: "Play: the model button reads Medium with no Fast word; its menu ends on a checked Fast mode row, and its effort levels (inline in the current row, or the Effort submenu) are the ones Opus 5.5 offers (Low, Medium, High, Max), with no Fast.",
      display: MENU_PICKER,
      snapshot: withSummary(chat(finished, { title: "Claude reasoning" }), {
        configOptions: [
          {
            id: "effort",
            name: "Reasoning",
            category: "thought_level",
            currentValue: "medium",
            options: [
              { value: "default", name: "Default" },
              { value: "low", name: "Low" },
              { value: "medium", name: "Medium" },
              { value: "high", name: "High" },
              { value: "xhigh", name: "Extra High" },
              { value: "max", name: "Max" },
            ],
          },
          CLAUDE_ULTRACODE_OFF,
          {
            id: "fast-mode",
            name: "Fast mode",
            category: "model_config",
            currentValue: "on",
            options: [
              { value: "off", name: "Off" },
              { value: "on", name: "On" },
            ],
          },
        ],
      }),
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelector(MODEL_DETAIL)?.textContent?.trim() === "Medium");
        if (ctx.document.querySelector(".acpmux-fast")) throw new Error("the composer must draw no speed bolt");
        await openModelMenu(ctx);
        const fast = ctx.document.querySelector(".acpmux-quick-menu .acpmux-quick-fast");
        if (fast?.getAttribute("aria-checked") !== "true")
          throw new Error("Fast mode must be a checked row of the menu");
        // The menu is open: a second press on the model button would close it.
        const levels = await openEffortSubmenu(ctx);
        // A submenu row names its level in its label; an inline segment in its aria-label ("Opus 5.5 · Low").
        const names = [...levels.querySelectorAll('[role="menuitemradio"]')].map(
          (node) =>
            node.querySelector(".acpmux-menu-label")?.textContent?.trim() ??
            node.getAttribute("aria-label")?.split(" · ").pop(),
        );
        // The fixture's Opus 5.5 offers Low, Medium, High and Max (no Extra High, so no Ultracode).
        const expected = ["Low", "Medium", "High", "Max"];
        if (names.join("|") !== expected.join("|")) throw new Error(`Effort lists ${names.join(", ")}`);
        if (levels.textContent?.includes("Fast")) throw new Error("Fast mode must live in one place, not in Effort");
      },
    },
    "reasoning-claude-default": {
      note: "Play: a chat on Claude Code's own level (default) on Opus 5.5 [1m]: the model button names the level it resolves to, Medium; the Effort submenu checks Medium and lists no Ultrathink.",
      display: MENU_PICKER,
      snapshot: withSummary(chat(finished, { title: "Claude default reasoning" }), {
        model: "claude-opus-5-5[1m]",
        configOptions: [
          {
            id: "effort",
            name: "Reasoning",
            category: "thought_level",
            currentValue: "default",
            // An older acpmux still lists Ultrathink, a prompt keyword: the menu drops it.
            options: ["default", "low", "medium", "high", "xhigh", "max", "ultrathink"].map((value) => ({ value })),
          },
          CLAUDE_ULTRACODE_OFF,
        ],
      }),
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelector(MODEL_DETAIL)?.textContent?.trim() === "Medium");
        const levels = await openEffortMenu(ctx);
        await ctx.waitFor(() =>
          levels.querySelector('[role="menuitemradio"][aria-checked="true"]')?.textContent?.includes("Medium"),
        );
        if (levels.textContent?.includes("Ultrathink")) throw new Error("Effort lists Ultrathink");
      },
    },
    "reasoning-codex": {
      note: "Play: Codex keeps Fast mode in the model button's menu as one toggle row; the composer has no separate lightning control.",
      display: MENU_PICKER,
      snapshot: withSummary(chat(finished, { harness: "codex", model: "gpt-6-astra", title: "Codex reasoning" }), {
        configOptions: [
          {
            id: "reasoning_effort",
            category: "thought_level",
            currentValue: "medium",
            options: ["low", "medium", "high", "xhigh", "max", "ultra"].map((value) => ({ value })),
          },
          {
            id: "fast-mode",
            category: "model_config",
            currentValue: "off",
            options: [
              { value: "off", name: "Off", description: "Default speed, normal usage" },
              { value: "on", name: "On", description: "1.5x speed, increased usage" },
            ],
          },
        ],
      }),
      play: async (ctx) => {
        if (ctx.document.querySelector(".acpmux-fast")) throw new Error("the composer must draw no speed bolt");
        await openModelMenu(ctx);
        const fast = ctx.document.querySelector<HTMLElement>(".acpmux-quick-menu .acpmux-quick-fast");
        if (!fast) throw new Error("Codex's model menu must expose Fast mode");
        if (fast.getAttribute("aria-checked") !== "false") throw new Error("Fast mode must start off");
        await ctx.click({ selector: ".acpmux-quick-menu .acpmux-quick-fast" });
        // The agent-pane snapshot is static; the live ComposerPickers fixture checks the
        // resulting Fast mode state. This play verifies the row is present and clickable.
      },
    },
    "model-menu-keyboard": {
      note: "Play: open the model button's menu, then More models (the full picker), and move its highlight with the keyboard.",
      checks: {
        layoutShiftMax: {
          value: 0.03,
          reason:
            "Opening the Older models fold inserts rows inside the fixed-height popup; the transcript and composer anchors must remain fixed.",
        },
      },
      snapshot: chat(finished, {
        harness: "claude",
        model: "claude-opus-5-5",
        title: "Model picker interaction",
      }),
      play: async (ctx) => {
        // A started chat's menu has no rail, so More models opens the full picker (Leo 2026-10-20).
        await openModelMenu(ctx);
        await ctx.click({ role: "menuitem", name: /^More models/ });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-model .acpmux-mp"));
        const search = ctx.find({ selector: ".acpmux-mp input[role=combobox]" });
        await ctx.waitFor(() => ctx.document.activeElement === search);
        const previous = search.getAttribute("aria-activedescendant");
        await ctx.press("ArrowDown");
        await ctx.waitFor(() => {
          const current = search.getAttribute("aria-activedescendant");
          return current !== previous && Boolean(current && ctx.document.getElementById(current));
        });
        // Past the visible rows the list follows the highlight (Lawrence 2026-10-09: it did not scroll).
        for (let step = 0; step < 14; step++) await ctx.press("ArrowDown");
        await ctx.waitFor(() => {
          const row = ctx.document.getElementById(search.getAttribute("aria-activedescendant") ?? "");
          const list = row?.closest(".acpmux-mp-models")?.parentElement;
          if (!row || !list) return false;
          const r = row.getBoundingClientRect();
          const v = list.getBoundingClientRect();
          return r.top >= v.top - 1 && r.bottom <= v.bottom + 1;
        });
      },
    },
    "picker-toggle": {
      note: "Play: open the permission picker, then press its trigger again; the menu closes and does not reopen on the same WebKit click.",
      snapshot: withSummary(chat(finished, { title: "Picker toggle" }), {
        sessionId: "gallery-picker-toggle",
        harness: "claude",
        model: "claude-opus-5-5",
        cwd: CWD,
        turnCount: 1,
        modes: composerControls.modes,
      }),
      play: async (ctx) => {
        const trigger = '[aria-label="Mode"]';
        await ctx.click({ selector: trigger });
        await ctx.waitFor(() => ctx.document.querySelector('[role="menu"] [role="menuitemradio"]'));
        await ctx.click({ selector: trigger });
        await ctx.waitFor(() => !ctx.document.querySelector('[role="menu"]'));
      },
    },
    "reasoning-menu": {
      note: "Play: open the model button's effort levels (inline in the current row, or its Effort submenu); they list only the model's levels and check the current one.",
      display: MENU_PICKER,
      snapshot: chat(finished, {
        summary: {
          sessionId: "gallery-reasoning",
          harness: "codex",
          model: "gpt-5.5",
          cwd: CWD,
          turnCount: 1,
          configOptions: [
            {
              id: "reasoning_effort",
              name: "Reasoning",
              category: "thought_level",
              currentValue: "high",
              options: [
                { value: "low", name: "Low" },
                { value: "medium", name: "Medium" },
                { value: "high", name: "High" },
                { value: "xhigh", name: "Extra high" },
              ],
            },
          ],
        },
      }),
      play: async (ctx) => {
        const levels = await openEffortMenu(ctx);
        await ctx.waitFor(() =>
          levels.querySelector('[role="menuitemradio"][aria-checked="true"]')?.textContent?.includes("High"),
        );
      },
    },
    "reasoning-none": {
      note: "A model whose only level is the agent's default: the model button names the model alone and its menu has no Effort row, never Default / Default.",
      snapshot: chat(finished, {
        summary: {
          sessionId: "gallery-reasoning-none",
          harness: "claude",
          model: "claude-opus-5-5",
          cwd: CWD,
          turnCount: 1,
          configOptions: [
            {
              id: "effort",
              name: "Effort",
              category: "thought_level",
              currentValue: "default",
              options: [{ value: "default", name: "Default" }],
            },
          ],
        },
      }),
    },
    "model-menu-starred": {
      note: "Play: open the model button's menu before the first send: its harness rail lists each harness, and a tab shows that harness's models in place.",
      checks: {
        layoutShiftMax: {
          value: 0.055,
          reason:
            "Filtering the model catalog reflows rows inside the fixed-height popup; the transcript and composer anchors must remain fixed.",
        },
      },
      // A chat before its first send: a started chat's model menu has no harness rail, so no
      // Starred tab (75bc9406caf7, #22226).
      ready: { newSession: true, cwd: CWD },
      snapshot: noChat([], {
        summary: { sessionId: "", cwd: CWD, harness: "claude", model: "claude-opus-5-5", effort: "high" },
      }),
      play: async (ctx) => {
        // A new chat's menu has a rail, so the button opens the columns.
        await ctx.click(MODEL_BUTTON);
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cols [role=listbox] [role=option]"));
        // The rail's tabs draw a mark alone; each names its harness.
        const codex = '.acpmux-cols-tab[aria-label="Codex"]';
        await ctx.click({ selector: codex });
        await ctx.waitFor(
          () =>
            ctx.find({ selector: codex }).getAttribute("aria-selected") === "true" &&
            ctx.document.querySelector(".acpmux-cols [role=listbox] [role=option]") !== null,
        );
      },
    },
    "model-switching": {
      note: "A switch from Claude Code to Codex is starting: the chip draws the Codex mark with its name, never one harness's mark beside another's name.",
      snapshot: chat(finished, {
        harness: "claude",
        model: "claude-opus-5-5",
        title: "Switching harness",
        switching: { harness: "codex", name: "Codex", phase: "starting" },
      }),
    },
    "model-switching-menu": {
      note: "Play: the same switch to Codex, its menu opened: the rail's Codex tab is selected and lists Codex's models, none of them checked, the harness the chip names (cmux#66540: the chip read Codex over Claude Code's tab with Opus 5.5 checked).",
      snapshot: chat(finished, {
        harness: "claude",
        model: "claude-opus-5-5",
        title: "Switching harness",
        switching: { harness: "codex", name: "Codex", phase: "starting" },
      }),
      play: async (ctx) => {
        await ctx.click(MODEL_BUTTON);
        await ctx.waitFor(
          () =>
            ctx.document.querySelector('.acpmux-cols-tab[aria-label="Codex"][aria-selected="true"]') !== null &&
            ctx.document.querySelector(".acpmux-cols [role=listbox] [role=option]") !== null,
        );
      },
    },
    "access-menu": {
      note: "A Claude chat's mode menu is Claude Code's own: Mode, then Auto (Recommended), Manual, Accept edits, Plan and Bypass permissions with their descriptions and keys 1 to 5, tight rows, the accent check on the chosen one. The button is the mode's symbol and its name, no pill at rest. Manual is hovered with a neutral wash; Bypass keeps only its check.",
      snapshot: chat(finished, {
        summary: {
          sessionId: "gallery-access",
          harness: "claude",
          family: "claude",
          model: "claude-opus-5-5",
          effort: "high",
          cwd: CWD,
          host: "This Mac",
          hostKind: "local",
          branch: "main",
          turnCount: 1,
          usage: { used: 48_000, size: 200_000 },
          promptCapabilities: { image: true },
          modes: {
            currentModeId: "bypassPermissions",
            // As acpmux reports a Claude chat (claude_stdio MODES).
            availableModes: [
              { id: "auto", name: "Auto", description: "Claude handles permission decisions" },
              { id: "default", name: "Manual", description: "Always ask before making changes" },
              { id: "acceptEdits", name: "Accept edits", description: "Automatically accept all file edits" },
              { id: "plan", name: "Plan", description: "Create a plan before making changes" },
              { id: "bypassPermissions", name: "Bypass permissions", description: "Accepts all permissions" },
            ],
          },
        },
      }),
      play: async (ctx) => {
        await ctx.click({ selector: '[aria-label="Mode"]' });
        await ctx.waitFor(() => ctx.document.querySelector('[role="menu"] [role="menuitemradio"]'));
        await ctx.hover({ role: "menuitemradio", name: /Manual/ });
      },
    },
    "access-menu-codex": {
      note: "A Codex chat's mode menu is Codex's own: How should actions be approved?, then Ask for approval (hand), Approve for me (terminal shield) and Full access (shield with !) with their descriptions. The button is the shield and Full access.",
      snapshot: chat(finished, {
        summary: {
          sessionId: "gallery-access-codex",
          harness: "codex",
          family: "codex",
          model: "gpt-6-astra",
          cwd: CWD,
          host: "This Mac",
          hostKind: "local",
          branch: "main",
          turnCount: 1,
          usage: { used: 48_000, size: 200_000 },
          promptCapabilities: { image: true },
          modes: {
            currentModeId: "agent-full-access",
            // As the Codex bridge reports it (cmux-codex-acp config.rs MODES), plus Codex's auto review.
            availableModes: [
              { id: "ask", name: "Ask", description: "Asks before every command and every edit" },
              {
                id: "read-only",
                name: "Read Only",
                description: "Reads files; asks before any edit or command that needs more",
              },
              {
                id: "agent",
                name: "Agent",
                description: "Edits and runs commands in the workspace; asks to go outside it",
              },
              { id: "auto-review", name: "Auto review" },
              {
                id: "agent-full-access",
                name: "Agent (full access)",
                description: "Edits and runs anything without asking",
              },
            ],
          },
        },
      }),
      play: async (ctx) => {
        await ctx.click({ selector: '[aria-label="Mode"]' });
        await ctx.waitFor(() => ctx.document.querySelector('[role="menu"] [role="menuitemradio"]'));
      },
    },
    "popup-surface": {
      note: "Every composer popup uses the shared glass surface: anchored above its chip, keyboard focus only, and the highlight remains visible while moving through rows.",
      display: MENU_PICKER,
      snapshot: chat(finished, {
        summary: {
          sessionId: "gallery-popup-surface",
          harness: "claude",
          model: "claude-opus-5-5",
          effort: "high",
          cwd: CWD,
          host: "This Mac",
          hostKind: "local",
          branch: "main",
          turnCount: 1,
          ...composerControls,
        },
      }),
      play: async (ctx) => {
        await ctx.click({ selector: '[aria-label="Mode"]' });
        await ctx.waitFor(() => ctx.document.querySelector('.ui-popup[role="menu"]'));
        const popup = ctx.document.querySelector<HTMLElement>('.ui-popup[role="menu"]');
        if (!popup) throw new Error("shared popup did not open");
        const style = ctx.document.defaultView!.getComputedStyle(popup);
        if (style.backdropFilter === "none" && style.getPropertyValue("-webkit-backdrop-filter") === "none")
          throw new Error("shared popup is missing glass material");
        if (!style.backgroundColor || style.backgroundColor === "rgba(0, 0, 0, 0)")
          throw new Error("shared popup is missing its themed surface fill");
        const box = ctx.find({ selector: ".acpmux-composer-box" });
        const boxStyle = ctx.document.defaultView!.getComputedStyle(box);
        if (!boxStyle.boxShadow || boxStyle.boxShadow === "none") throw new Error("composer surface has no soft edge");
        // The chat has a turn: no location strip at all (locationRow.ts), so nothing over the card.
        if (ctx.document.querySelector(".acpmux-composer-context"))
          throw new Error("a started chat still draws the location strip");
        if (ctx.document.querySelector(".acpmux-separator")) throw new Error("composer still has a stray divider");
        // The free space sits only between the left cluster and mic/Send (hq#1957 item 15).
        const actions = ctx.find({ selector: ".acpmux-composer-actions" });
        const bar = ctx.find({ selector: ".acpmux-composer-inner" });
        const leftItems = [...bar.children].filter((child) => child !== actions);
        const leftEnd = Math.max(...leftItems.map((child) => child.getBoundingClientRect().right));
        if (!(actions.getBoundingClientRect().left > leftEnd))
          throw new Error("composer controls lost the flexible gap between left and right groups");
        await ctx.press("ArrowDown");
        await ctx.press("Escape");
        await ctx.waitFor(() => !ctx.document.querySelector('.ui-popup[role="menu"]'));
        await openModelMenu(ctx);
        await ctx.waitFor(() => ctx.document.querySelector('.ui-popup[role="menu"] [role="menuitemradio"]'));
      },
    },
    disconnected: {
      note: "The daemon connection dropped.",
      snapshot: chat(finished, { connection: "disconnected" }),
    },
    // Leo 2026-10-29: "i literally can't stop you i clicked the stop button and it didnt do anything".
    "working-stop-reconnecting": {
      note: "Play: Stop while the pane reconnects to acpmux mid-turn (an acpmux restart): the app refuses the cancel, and the composer says Stopping… until the Stop goes out on the reconnect (stopThroughReconnect.ts).",
      snapshot: chat(working, { isWorking: true, connection: "disconnected" }),
      native: { "chat.cancel": { nativeError: { code: "native.not_connected" } } },
      play: async (ctx) => {
        await ctx.click({ role: "button", name: "Stop" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cancel[data-stopping]"));
      },
    },
  },
});

/// A chat snapshot with extra summary fields (the agent's config options).
function withSummary(
  snapshot: ReturnType<typeof chat>,
  summary: Partial<NonNullable<ReturnType<typeof chat>["summary"]>>,
): ReturnType<typeof chat> {
  return { ...snapshot, summary: { ...snapshot.summary!, ...summary } };
}

/// A Codex chat on the Cloud machine `cloud-1`, over the app's remote wire; `ownerCloud` when the
/// signed-in person owns that machine.
function cloudCodex(ownerCloud?: true): ReturnType<typeof chat> {
  const snapshot = chat(finished, {
    harness: "codex",
    model: "gpt-6-astra",
    title: "Codex chat",
    sessions: [
      session({ sessionId: SESSION_ID, title: "Codex chat", harness: "codex", host: "cloud-1", hostKind: "cloud" }),
    ],
    origin: "remote",
    ownerCloud,
  });
  return withSummary(snapshot, { host: "cloud-1", peer: "cloud-1", hostKind: "cloud" });
}

/// Every footer button (+, the one model button with its effort, the mode; Fast mode on, which only
/// the model button's menu shows), for the quiet-chips and composer-state variants.
function quietChips(): ReturnType<typeof chat> {
  return withSummary(chat(finished, { title: "Quiet chips" }), {
    modes: {
      currentModeId: "default",
      availableModes: [
        { id: "default", name: "Default", description: "Ask before sensitive actions." },
        { id: "full-access", name: "Full access", description: "Run actions without asking." },
      ],
    },
    configOptions: [
      {
        id: "effort",
        name: "Reasoning",
        category: "thought_level",
        currentValue: "medium",
        options: [
          { value: "low", name: "Low" },
          { value: "medium", name: "Medium" },
          { value: "high", name: "High" },
        ],
      },
      {
        id: "fast-mode",
        name: "Fast mode",
        category: "model_config",
        currentValue: "on",
        options: [
          { value: "off", name: "Off" },
          { value: "on", name: "On" },
        ],
      },
    ],
  });
}
