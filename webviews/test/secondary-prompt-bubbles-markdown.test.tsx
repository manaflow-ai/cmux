// l10n-allow-file: test fixture prompts, not shipped UI.
// Every secondary and transient user prompt bubble (PastChat, CloudStartView, SandboxRunView,
// GuestMessages, GuestQueue) renders Markdown prompts through PromptTyped just like UserBubble,
// while leaving plain text literal (ask-9552cd15fa).
import { afterEach, expect, test } from "bun:test";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { PastChat } from "../src/agent-session/acpmux/PastChat";
import { CloudStartView } from "../src/agent-session/acpmux/CloudStartView";
import { SandboxRunView } from "../src/agent-session/acpmux/SandboxRunView";
import { GuestMessages, GuestQueue } from "../src/agent-session/guest/GuestComposer";
import { settleReact } from "./support/domTeardown";

const QUOTED_PROMPT = "> Pi can now reach our Subrouter.\n\nCheck `status` please.";
const PLAIN_PROMPT = "snake_case costs $5 for #123";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function mount(node: React.ReactElement): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const host = dom.window.document.getElementById("root")!;
  act(() => {
    root = createRoot(host);
    root.render(node);
  });
  return host;
}

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function expectRenderedQuote(bubble: Element | null) {
  expect(bubble).not.toBeNull();
  const quote = bubble?.querySelector(".cv-user__markdown .cv-quote");
  expect(quote?.textContent).toContain("Pi can now reach our Subrouter.");
  expect(bubble?.textContent).not.toContain("> Pi");
  expect(bubble?.querySelector(".cv-code")?.textContent).toBe("status");
}

test("PastChat renders Markdown prompts and leaves plain prompts literal", () => {
  const host = mount(
    <PastChat
      turns={[
        { prompt: QUOTED_PROMPT, answer: "Checked." },
        { prompt: PLAIN_PROMPT, answer: "Done." },
      ]}
    />,
  );
  const bubbles = host.querySelectorAll(".cv-user__bubble");
  expect(bubbles.length).toBe(2);
  expectRenderedQuote(bubbles[0]!);
  expect(bubbles[1]!.querySelector(".cv-user__markdown")).toBeNull();
  expect(bubbles[1]!.textContent).toBe(PLAIN_PROMPT);
});

test("CloudStartView renders Markdown in quiet, detailed, and queued prompt bubbles", () => {
  const start = {
    key: "start-1",
    task: QUOTED_PROMPT,
    queued: [QUOTED_PROMPT],
    state: "starting" as const,
    startedAt: Date.now(),
    step: "machine" as const,
  };
  const quiet = mount(<CloudStartView start={start} />);
  expectRenderedQuote(quiet.querySelector(".cv-user__bubble"));
  act(() => root?.unmount());
  root = undefined;
  dom?.window.close();
  dom = undefined;

  const detailed = mount(<CloudStartView start={start} showSteps />);
  const bubbles = detailed.querySelectorAll(".cv-user__bubble");
  expect(bubbles.length).toBe(2);
  expectRenderedQuote(bubbles[0]!);
  expectRenderedQuote(bubbles[1]!);
});

test("SandboxRunView renders Markdown in its prompt bubble", () => {
  const host = mount(<SandboxRunView run={{ task: QUOTED_PROMPT, state: "running" }} />);
  expectRenderedQuote(host.querySelector(".cv-user__bubble"));
});

test("GuestMessages and GuestQueue render Markdown in held and queued prompt bubbles", () => {
  const me = { id: "guest-1", name: "Guest" };
  const host = mount(
    <>
      <GuestMessages prompts={[{ clientId: "c1", text: QUOTED_PROMPT, state: "held", at: 1 }]} me={me} owner="Leo" />
      <GuestQueue queue={[{ id: "q1", prompt: QUOTED_PROMPT, author: me }]} owner={me} />
    </>,
  );
  const bubbles = host.querySelectorAll(".cv-user__bubble");
  expect(bubbles.length).toBe(2);
  expectRenderedQuote(bubbles[0]!);
  expectRenderedQuote(bubbles[1]!);
});
