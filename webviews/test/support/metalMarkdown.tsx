// Replies with every kind of block and words, each drawn for the app as the page sends it (metalRows/md), and the
// pane state their chips read: the texts of the app's own fixture (metal-markdown.test.tsx). All of it is invented.
import type { ReactNode } from "react";
import { SimBuilder, type SimScenario } from "../../src/agent-session/acpmux/sim/script";
import type { MetalBlock, MetalInline, MetalPiece } from "../../src/agent-session/acpmux/metalRows/md/schema";
import type { MetalBatch, MetalRow } from "../../src/agent-session/acpmux/metalRows/schema";
import { call } from "./metalCalls";
import { metalRowsHarness, openAll } from "./metalRowsHarness";

const PLACE = "0123456789abcdef0123456789abcdef";
const HELPER = "3fa85f64-5717-4562-b3fc-2c963f66afa6";
export const REPOSITORY = "example-org/garden";
export const DOT = "data:image/png;base64,iVBORw0KGgo=";

/** One reply for each kind of block. */
export const BLOCKS = {
  paragraph: "The shed is dry.",
  "heading 1": "# Garden",
  "heading 2": "## Beds",
  "heading 3": "### North bed",
  "heading 5": "##### Small print",
  rule: "Above the hedge.\n\n---\n\nBelow it.",
  quote: "> Water early.\n>\n> Twice in a dry week.",
  bullets: "- oak\n- elm\n  - wych elm\n- ash",
  numbers: "3. dig\n4. plant",
  tasks: "- [x] rake\n- [ ] prune",
  table: "| Bed | Plants |\n| :-- | --: |\n| north | 12 |\n| south | **9** |",
  "table without a header": "| | |\n| --- | --- |\n| north | 12 |",
  code: "```swift\nlet beds = 4\nlet paths = 3\n```",
  "code without a language": "```\nwater the beds\n```",
  tree: "```\ngarden\n├── beds\n└── paths\n```",
  chart: "```mermaid\ngraph LR\n  shed --> beds\n```",
  preview: "```html\n<!doctype html><title>Garden</title><h1>Garden</h1>\n```",
  render: "```cmux-render\n<!doctype html><title>Garden</title><h1>Garden</h1>\n```",
  tour: '```cmux-tour\n{"summary": "A small garden.", "modules": [{"path": "beds/", "about": "What grows"}]}\n```',
  math: "$$\na^2 + b^2 = c^2\n$$",
  image: "![The shed](/garden/shed.png)",
  "two images": "Before: ![](/garden/before.png)\nAfter: ![](/garden/after.png)",
  "an image not found": "![The old gate](/garden/gone.png)",
  "an image on the web": "![The gate](https://example.com/gate.png)",
  "an image the reply holds": `![A dot](${DOT})`,
  clip: "https://example.com/shed.mp4",
  "two clips": "![Before](/garden/before.mp4) ![After](/garden/after.mp4)",
  "words with an image named": "The plan is in `/garden/plan.png` now.",
  footnotes: "Oaks live long[^1], elms less[^2].\n\n[^1]: Some reach a thousand years.\n[^2]: Since the disease.",
} as const;

/** One reply for each kind of words. */
export const SPANS = {
  bold: "The **shed** is dry.",
  italic: "The *shed* is dry.",
  "bold and italic": "The ***shed*** is dry.",
  struck: "The ~~shed~~ is dry.",
  code: "Run `rake` first.",
  "a line break": "The shed  \nis dry.",
  "a long word": "Read `beds/north/spring/planting-plan-for-the-first-week` today.",
  link: "See [the almanac](https://example.com/almanac).",
  "a styled link": "See [the **big** `almanac`](https://example.com/almanac).",
  "a bold link": "See **[the almanac](https://example.com/almanac)**.",
  "a bare address": "See https://example.com/almanac now.",
  "a site with a mark": "See [the paper](https://arxiv.org/abs/2401.00001).",
  "a pull request": `See https://github.com/${REPOSITORY}/pull/12 now.`,
  "a bare number": "That is #12.",
  "a link to a file": "See [the notes](notes.md).",
  path: "Open /garden/beds/north.md now.",
  "a path in code": "Open `/garden/beds/north.swift` now.",
  "a path with its line": "Open `/garden/beds/north.swift:12` now.",
  folder: "Open `/garden/beds/` now.",
  "a file outside": "Open `/meadow/plan.txt` now.",
  "a file that is missing": "Open `/garden/gone.txt` now.",
  "a file by its name": "In `/garden/beds/north.md` and `south.md`.",
  "an app link": "Open [the chat](cmux://session/unlisted-chat).",
  "a named place": `Open cmux://workspace/ws_${PLACE} now.`,
  "a labelled place": `Open [the beds](cmux://workspace/ws_${PLACE}) now.`,
  "a listed chat": "Open cmux://session/chat-beds now.",
  "a started chat": "Water the beds is running.",
  "a chat by its name": "Ask `shed/water` about it.",
  "a helper": `Ask \`${HELPER}\` about it.`,
  "a helper by its link": `Ask [the digger](conversation://${HELPER}).`,
  "a provider's file": "It gave `libfile_0123456789abcdef` back.",
  "an image in a line": "Look at ![the gate](/garden/gate.png) first.",
  ask: "Waiting for [your answer](cmux://needs-you/ask-1).",
  annotation: 'Done with :cmux-annotation{index="1" id="note-1"}.',
  time: "It ended at 2026-12-01T09:30:00Z.",
  math: "It is $a + b$ wide.",
  "math on its own line": "It is $$a + b$$ wide.",
} as const;

