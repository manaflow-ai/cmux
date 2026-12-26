import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import { CloudSignInLost } from "./CloudSignInLost";
import { settleReact } from "../../../test/support/domTeardown";

const notice = (props: Partial<Parameters<typeof CloudSignInLost>[0]> = {}) => (
  <CloudSignInLost login="claude" said={false} onContinue={async () => undefined} onDismiss={() => {}} {...props} />
);
const draw = (props?: Parameters<typeof notice>[0]) => renderToStaticMarkup(notice(props));

test("the notice names the login, keeps to what the chat has not said, and offers Continue only where it can send", () => {
  expect(draw()).toContain("Cloud lost your Claude sign-in while this was running, so the work stopped.");
  expect(draw()).toContain(">Continue</button>");
  expect(draw({ login: "codex" })).toContain("Cloud lost your OpenAI key");
  expect(draw({ said: true })).not.toContain("Cloud lost");
  // A pane that may not send: no Continue, so no words about it either.
  const watched = draw({ said: true, onContinue: undefined });
  expect(watched).toContain("Cloud lost your Claude sign-in");
  expect(watched).not.toContain("Continue");
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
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

test("a Continue that did not go says so, and can be pressed again", async () => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const { window } = dom;
  const { document, navigator, Node, HTMLElement, Element } = window;
  const globals = { window, document, navigator, Node, HTMLElement, Element, IS_REACT_ACT_ENVIRONMENT: true };
  for (const key of Object.keys(globals)) saved.set(key, scope[key]);
  Object.assign(scope, globals);
  const main = document.getElementById("root")!;
  root = createRoot(main);
  let sent = 0;
  const onContinue = async () => {
    sent += 1;
    if (sent === 1) throw new Error("not connected");
  };
  await act(async () => root!.render(notice({ onContinue })));
  const button = () => [...main.querySelectorAll("button")].find((b) => b.textContent === "Continue")!;
  await act(async () => button().click());
  expect(main.textContent).toContain("Not sent. Send it again.");
  expect(button().disabled).toBe(false);
  await act(async () => button().click());
  expect(sent).toBe(2);
  expect(main.textContent).not.toContain("Not sent");
});
