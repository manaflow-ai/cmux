// Inline renders in a reply: an agent with no render tool writes its page in a ```cmux-render fence,
// and the closed fence draws as a render card in the transcript, the same card a render tool call
// gets (RenderCard.tsx). A fence still arriving stays code, and a replay without a preview (the dev
// server) shows the source. The card's Open hands the page to the side panel.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "cmux-agent://pane/index.html",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  location: dom.window.location,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  customElements: dom.window.customElements,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  // Every card is in view (RenderCard.tsx useInView): a render card frames its page only near the reader.
  IntersectionObserver: class {
    callback: (entries: Array<{ isIntersecting: boolean }>) => void;
    constructor(callback: (entries: Array<{ isIntersecting: boolean }>) => void) {
      this.callback = callback;
    }
    observe() {
      this.callback([{ isIntersecting: true }]);
    }
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
// The code card's highlighter (@pierre/diffs) defines its elements, which read DOM constructors, on import.
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const host = dom.window.document.getElementById("root")!;
let root: Root | undefined;

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const PAGE = "<title>Desk clamp</title><canvas></canvas><script>draw()</script>";
const REPLY = `Here is the clamp:\n\n\`\`\`cmux-render\n${PAGE}\n\`\`\`\n\nRun it to turn the model.`;

const button = (label: string) =>
  [...host.querySelectorAll("button")].find(
    (element) => element.getAttribute("aria-label") === label || element.textContent === label,
  );

async function draw(markdown: string, streaming = false, open?: (artifact: unknown) => void) {
  const { createRoot } = await import("react-dom/client");
  const { Markdown } = await import("../src/agent-session/acpmux/conversation/Markdown");
  const { ArtifactContext } = await import("../src/agent-session/acpmux/conversation/artifactPreview");
  act(() => root?.unmount());
  root = createRoot(host);
  act(() =>
    root!.render(
      <ArtifactContext.Provider value={open}>
        <Markdown streaming={streaming}>{markdown}</Markdown>
      </ArtifactContext.Provider>,
    ),
  );
}

test("a closed cmux-render fence draws as a live render card named by its page's title", async () => {
  await draw(REPLY);
  const card = host.querySelector(".acpmux-render-card");
  expect(card).not.toBeNull();
  expect(card!.querySelector(".acpmux-render-card-title")?.textContent).toBe("Desk clamp");
  // Starts live immediately in the sandboxed offline frame without requiring a Run click.
  expect(button("Run")).toBeUndefined();
  const frame = host.querySelector("iframe")!;
  expect(frame.getAttribute("src")).toBe("cmux-agent://render/artifact");
  expect(frame.getAttribute("sandbox")).toBe("allow-scripts");
  expect(frame.getAttribute("allow")).toBe("");
  expect(frame.getAttribute("referrerpolicy")).toBe("no-referrer");
  // The prose around the fence still draws.
  expect(host.textContent).toContain("Run it to turn the model.");
});

test("a cmux-render fence still arriving stays code", async () => {
  await draw(`Here is the clamp:\n\n\`\`\`cmux-render\n<title>Desk clamp</title><canvas>`, true);
  expect(host.querySelector(".acpmux-render-card")).toBeNull();
  expect(host.textContent).toContain("<canvas>");
});

test("the render card's Open hands its page to the side panel", async () => {
  const opened: unknown[] = [];
  await draw(REPLY, false, (artifact) => opened.push(artifact));
  act(() => button("Open preview")!.click());
  expect(opened).toEqual([{ kind: "html", lang: "html", code: PAGE }]);
});

test("only a fence that closed draws as a card: not one in a streaming list, nor one a cut reply left open", async () => {
  // A reply that ended (cancelled or cut) with its fence still open.
  await draw(`Here is the clamp:\n\n\`\`\`cmux-render\n<title>Desk clamp</title><canvas>`);
  expect(host.querySelector(".acpmux-render-card")).toBeNull();
  expect(host.textContent).toContain("<canvas>");
  // A fence inside a list item while the reply streams: only the last top-level block knows it is open.
  await draw(`- the clamp:\n\n  \`\`\`cmux-render\n  <title>Desk clamp</title><canvas>`, true);
  expect(host.querySelector(".acpmux-render-card")).toBeNull();
});

test("a page a reply rewrites under the same title is its next version in the side panel", async () => {
  const { artifactVersions, replyDocuments } =
    await import("../src/agent-session/acpmux/conversation/artifactVersions");
  const page = (body: string) => `<title>Desk clamp</title>${body}`;
  const fence = (body: string) => `\`\`\`cmux-render\n${page(body)}\n\`\`\``;
  const replies = [`First try:\n\n${fence("<p>v1</p>")}`, `Thicker jaw:\n\n${fence("<p>v2</p>")}`];
  // What a render card's Open hands the panel.
  const opened = { kind: "html" as const, lang: "html", code: page("<p>v2</p>") };
  expect(
    artifactVersions(
      replies.flatMap((text) => replyDocuments({ text })),
      opened,
    ).map((version) => version.code),
  ).toEqual([page("<p>v1</p>"), page("<p>v2</p>")]);
});

test("a closed render fence keeps its card and inert source without a native endpoint", async () => {
  const original = dom.window.location.href;
  dom.reconfigure({ url: "https://example.test/replay" });
  try {
    await draw(REPLY);
    const card = host.querySelector(".acpmux-render-card");
    expect(card?.querySelector(".acpmux-render-card-title")?.textContent).toBe("Desk clamp");
    expect(card?.textContent).toContain(PAGE);
    expect(card?.querySelector("iframe, script")).toBeNull();
    expect(card?.querySelector<HTMLButtonElement>(".acpmux-render-card-run")?.disabled).toBe(true);
    expect(host.textContent).toContain("Run it to turn the model.");
  } finally {
    dom.reconfigure({ url: original });
  }
});