const inItem = (text: string) => `- An item.\n\n${text.replace(/^(?=.)/gm, "  ")}`;
const inQuote = (text: string) => `> A quote.\n>\n${text.replace(/^/gm, "> ")}`;

const NESTED_BLOCKS = [
  "paragraph",
  "heading 2",
  "quote",
  "bullets",
  "numbers",
  "tasks",
  "table",
  "code",
  "tree",
  "math",
  "image",
  "words with an image named",
] as const;

/** Each block that can stand in another, in an item and in a quote, one deep and two deep. */
export const NESTED: Record<string, string> = Object.fromEntries(
  NESTED_BLOCKS.flatMap((name) => {
    const text = BLOCKS[name];
    return [
      [`${name} in an item`, inItem(text)],
      [`${name} in a quote`, inQuote(text)],
      [`${name} in a quote in an item`, inItem(inQuote(text))],
      [`${name} in an item in a quote`, inQuote(inItem(text))],
    ];
  }),
);

/** A reply that streams: closed blocks, a list and a table that grow, a fence open for a while, a late answer. */
export const STREAMED = [
  "The plan is in `/meadow/late.txt`, **read** it.\n\n",
  "- dig the *north* bed\n- plant",
  " oaks\n- water\n\n| Bed | Plants |\n| --- | --- |\n| north |",
  " 12 |\n| south | 9 |\n\n```swift\nlet beds",
  " = 4\nlet paths = 3\n",
  "let gates = 1\n```\n\nThat is",
  " all, see #12[^1].\n\n[^1]: The notes.",
] as const;

const PATHS: Record<string, { place: "root" | "outside" | "missing"; folder: boolean }> = {
  "/meadow/plan.txt": { place: "outside", folder: false },
  "/meadow/late.txt": { place: "outside", folder: false },
  "/meadow/later.txt": { place: "outside", folder: false },
  "/garden/gone.txt": { place: "missing", folder: false },
  "/garden/gone.png": { place: "missing", folder: false },
  "/garden/beds/": { place: "root", folder: true },
};

/** The host's answer about each path; `held` ones wait for `release`. */
export function gardenHost(held: ReadonlySet<string> = new Set()) {
  let release = () => {};
  const released = new Promise<void>((done) => (release = done));
  const asked: string[] = [];
  const opened: unknown[] = [];
  /** What any picture the page asks for has in it; it is not there without. */
  const bytes: { of?: string } = {};
  /** Its videos, by path: what the host reads of each, and the URL it plays it by. */
  const videos = new Map<string, { info?: Record<string, unknown>; plays?: string }>();
  const host = async (method: string, params: Record<string, unknown>) => {
    if (method === "link.openPath" || method === "video.quickLook") opened.push(params);
    if (method === "image.load") return { src: bytes.of };
    if (method === "video.info") return videos.get(params.src as string)?.info;
    if (method === "media.load") return { src: videos.get(params.src as string)?.plays };
    if (method === "video.quickLook") return { ok: false };
    if (method !== "link.inspect") return undefined;
    const paths = params.paths as string[];
    asked.push(...paths);
    if (paths.some((path) => held.has(path))) await released;
    return {
      paths: Object.fromEntries(paths.map((path) => [path, PATHS[path] ?? { place: "root", folder: false }])),
      policy: { outsideRoots: "confirm", remoteImages: "click", clickFreeImageHosts: [], supportsFileLine: true },
    };
  };
  return { host, asked, opened, bytes, videos, release };
}

