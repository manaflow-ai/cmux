// Lawrence, 2026-12-06: "when i click open dev build ... a beautiful liquid glass button; that i can just click and
// has loading indicator with % updating". Home draws an agent's `## [▶ Open dev build](<the opener's link>)` line as
// a glass card (manaflow-ai/cmux#75670); an agent chat draws the same card here, with the app's live state pushed
// in (`devBuilds`, CmuxNextAgentPane AgentPaneDevBuilds). Its click is the link's, which the app sends to the
// dev build opener (CmuxAppLinks), never a browser tab.
import { afterEach, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { Markdown } from "./Markdown";
import { devBuildLink, devBuildTag, parseDevBuilds } from "./devBuildCardModel";
import { devBuild, resetDevBuilds, setDevBuilds, watchDevBuild } from "./devBuilds";
import { setChipHost } from "../chips/host";

const TAG = "pr-74371-0ff6350e";
const LINK = `http://127.0.0.1:17320/${TAG}`;
const REPORT = `Fixed at the cause.\n\n## [▶ Open dev build](${LINK})\n\nCheck the rows.`;

/** Lets the queued watch and its answer run (each is a chain of microtasks, no timer). */
async function settled(): Promise<void> {
  for (let turn = 0; turn < 20; turn++) await Promise.resolve();
}

afterEach(() => {
  resetDevBuilds();
  setChipHost(undefined);
});

test("every link shape agents write is a dev build link", () => {
  expect(devBuildTag(LINK)).toBe(TAG);
  expect(devBuildTag(`http://localhost:17320/${TAG}`)).toBe(TAG);
  expect(devBuildTag(`http://127.0.0.1:17320/open/${TAG}`)).toBe(TAG);
  for (const other of [
    "http://127.0.0.1:17320/healthz",
    "http://127.0.0.1:17320/tags",
    "http://127.0.0.1:17320/_cmux-hq/builds/x/events",
    `http://127.0.0.1:17320/${TAG}?check=1`,
    `http://127.0.0.1:3000/${TAG}`,
    `https://127.0.0.1:17320/${TAG}`,
    "https://github.com/manaflow-ai/cmux/pull/75670",
  ]) {
    expect(devBuildTag(other)).toBeUndefined();
  }
});

test("a line that is only the link is a card; a link in a sentence is not", () => {
  expect(devBuildLink(`[▶ Open dev build](${LINK})`)).toEqual({
    tag: TAG,
    url: LINK,
    label: "Open dev build",
    pullRequest: 74371,
  });
  expect(devBuildLink(`[Dev build](http://localhost:17320/nightly-a1)`)).toEqual({
    tag: "nightly-a1",
    url: "http://localhost:17320/nightly-a1",
    label: "Dev build",
  });
  expect(devBuildLink(`Try [the build](${LINK}) now`)).toBeUndefined();
  expect(devBuildLink(`[a](${LINK}) [b](${LINK})`)).toBeUndefined();
  expect(devBuildLink("[docs](https://cmux.com)")).toBeUndefined();
});

test("the report's dev build line draws as a glass card that opens through the link", () => {
  const html = renderToStaticMarkup(<Markdown>{REPORT}</Markdown>);
  expect(html).toContain('class="cv-devbuild"');
  expect(html).toContain(`href="${LINK}"`);
  expect(html).toContain("PR #74371 dev build");
  expect(html).toContain(TAG);
  expect(html).toContain('<span class="cv-devbuild__word">Open</span>');
  // The heading's own text is not drawn again beside the card.
  expect(html).not.toContain("<h2");
  // A link in a sentence stays a link.
  const sentence = renderToStaticMarkup(<Markdown>{`Try [the build](${LINK}) now.`}</Markdown>);
  expect(sentence).not.toContain("cv-devbuild");
  expect(sentence).toContain(`href="${LINK}"`);
});

test("the app's live state fills the button with the percent and says what happens", () => {
  setDevBuilds({
    [TAG]: { status: "Downloading 37% · 135.4 MB / 366 MB", button: "37%", progress: 0.37, busy: true },
  });
  const html = renderToStaticMarkup(<Markdown>{REPORT}</Markdown>);
  expect(html).toContain('class="cv-devbuild is-busy"');
  expect(html).toContain("Downloading 37% · 135.4 MB / 366 MB");
  expect(html).toContain('<span class="cv-devbuild__word">37%</span>');
  expect(html).toContain("width:37%");

  setDevBuilds({ [TAG]: { status: `${TAG} · Opened`, button: "Show", busy: false, dot: "ready" } });
  const ready = renderToStaticMarkup(<Markdown>{REPORT}</Markdown>);
  expect(ready).toContain("cv-devbuild__dot is-ready");
  expect(ready).toContain('<span class="cv-devbuild__word">Show</span>');
  expect(ready).not.toContain("width:");
});

test("a push keeps only well-formed states, and other tags' states stay", () => {
  setDevBuilds({ a: { status: "x", button: "Open", busy: false } });
  setDevBuilds({
    b: { status: "y", button: "5%", progress: 0.05, busy: true },
    bad1: { status: 3, button: "Open", busy: false },
    bad2: { status: "z", button: "Open", busy: false, progress: 7 },
    bad3: { status: "z", button: "Open", busy: false, dot: "purple" },
  });
  expect(devBuild("a")?.status).toBe("x");
  expect(devBuild("b")?.progress).toBe(0.05);
  expect(devBuild("bad1")).toBeUndefined();
  expect(devBuild("bad2")).toBeUndefined();
  expect(devBuild("bad3")).toBeUndefined();
  expect(parseDevBuilds("not an object").size).toBe(0);
  // A tag the app no longer reports (null) is cleared.
  setDevBuilds({ a: null });
  expect(devBuild("a")).toBeUndefined();
});

test("the cards on the page ask the app to watch their builds once per change, newest first", async () => {
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  setChipHost(async (method, params) => {
    calls.push({ method, params });
    return { builds: { [TAG]: { status: `${TAG} · Not downloaded`, button: "Open", busy: false } } };
  });
  const releaseA = watchDevBuild("older-a");
  const releaseB = watchDevBuild(TAG);
  const releaseB2 = watchDevBuild(TAG);
  await settled();
  expect(calls).toEqual([{ method: "devBuild.watch", params: { tags: [TAG, "older-a"] } }]);
  // The answer carries the state now; later changes come as pushes.
  expect(devBuild(TAG)?.status).toBe(`${TAG} · Not downloaded`);
  releaseB();
  await settled();
  expect(calls.length).toBe(1);
  releaseB2();
  releaseA();
  await settled();
  expect(calls.at(-1)).toEqual({ method: "devBuild.watch", params: { tags: [] } });
});

test("a watch the app did not answer is asked again by the next card", async () => {
  let ready = false;
  const calls: unknown[] = [];
  setChipHost(async (method, params) => {
    calls.push(params);
    // The first ask comes before the app is ready: no answer.
    return ready ? { builds: {} } : undefined;
  });
  const releaseA = watchDevBuild(TAG);
  await settled();
  expect(calls).toEqual([{ tags: [TAG] }]);
  ready = true;
  // Another card comes and goes in one render: the set is the same.
  const releaseB = watchDevBuild("other-b");
  releaseB();
  await settled();
  // The set is the same, but it was never answered: asked again.
  expect(calls).toEqual([{ tags: [TAG] }, { tags: [TAG] }]);
  releaseA();
});
