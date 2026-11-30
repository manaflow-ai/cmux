// The live line while the chat waits on the person: the words alone, in the line's own tone under the
// live spot's shimmer, as the fold's "Waiting for you" line and the question card's muted header draw
// it. No coloured dot before them, no tinted pill behind them, and no dot left over once answered
// (Lucas, 2026-11-28: one needs-you look, the question card's).
import { afterAll, expect, jest, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { readFileSync } from "node:fs";
import type { WaitingOn } from "../src/agent-session/acpmux/conversation/waitingOn";
import { settleReact } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const globals = globalThis as Record<string, unknown>;
const globalKeys = ["window", "document", "navigator", "HTMLElement", "Node", "IS_REACT_ACT_ENVIRONMENT"] as const;
const saved = globalKeys.map((key) => [key, key in globals, globals[key]] as const);
Object.assign(globals, {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Node: dom.window.Node,
  IS_REACT_ACT_ENVIRONMENT: true,
});
afterAll(async () => {
  await settleReact();
  for (const [key, had, value] of saved) {
    if (had) globals[key] = value;
    else delete globals[key];
  }
  dom.window.close();
});

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { Thinking } = await import("../src/agent-session/acpmux/conversation/Thinking");
const { WaitingOnContext } = await import("../src/agent-session/acpmux/conversation/waitingOn");

test("the waiting line is its words alone: no dot or pill while waiting, none once answered", async () => {
  const host = dom.window.document.getElementById("root")!;
  const root = createRoot(host);
  const draw = (waiting: WaitingOn | undefined) =>
    act(async () =>
      root.render(
        <WaitingOnContext value={waiting}>
          <Thinking since={1_000} now={() => 5_000} />
        </WaitingOnContext>,
      ),
    );
  await draw(undefined);
  expect(host.textContent).toContain("Thinking");

  await draw("permission");
  const line = host.querySelector(".cv-waiting")!;
  expect(line.textContent).toBe("Waiting for you: allow this?");
  // The words sit straight in the shimmer row, as "Thinking" does: no glyph, no pill.
  expect(line.querySelector(":scope > .cv-shimmer__row")).not.toBeNull();
  expect(line.querySelectorAll(":scope > *").length).toBe(1);
  expect(host.querySelector(".cv-needs-input-glyph, .cv-waiting__pill")).toBeNull();

  // Answered: Thinking again, with nothing before its words.
  await draw(undefined);
  expect(host.querySelector(".cv-waiting")).toBeNull();
  expect(host.querySelector(".cv-needs-input-glyph")).toBeNull();
  expect(host.textContent).toContain("Thinking");
  await act(async () => root.unmount());
});

test("under a running turn's header the live line says nothing while waiting: the header says it once", async () => {
  const host = dom.window.document.getElementById("root")!;
  const root = createRoot(host);
  for (const wait of ["permission", "trust", "secret", "question"] as WaitingOn[]) {
    await act(async () =>
      root.render(
        <WaitingOnContext value={wait}>
          <Thinking since={1_000} now={() => 5_000} below headed />
        </WaitingOnContext>,
      ),
    );
    expect(host.querySelector(".cv-waiting")).toBeNull();
    expect(host.textContent).toBe("");
  }
  // At the turn's foot with no header over it (another clock arm, a background turn), the line is
  // the only place that says it, so it keeps the words.
  for (const wait of ["permission", "trust", "secret"] as WaitingOn[]) {
    await act(async () =>
      root.render(
        <WaitingOnContext value={wait}>
          <Thinking since={1_000} now={() => 5_000} below />
        </WaitingOnContext>,
      ),
    );
    expect(host.querySelector(".cv-waiting")?.textContent).toMatch(/^Waiting for you/);
  }
  // Not waiting, the line under the rows reads Thinking as before.
  await act(async () =>
    root.render(
      <WaitingOnContext value={undefined}>
        <Thinking since={1_000} now={() => 5_000} below />
      </WaitingOnContext>,
    ),
  );
  expect(host.textContent).toContain("Thinking");
  await act(async () => root.unmount());
});

// The activity and Worked-for lines (ActivityLine.tsx, WorkingFor.tsx) also mark a waiting turn with
// `cv-waiting`, as bare text; the Thinking line now matches them. No waiting line takes a colour of
// its own (Leo, 2026-11-22), and the dot and pill styles are gone.
test("no waiting line draws a dot or pill, or has a colour of its own", () => {
  const css = readFileSync(
    new URL("../src/agent-session/acpmux/conversation/conversation.css", import.meta.url),
    "utf8",
  );
  const rule = (selector: string) => {
    const at = css.indexOf(`\n${selector} {`);
    expect(at).toBeGreaterThanOrEqual(0);
    return css.slice(at, css.indexOf("}", at));
  };
  // No waiting line is white any more (Leo, 2026-11-22: "this is still white. stop having white
  // things"): the bare `.cv-waiting` rule is gone, so no line takes a colour from it.
  expect(css.indexOf("\n.cv-waiting {")).toBe(-1);
  expect(rule(".cv-thinking.cv-waiting")).not.toContain("color:");
  expect(css).not.toContain(".cv-needs-input-glyph");
  expect(css).not.toContain(".cv-waiting__pill");
});