/** The pane's state around the transcript: a started chat, a helper, listed chats, a place. Undone by `clear`. */
export async function gardenPane() {
  const { StartedMentionsContext } = await import("../../src/agent-session/acpmux/started/startedSessionCardModel");
  const { SessionHoverContext } = await import("../../src/agent-session/acpmux/started/sessionHoverCardModel");
  const { SessionHoverStore } = await import("../../src/agent-session/acpmux/started/sessionHover");
  const { SubsessionContext, SubsessionStore } = await import("../../src/agent-session/acpmux/subagents/subsessions");
  const { HelperLinksContext, createHelperLinkIndex } =
    await import("../../src/agent-session/acpmux/conversation/helperLinks");
  const { ArtifactContext } = await import("../../src/agent-session/acpmux/conversation/artifactPreview");
  const { ImageViewerContext } = await import("../../src/agent-session/acpmux/conversation/imageViewerContext");
  const { TurnActionsContext } = await import("../../src/agent-session/acpmux/conversation/turnActions");
  const { setSessionRefResolver, resetSessionRefs } =
    await import("../../src/agent-session/acpmux/conversation/sessionRefs");
  const { rememberSentAnnotations } = await import("../../src/agent-session/acpmux/annotations/annotationModel");
  const { resetLinkStore } = await import("../../src/agent-session/acpmux/chips/linkStore");
  const { setLinkPlaces } = await import("../../src/agent-session/acpmux/chips/cmuxLinkPlaces");
  const opened: string[] = [];
  const open = (id: string) => void opened.push(id);
  const viewed: { src: string; alt: string; path?: string }[] = [];
  const view = (src: string, alt: string, path?: string) => void viewed.push({ src, alt, ...(path && { path }) });
  /** The pictures the prompts sent, by id; a read of one that is not there fails. */
  const sent = new Map<string, string>();
  const read: string[] = [];
  const actions = {
    promptImage: async (id: string) => {
      read.push(id);
      if (!sent.has(id)) throw new Error("not now");
      return sent.get(id);
    },
  };
  const chats = [
    { sessionId: "chat-beds", title: "Water the beds", harness: "codex", name: "beds" },
  ] as unknown as Parameters<InstanceType<typeof SessionHoverStore>["set"]>[0];
  const hovers = new SessionHoverStore();
  hovers.set(chats);
  const store = new SubsessionStore();
  store.set(chats);
  const helpers = createHelperLinkIndex([
    {
      id: HELPER,
      kind: "subagent",
      label: "Digger",
      detail: "Digs the beds",
      harness: "claude",
      ids: [HELPER],
      open: () => open(HELPER),
    },
  ]);
  setSessionRefResolver(async (query) =>
    query === "shed/water" ? { session: { sessionId: "chat-water", name: "water", host: "shed" } } : null,
  );
  setLinkPlaces([{ kind: "workspace", id: `ws_${PLACE}`, title: "Beds", host: "shed" }]);
  rememberSentAnnotations([{ id: "note-1", text: "the shed", annotation: "Is it dry?" }] as never);
  const started = {
    mentions: [{ text: "Water the beds", sessionId: "chat-beds", title: "Water the beds", state: "running" as const }],
    open,
  };
  const around = (transcript: ReactNode) => (
    <SubsessionContext.Provider value={{ store, open }}>
      <SessionHoverContext.Provider value={{ store: hovers, open }}>
        <HelperLinksContext.Provider value={helpers}>
          <ArtifactContext.Provider value={() => open("panel")}>
            <ImageViewerContext.Provider value={view}>
              <TurnActionsContext.Provider value={actions}>
                <StartedMentionsContext.Provider value={started}>{transcript}</StartedMentionsContext.Provider>
              </TurnActionsContext.Provider>
            </ImageViewerContext.Provider>
          </ArtifactContext.Provider>
        </HelperLinksContext.Provider>
      </SessionHoverContext.Provider>
    </SubsessionContext.Provider>
  );
  const clear = () => {
    setLinkPlaces([]);
    setSessionRefResolver(undefined);
    resetSessionRefs();
    resetLinkStore();
  };
  return { around, opened, viewed, sent, read, clear };
}

