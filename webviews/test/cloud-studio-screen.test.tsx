// l10n-allow-file: test fixtures.
// The Cloud chat is the local chat's screen: its frame, composer box and send slot, in its order.
import { afterEach, expect, test } from "bun:test";
import { act, createElement } from "react";
import { importWithDom } from "./support/importWithDom";

const { createRoot } = await importWithDom(() => import("react-dom/client"));
const { CloudStudioScreen } = await importWithDom(() => import("../src/pages/cloud-studio/CloudStudioPage"));
const { STATE } = await importWithDom(() => import("../src/pages/cloud-studio/galleryFixture"));
const { UiProvider } = await importWithDom(() => import("../src/ui/UiProvider"));

type State = typeof STATE;
let unmount: (() => void) | undefined;
afterEach(() => unmount?.());

async function draw(state: Partial<State>, draft = "") {
  const calls: [string, Record<string, unknown> | undefined][] = [];
  const root = document.createElement("div");
  document.body.append(root);
  const view = createRoot(root);
  await act(async () =>
    view.render(
      createElement(UiProvider, {
        container: root,
        children: createElement(CloudStudioScreen, {
          state: { ...STATE, ...state },
          draft,
          onDraft: () => {},
          onCall: (op, params) => calls.push([op, params]),
        }),
      }),
    ),
  );
  unmount = () => {
    act(() => view.unmount());
    root.remove();
    unmount = undefined;
  };
  return { root, calls };
}

test("a new chat is the local New Tab's screen, with nothing over its composer", async () => {
  const { root } = await draw({});
  const screen = root.querySelector('.acpmux-shell > .nt-screen[data-template="composer"]')!;
  // The sheet places the screen's first child: a header there pushed the composer off the window.
  expect(screen.firstElementChild!.className).toBe("nt-composer");
  expect(screen.querySelector(".nt-composer > .nt-above")!.textContent).toContain("sand-newt");
  // The controls are the box's, as New Tab's are.
  for (const part of [
    ".nt-field",
    ".nt-split-plus",
    ".nt-foot .acpmux-access",
    ".nt-foot .acpmux-model",
    // Outside its chrome area New Tab's sheet leaves the row unplaced.
    ".acpmux-chrome-area > .nt-pickers .nt-send",
  ])
    expect(screen.querySelector(`.nt-box ${part}`)).not.toBeNull();
  expect(root.querySelector("header, select")).toBeNull();
});

test("a chat with messages is the agent pane's stage and composer", async () => {
  const { root } = await draw({ sent: true });
  const main = root.querySelector(".acpmux-shell > .acpmux-main")!;
  expect([...main.children].map((child) => child.className)).toEqual(["acpmux-stage", "acpmux-dock"]);
  expect(root.querySelector(".acpmux-dock .acpmux-composer .acpmux-composer-box")).not.toBeNull();
  expect(root.querySelector(".nt-screen")).toBeNull();
});

test("Send carries the text, and is off while Cloud is away so no message is lost", async () => {
  const online = await draw({}, "Fix it");
  await act(async () => online.root.querySelector<HTMLButtonElement>(".acpmux-send-ready")!.click());
  expect(online.calls.find(([op]) => op === "submit")?.[1]).toEqual({ text: "Fix it" });
  unmount!();
  const away = await draw({ link: "missing", notice: "Cloud is already open in another copy of this app." }, "Fix it");
  expect(away.root.querySelector<HTMLButtonElement>(".acpmux-send")!.disabled).toBe(true);
  expect(away.root.querySelector(".ui-notice")!.textContent).toContain("already open");
  await act(async () => away.root.querySelector<HTMLButtonElement>(".ui-notice button")!.click());
  expect(away.calls.map(([op]) => op)).toEqual(["reconnect"]);
});

test("a question's choices answer it, and a running turn offers Stop", async () => {
  const question = {
    seq: 3,
    at: 0,
    kind: "approval",
    turn: "t1",
    id: "q1",
    label: "Run",
    text: "ls",
    choices: ["Allow", "Deny"],
  };
  const { root, calls } = await draw({ sent: true, busy: true, question });
  await act(async () => root.querySelector<HTMLButtonElement>(".acpmux-cancel")!.click());
  await act(async () => root.querySelectorAll<HTMLButtonElement>(".cloud-studio-notices button")[0]!.click());
  expect(calls).toEqual([
    ["cancel", undefined],
    ["answer", { id: "q1", text: "Allow" }],
  ]);
});

test("only Codex shows a permission control", async () => {
  expect((await draw({})).root.querySelector(".acpmux-access")).not.toBeNull();
  unmount!();
  expect((await draw({ agent: "claude", efforts: [], modes: [] })).root.querySelector(".acpmux-access")).toBeNull();
});
