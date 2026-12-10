// l10n-allow-file: test fixture replies, not shipped UI.
// A web video in a chat shows as its player at once when it comes from a site the host loads without a
// click (a PR clip on raw.githubusercontent.com, a GitHub user attachment), and any other site keeps
// the click, as a one-line row instead of an empty 16:9 card. Lawrence, 2026-12-04, of a subagent's
// `[clip](https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/74162/before-after.mp4)` drawn as
// a large empty box with only its site, the link and "Load video": "can we handle videos better".
// The fake host answers as AgentPaneReplyMedia.swift does: an automatic load (`auto: true`) only for a
// click-free source, any load after a click.
import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/", pretendToBeVisual: true });
const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "Element", "Node", "IS_REACT_ACT_ENVIRONMENT"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
beforeAll(() => {
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  dom.window.HTMLMediaElement.prototype.play = () => Promise.resolve();
  dom.window.HTMLMediaElement.prototype.pause = () => {};
});
afterAll(async () => {
  // fixed-wait: teardown only; React's scheduled work runs before its window closes
  await new Promise((resolve) => setTimeout(resolve, 20));
  await settleReact();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

const MEDIA = "cmux-agent://pane/__media/0123456789abcdef.mp4";
const PR_CLIP = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/74162/before-after.mp4";
const ATTACHMENT = "https://github.com/user-attachments/assets/2c19c512-219c-4f57-a6ae-f96715890c70";
const ELSEWHERE = "https://media.example.com/clip.mp4";
/// What the host names in `link.inspect`'s policy (AgentPaneSafeFetch.clickFreeMediaSources).
const SOURCES = ["https://raw.githubusercontent.com/", "https://github.com/user-attachments/assets/"];

type Call = { method: string; params: Record<string, unknown> };

async function render(
  markdown: string,
  options: { sources?: string[]; declineAuto?: string; failClick?: boolean; prompt?: boolean } = {},
) {
  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { Markdown } = await import("../src/agent-session/acpmux/conversation/Markdown");
  const { resetLinkStore, seedLinkStore } = await import("../src/agent-session/acpmux/chips/linkStore");
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  const { webGranted } = await import("../src/agent-session/acpmux/chips/replyMediaModel");
  webGranted.clear();
  resetLinkStore();
  const sources = options.sources ?? SOURCES;
  seedLinkStore({
    policy: { remoteImages: "click", outsideRoots: "confirm", clickFreeImageHosts: [], clickFreeMediaSources: sources },
  });
  const calls: Call[] = [];
  setChipHost(async (method, params) => {
    calls.push({ method, params });
    if (method !== "media.load") return {};
    const src = String(params.src);
    // A refusal arrives as the native bridge's error, with the host's code (AgentPaneReplyError).
    const refuse = (code: string) => Promise.reject(Object.assign(new Error("refused"), { code }));
    if (params.auto === true) {
      if (options.declineAuto) return refuse(options.declineAuto);
      return sources.some((prefix) => src.startsWith(prefix)) ? { src: MEDIA } : refuse("link.gesture_required");
    }
    return options.failClick ? refuse("link.media_refused") : { src: MEDIA };
  });
  const container = dom.window.document.createElement("div");
  dom.window.document.body.append(container);
  const root = createRoot(container);
  // A sent prompt draws with the props PromptText.tsx gives it: no image thumbnails (the images a prompt
  // sent show above its bubble).
  const markdownElement = options.prompt ? (
    <Markdown className="cv-user__markdown" thumbnails={false} tools commonmark>
      {markdown}
    </Markdown>
  ) : (
    <Markdown>{markdown}</Markdown>
  );
  await act(async () => root.render(markdownElement));
  const settle = () => act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  await settle();
  await settle();
  return {
    container,
    calls,
    act,
    settle,
    loads: () => calls.filter((call) => call.method === "media.load").map((call) => call.params),
    unmount: async () => {
      await act(async () => root.unmount());
      container.remove();
      setChipHost(undefined);
      resetLinkStore();
    },
  };
}

describe("a web video from a click-free source plays inline with no click", () => {
  test("a PR clip linked in a sentence: its link stays in the sentence, the player follows the paragraph", async () => {
    const sentence = `**Shots and clip:** the PR body has a before/after table and a [clip](${PR_CLIP}), captured on the build host. Host names are blacked out.`;
    const page = await render(sentence);
    // One automatic load, marked as such so the host spends no click on it.
    expect(page.loads()).toEqual([{ src: PR_CLIP, auto: true }]);
    const video = page.container.querySelector("video");
    expect(video?.getAttribute("src")).toBe(MEDIA);
    expect(video?.getAttribute("preload")).toBe("metadata");
    // Never plays by itself.
    expect(video?.hasAttribute("autoplay")).toBe(false);
    // The sentence is whole and keeps its link; the player is after it, not in its place.
    const paragraph = page.container.querySelector("p.cv-p")!;
    expect(paragraph.textContent).toContain("a clip, captured on the build host. Host names are blacked out.");
    expect(paragraph.contains(video)).toBe(false);
    expect(paragraph.compareDocumentPosition(video!) & dom.window.Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    // No empty box and no Load button anywhere.
    expect(page.container.querySelector("[data-reserve]")).toBeNull();
    expect(page.container.querySelector(".cv-image-placeholder__load")).toBeNull();
    await page.unmount();
  });

  test.each([
    ["a bare address alone on its line", PR_CLIP],
    ["a Markdown image naming a video", `![clip](${PR_CLIP})`],
    ["a Markdown link alone on its line", `[the clip](${PR_CLIP})`],
    ["a GitHub user attachment", ATTACHMENT],
  ])("%s", async (_name, markdown) => {
    const page = await render(`The recording:\n\n${markdown}`);
    expect(page.loads().map((params) => params.auto)).toEqual([true]);
    expect(page.container.querySelector("video")?.getAttribute("src")).toBe(MEDIA);
    expect(page.container.querySelector(".cv-image-placeholder__load")).toBeNull();
    await page.unmount();
  });
});

describe("a sent prompt (the user's own message) plays its web video too", () => {
  test("a PR clip linked in a prompt's sentence draws its player under the paragraph", async () => {
    const page = await render(`Look at this [clip](${PR_CLIP}) from the PR and tell me what broke.`, { prompt: true });
    expect(page.loads()).toEqual([{ src: PR_CLIP, auto: true }]);
    const video = page.container.querySelector("video");
    expect(video?.getAttribute("src")).toBe(MEDIA);
    const paragraph = page.container.querySelector("p.cv-p")!;
    expect(paragraph.textContent).toContain("Look at this clip from the PR and tell me what broke.");
    expect(paragraph.contains(video)).toBe(false);
    await page.unmount();
  });

  test("a prompt's image paths still draw no thumbnail (the sent images show above the bubble)", async () => {
    const page = await render("Compare /tmp/before.png with the [clip](" + PR_CLIP + ").", { prompt: true });
    expect(page.container.querySelectorAll("video").length).toBe(1);
    expect(page.container.querySelector("img")).toBeNull();
    await page.unmount();
  });

  test("another site in a prompt keeps the click", async () => {
    const page = await render(`See the [walkthrough](${ELSEWHERE}).`, { prompt: true });
    expect(page.loads()).toEqual([]);
    expect(page.container.querySelector(".cv-image-placeholder__load")).not.toBeNull();
    await page.unmount();
  });
});

describe("any other site keeps the click, as one compact row", () => {
  test("nothing is asked of the host until Load, and the row is no empty card", async () => {
    const page = await render(`The [clip](${ELSEWHERE}) shows it.`);
    expect(page.loads()).toEqual([]);
    expect(page.container.querySelector("video")).toBeNull();
    const row = page.container.querySelector(".cv-media.is-remote");
    expect(row).not.toBeNull();
    // A one-line row (chips.css), not the reserved 16:9 box.
    expect(row!.hasAttribute("data-reserve")).toBe(false);
    expect(row!.textContent).toContain("media.example.com");
    expect(row!.querySelector(".cv-media__label")?.textContent).toBe("clip");
    const load = row!.querySelector<HTMLButtonElement>(".cv-image-placeholder__load")!;
    await page.act(async () => load.click());
    await page.settle();
    // The click's load is a click's: no `auto`, so the host spends the gesture on it.
    expect(page.loads()).toEqual([{ src: ELSEWHERE }]);
    expect(page.container.querySelector("video")?.getAttribute("src")).toBe(MEDIA);
    await page.unmount();
  });

  test("an older host that names no click-free media source: the same row, no automatic load", async () => {
    const page = await render(`Here: ${PR_CLIP}`, { sources: [] });
    expect(page.loads()).toEqual([]);
    expect(page.container.querySelector(".cv-media.is-remote")?.hasAttribute("data-reserve")).toBe(false);
    await page.unmount();
  });

  test("a click-free load the host declines (too large to fetch with no click) falls back to the row with Load", async () => {
    const page = await render(`The [clip](${PR_CLIP}) shows it.`, { declineAuto: "link.image_too_large" });
    expect(page.loads()).toEqual([{ src: PR_CLIP, auto: true }]);
    const row = page.container.querySelector(".cv-media.is-remote")!;
    expect(row.hasAttribute("data-reserve")).toBe(false);
    // Declined is not failed: no "unavailable" note, and Load asks once more as a click.
    expect(row.querySelector(".cv-image-placeholder__note")).toBeNull();
    await page.act(async () => row.querySelector<HTMLButtonElement>(".cv-image-placeholder__load")!.click());
    await page.settle();
    expect(page.loads()).toEqual([{ src: PR_CLIP, auto: true }, { src: PR_CLIP }]);
    expect(page.container.querySelector("video")?.getAttribute("src")).toBe(MEDIA);
    await page.unmount();
  });

  test("a click-free load that fails (gone, refused) says so at once and keeps the link, not a bare Load", async () => {
    const page = await render(`The [clip](${PR_CLIP}) shows it.`, { declineAuto: "link.image_failed" });
    const row = page.container.querySelector(".cv-media.is-remote")!;
    expect(row.getAttribute("data-failed")).toBe("true");
    expect(row.querySelector(".cv-image-placeholder__note")).not.toBeNull();
    expect(row.querySelector(`a[href="${PR_CLIP}"]`)).not.toBeNull();
    await page.unmount();
  });

  test("a load that fails says so in the row, keeps the link to open it, and can be tried again", async () => {
    const page = await render(`The [clip](${ELSEWHERE}) shows it.`, { failClick: true });
    const row = () => page.container.querySelector(".cv-media.is-remote")!;
    await page.act(async () => row().querySelector<HTMLButtonElement>(".cv-image-placeholder__load")!.click());
    await page.settle();
    expect(row().hasAttribute("data-reserve")).toBe(false);
    expect(row().querySelector(".cv-image-placeholder__note")).not.toBeNull();
    expect(row().querySelector(".cv-image-placeholder__load")).not.toBeNull();
    await page.unmount();
  });
});