/** A PNG `width` by `height`, as far as its header. */
export const png = (width: number, height: number): string => {
  const bytes = Buffer.alloc(33);
  bytes.write("\x89PNG\r\n\x1a\n\0\0\0\rIHDR", "latin1");
  bytes.writeUInt32BE(width, 16);
  bytes.writeUInt32BE(height, 20);
  return `data:image/png;base64,${bytes.toString("base64")}`;
};

/** Pictures a prompt sent, as acpmux records them. */
export const GATE = { id: "gate", mimeType: "image/png", name: "gate.png", width: 640, height: 480 };
export const BEDS = { id: "beds", mimeType: "image/png", name: "beds.png", width: 1200, height: 300 };
/** Sent before sizes were recorded. */
export const SHED = { id: "shed", mimeType: "image/png", name: "shed.png" };

type Picture = { id: string; mimeType: string; name: string; width?: number; height?: number };
type Sent = {
  text: string;
  images?: Picture[];
  inlineParts?: Record<string, unknown>[];
  pasted?: { start: number; end: number }[];
};
export const words = (text: string) => ({ kind: "text", text });
export const put = (image: Picture) => ({ kind: "image", ...image, placed: true });

type File = { name: string; size?: number; mimeType?: string; text?: string; source?: Record<string, string> };
/** A file of the garden sent as its link, or by its `text`. */
export const link = ({ name, ...file }: File) => ({
  kind: "file",
  name,
  ...(file.text === undefined && { uri: `file:///garden/${name}` }),
  ...file,
});
export const putFile = (file: File) => ({ ...link(file), placed: true });

const NOTES = { name: "planting-notes.md", size: 2_400, mimeType: "text/markdown" };
const PLAN = { name: "plan.pdf", size: 120_000, mimeType: "application/pdf" };
export const SOWING = "Sow the oats.\n  Water them.";
const CLIP = { name: "shed.mov", size: 90_000, mimeType: "video/quicktime" };
const frame = {
  id: "shed-frame",
  mimeType: "image/jpeg",
  name: `${CLIP.name} frame at 0:00.0`,
  width: 1280,
  height: 720,
};
const frames = `Frames from the video ${CLIP.name} (0:12, 1280×720), in order, at: 0:00.0.`;

/** A pick as the composer sends it: its name over its report, fenced. */
const fenced = (name: string, report: string) => `${name}\n\`\`\`\n${report}\n\`\`\``;
export const PICKED = [
  "cmux NEXT app-owned webview selection",
  "Component: span",
  "Source: unavailable",
  "Selector: .bed-title",
  "Text: The south bed, by the wall",
].join("\n");
const HIGHLIGHT = [
  "Design mode highlight from the cmux browser.",
  "Pick: 2",
  "Comment: Make this green",
  "Page: https://example.com/beds",
  "Element: <button>",
  "Text: Water",
].join("\n");

const HANDOFF = "From Codex: the beds are dry.\nWater the north one first.";
/** A prompt with `pasted` between two lines of its own. */
export const withPaste = (pasted: string): Sent => ({
  text: `Read this:\n${pasted}\nIs it right?`,
  pasted: [{ start: 11, end: 11 + pasted.length }],
});

const NOTED = JSON.stringify([
  { index: 4, id: "sent-4", text: "the shed", annotation: "Is it dry?" },
  { index: 5, id: "sent-5", text: "the gate", annotation: "Paint it." },
]);

