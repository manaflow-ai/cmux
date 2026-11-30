// The pane's draw functions build their callbacks inline on every render, and the pane renders on
// every streamed token. Held through `usePaneHeld`, a memoized part of the chrome draws no time across
// the tokens, and its callback, called after them, runs the newest closure: the newest state, never
// a stale token's. Before (inline callbacks), the part drew once per token.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { act, memo, useState } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import { importWithDom } from "../../../../test/support/importWithDom";

const { usePaneHeld } = await importWithDom(() => import("./paneHeld"));

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "IS_REACT_ACT_ENVIRONMENT"];
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
beforeAll(() => {
  dom = new JSDOM("<!doctype html><main id=root></main>");
  Object.assign(scope, { window: dom.window, document: dom.window.document, IS_REACT_ACT_ENVIRONMENT: true });
});
afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

let chromeRenders = 0;
let click: (() => string) | undefined;
const Chrome = memo(function Chrome({ onAction }: { onAction: () => string }) {
  chromeRenders++;
  click = onAction;
  return null;
});

let stream: ((token: string) => void) | undefined;
let switchChat: ((chat: string) => void) | undefined;
// The pane: a new snapshot per token, a plain draw function building the chrome's callback inline.
function Pane() {
  const [text, setText] = useState("");
  const [chat, setChat] = useState("a");
  stream = (token) => setText((current) => current + token);
  switchChat = setChat;
  const held = usePaneHeld(chat);
  return drawChrome({ held, text, chat });
}
function drawChrome({ held, text, chat }: { held: ReturnType<typeof usePaneHeld>; text: string; chat: string }) {
  return <Chrome onAction={held("chrome.action", () => `${chat}:${text}`)} />;
}

test("streamed tokens draw no held chrome, and its callback reads the newest state", async () => {
  const root = createRoot(document.getElementById("root")!);
  await act(async () => root.render(<Pane />));
  expect(chromeRenders).toBe(1);
  const tokens = 200;
  for (let index = 0; index < tokens; index++) await act(async () => stream!("x"));
  expect(chromeRenders).toBe(1);
  expect(click!()).toBe(`a:${"x".repeat(tokens)}`);

  // Another chat starts over: a new callback, and the one handed out before keeps its own chat.
  const before = click!;
  await act(async () => switchChat!("b"));
  expect(chromeRenders).toBe(2);
  expect(click!()).toBe(`b:${"x".repeat(tokens)}`);
  expect(before()).toBe(`a:${"x".repeat(tokens)}`);
  await act(async () => root.unmount());
});