/** One prompt for each way its bubble can hold more than plain words or Markdown. */
export const PROMPTS: Record<string, Sent> = {
  "a link in its words": { text: "Read https://example.com/almanac first." },
  "a picture in its words": {
    text: "Paint the gate and the shed.",
    images: [GATE],
    inlineParts: [words("Paint the gate "), put(GATE), words(" and the shed.")],
  },
  "a picture by its Markdown": {
    text: "Plant **these** beds:",
    images: [BEDS],
    inlineParts: [words("Plant **these** beds:"), put(BEDS), words("before June.")],
  },
  "pictures beside its words": { text: "Which is better?", images: [GATE, BEDS] },
  "pictures and no words": {
    text: "",
    images: [GATE, BEDS],
    inlineParts: [
      { kind: "image", ...GATE },
      { kind: "image", ...BEDS },
    ],
  },
  "a picture of no known size": { text: "What is this?", images: [SHED] },
  "files in its words": {
    text: "Read and then .",
    inlineParts: [
      words("Read "),
      putFile({ ...NOTES, source: { name: "Notebook", bundleId: "com.example.notebook" } }),
      putFile({ name: "beds/" }),
      words(" and then "),
      putFile({ name: "gate.pem", size: 94, mimeType: "application/x-pem-file" }),
      putFile({ name: "seed-catalogue.zip", size: 3_900, mimeType: "application/zip" }),
      words("."),
    ],
  },
  "files beside its words": { text: "Read both.", inlineParts: [words("Read both."), link(PLAN), link(NOTES)] },
  "a file and no words": { text: "", inlineParts: [putFile(PLAN)] },
  "a text file with no file behind it": {
    text: "Follow  today.",
    inlineParts: [
      words("Follow "),
      putFile({ name: "sowing.txt", size: SOWING.length, mimeType: "text/plain", text: SOWING }),
      words(" today."),
    ],
  },
  "an image by its file's link": {
    text: "Look at .",
    inlineParts: [words("Look at "), putFile({ name: "wall.png" }), words(".")],
  },
  "a clip in its words": {
    text: `Look at  now.\n${frames}\n${frame.name}`,
    images: [frame],
    inlineParts: [
      words("Look at "),
      putFile(CLIP),
      words(" now."),
      words(frames),
      words(frame.name),
      { kind: "image", ...frame },
    ],
  },
  "a clip with no frame": { text: "And this?", inlineParts: [words("And this?"), link({ ...CLIP, name: "gate.mov" })] },
  "a pick on a page": { text: `Why?\n\n${fenced("UI: span", PICKED)}\n\nMove it.` },
  "a pick in the browser": { text: fenced("2 · Make this green", HIGHLIGHT) },
  "another agent's paste": withPaste(HANDOFF),
  "annotations with it": {
    text: `# Response annotations:\n<response-annotations>\n${NOTED}\n</response-annotations>\nWater both.`,
  },
};

/** A chat with a turn for each of `prompts`. */
export function promptsChat(prompts: readonly Sent[]): SimScenario {
  const b = new SimBuilder("prompts", "a prompt of each kind");
  for (const { text, ...more } of prompts) b.prompt(text, 1_000, more).say("Done.").turnEnd();
  return b.build();
}

type Call = { title: string; kind: string; rawInput: Record<string, unknown>; found: string };
const beds = Array.from({ length: 14 }, (_, at) => `/garden/beds/north.md:${at + 3}: oak ${at + 1}`);

/** One call for each way what it found is listed. */
export const FOUND: Record<string, Call> = {
  "a search": {
    title: "Grep oak",
    kind: "search",
    rawInput: { pattern: "oak" },
    found: "/garden/beds/north.md:3:  oak, by the gate\n/garden/beds/north.md:12: oak\n/garden/gone.txt:1: oak and elm",
  },
  "a search with more than its card shows": {
    title: "Grep oak",
    kind: "search",
    rawInput: { pattern: "oak" },
    found: [...beds, "/garden/beds/south.md:1: oak", "/garden/beds/south.md:2: oak", "/meadow/plan.txt:7: oak"].join(
      "\n",
    ),
  },
  "a search for files": {
    title: "Glob **/*.md",
    kind: "search",
    rawInput: { pattern: "**/*.md" },
    found: "/garden/beds/north.md\n/garden/ponds.md\n(Results are truncated. Consider a narrower path.)",
  },
  "a search that counts": {
    title: "Grep oak",
    kind: "search",
    rawInput: { pattern: "oak" },
    found: "/garden/beds/north.md:2\n/garden/ponds.md:1",
  },
  "a read": {
    title: "Read beds.ts",
    kind: "read",
    rawInput: { file_path: "/garden/beds.ts", offset: 11, description: "Read how the beds are planned" },
    found: "    11\u2192const beds = 4;\n    12\u2192\n    13\u2192export { beds };",
  },
};

/** A chat of one turn with each of `calls`, words between them. */
export function foundChat(calls: readonly Call[]): SimScenario {
  const b = new SimBuilder("found", "a call for each way what it found is listed").prompt("Where are the oaks?");
  calls.forEach(({ found, ...first }, at) => {
    call(b, `found-${at}`, first, { content: [{ type: "content", content: { type: "text", text: found } }] });
    b.say("Going on.", { chunks: 1 });
  });
  return b.turnEnd().build();
}

/** A chat with a turn for each of `replies`, each reply whole. */
export function repliesChat(replies: readonly string[]): SimScenario {
  const b = new SimBuilder("markdown", "a reply of each kind");
  for (const reply of replies) b.prompt("Go on.").say(reply, { chunks: 1 }).turnEnd();
  return b.build();
}

/** One reply that streams in `chunks`. */
export function streamedChat(chunks: readonly string[], ends = true): SimScenario {
  const b = new SimBuilder("streamed", "a reply that streams").prompt("What is the plan?");
  for (const chunk of chunks) b.say(chunk, { chunks: 1, messageId: "m-1", after: 100 });
  return (ends ? b.turnEnd() : b).build();
}

export type MarkdownPane = Awaited<ReturnType<typeof markdownPane>>;

export async function markdownPane(scenario: SimScenario, held?: ReadonlySet<string>) {
  const garden = await gardenPane();
  const answers = gardenHost(held);
  const pane = await metalRowsHarness(scenario, {
    markdown: true,
    around: garden.around,
    host: answers.host,
    githubRepository: REPOSITORY,
  });
  const copied: string[] = [];
  const clipboard = { writeText: async (text: string) => void copied.push(text) };
  Object.defineProperty(pane.dom.window.navigator, "clipboard", { value: clipboard });
  return {
    ...pane,
    garden,
    answers,
    copied,
    async close() {
      await pane.close();
      garden.clear();
    },
  };
}

const pieceWords = (piece: MetalPiece): string => {
  switch (piece.p) {
    case "pic":
      return piece.as === "failed" ? piece.label + (piece.word ?? "") : "";
    case "clip":
      return piece.time ?? "";
    case "notes":
      return piece.label;
    default: {
      const { head, tail = "", after = "" } = piece;
      const more = piece.p === "pick" ? [piece.n, head, tail, after, piece.report, piece.less] : [head, tail, after];
      return more.join("");
    }
  }
};

/** The words of an inline, its chips' quieter ones too. */
export const inlineWords = (inline: MetalInline): string =>
  typeof inline === "string"
    ? inline
    : inline
        .map((span) =>
          typeof span === "string" ? span : span.t + (span.after ?? "") + (span.piece ? pieceWords(span.piece) : ""),
        )
        .join("");

/** Every word `md` draws, in order; a card's own words are not a reply's. */
export function blockWords(md: readonly MetalBlock[]): string[] {
  return md.flatMap((block) => {
    switch (block.b) {
      case "p":
      case "h":
      case "w":
        return [inlineWords(block.i)];
      case "paste":
        return [block.label ?? "", block.t];
      case "strip":
        // The others are not among the prompt's words.
        return block.look === "picks" ? block.pieces.map(pieceWords) : [];
      case "q":
        return blockWords(block.c);
      case "l":
        return block.items.flatMap((item, at) => [
          (block.n === undefined ? "" : `${block.n + at}.`) + inlineWords(item.i),
          ...blockWords(item.c ?? []),
        ]);
      case "t":
        return [...(block.head ?? []), ...block.rows.flat()].map(inlineWords);
      case "f":
        return block.items.map((item) => inlineWords(item.i));
      default:
        return [];
    }
  });
}

/** The words of each prompt's bubble as the app has them and as the page draws them, their spaces left out. */
export async function bubbleWords(pane: MarkdownPane): Promise<{ app: string[]; page: string[] }> {
  const letters = (said: string) => said.replace(/\s+/g, "");
  const app = pane.app.rows.filter((row) => row.k === "prompt");
  const page = (await pane.drawn()).flatMap((line) => /^prompt(?: open)?: ([^]*)$/.exec(line)?.slice(1) ?? []);
  return {
    app: app.map(({ text, md = [] }) => letters(text ?? blockWords(md).join(""))),
    page: page.map(letters),
  };
}

const last = (scenario: SimScenario) => scenario.steps.length - 1;

/** Says of every row that still asks that the reader is near it, and gives the list once it is answered. */
export async function allNear(pane: MarkdownPane): Promise<MetalRow[]> {
  for (const row of pane.app.rows) if (row.asks) await pane.press(row.id, "near");
  await pane.settle();
  return pane.app.rows;
}

type Named = { name: string; text: string; row: MetalRow };

/** Each of `texts` as the row the page sends of it, every answer in. */
async function recordReplies(texts: Record<string, string>): Promise<Named[]> {
  const scenario = repliesChat(Object.values(texts));
  const pane = await markdownPane(scenario);
  try {
    await pane.at(last(scenario));
    const rows = (await allNear(pane)).filter((row) => row.k === "text");
    const names = Object.entries(texts);
    if (rows.length !== names.length) throw new Error(`${names.length} replies, ${rows.length} rows`);
    // Each row's place is its own chat's, not this one's.
    return names.map(([name, text], at) => {
      const { seq: _, asks: _asked, ...row } = rows[at]!;
      return { name, text, row: { ...row, id: name, v: 0 } };
    });
  } finally {
    await pane.close();
  }
}

export const PROMPT = "Please do **these** first:\n\n- rake `/garden/beds/`\n- see https://example.com/almanac";
export const MESSAGE = "The beds are *dry*.\n\n1. Water the north one, in `/garden/beds/north.md`.\n2. Tell me.";

/** A message from another agent, opened, and a prompt written in Markdown. */
async function recordOthers(): Promise<Named[]> {
  const b = new SimBuilder("others", "a prompt and a message in Markdown").prompt(PROMPT).say("Done.").turnEnd();
  const scenario = b.incoming(MESSAGE).say("Watering.").turnEnd().build();
  const pane = await markdownPane(scenario);
  try {
    const line = (await pane.at(last(scenario))).find((row) => row.k === "received")!;
    await pane.press(line.id, line.toggle);
    const rows = await allNear(pane);
    const named = (name: string, k: MetalRow["k"], text: string): Named => {
      const row = rows.find((one) => one.k === k)!;
      const { seq: _, asks: _asked, row: _of, ...kept } = row;
      return { name, text, row: { ...kept, id: name, v: 0 } };
    };
    return [named("prompt", "prompt", PROMPT), named("message", "body", MESSAGE)];
  } finally {
    await pane.close();
  }
}

/** Each of PROMPTS as the row the page sends of it. */
async function recordPrompts(): Promise<Named[]> {
  const scenario = promptsChat(Object.values(PROMPTS));
  const pane = await markdownPane(scenario);
  try {
    await pane.at(last(scenario));
    const rows = (await allNear(pane)).filter((row) => row.k === "prompt");
    return Object.entries(PROMPTS).map(([name, { text }], at) => {
      const { seq: _, asks: _asked, ...row } = rows[at]!;
      return { name, text, row: { ...row, id: name, v: 0 } };
    });
  } finally {
    await pane.close();
  }
}

/** Each of FOUND, opened, as the row the page sends of it. */
async function recordFound(): Promise<Named[]> {
  const scenario = foundChat(Object.values(FOUND));
  const pane = await markdownPane(scenario);
  try {
    await pane.at(last(scenario));
    await openAll(pane);
    const rows = (await allNear(pane)).filter((row) => row.k === "found");
    return Object.entries(FOUND).map(([name, { found }], at) => {
      const { seq: _, asks: _asked, row: _of, ...row } = rows[at]!;
      return { name, text: found, row: { ...row, id: name, v: 0 } };
    });
  } finally {
    await pane.close();
  }
}

/** `posts` with the list numbered from 1. */
const numbered = (posts: readonly MetalBatch[]): MetalBatch[] =>
  posts.map((post) => ({ ...post, g: post.g - posts[0]!.g + 1 }));

async function recordStream() {
  const scenario = streamedChat(STREAMED);
  const pane = await markdownPane(scenario, new Set(["/meadow/late.txt"]));
  const chunks = scenario.steps.flatMap((step, at) => (step.label === "assistant delta" ? [at] : []));
  try {
    for (const [index, step] of chunks.entries()) {
      await pane.at(step);
      if (index !== 3) continue;
      pane.answers.release();
      await pane.settle();
    }
    const rows = await pane.at(last(scenario));
    return { posts: numbered(pane.app.batches), rows };
  } finally {
    await pane.close();
  }
}

/** What the app's tests read (CmuxNextAgentPaneTests): real rows and posts, and the text each was read from. */
export async function recordMarkdown() {
  return {
    blocks: await recordReplies(BLOCKS),
    spans: await recordReplies(SPANS),
    nested: await recordReplies(NESTED),
    others: await recordOthers(),
    prompts: await recordPrompts(),
    found: await recordFound(),
    stream: await recordStream(),
  };
}
