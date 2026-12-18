import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import type { Root } from "react-dom/client";
import { JSDOM } from "jsdom";

import { settleReact } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";
import type { ComposerAttachment } from "./attachments";
import { PendingSteer } from "./conversation/PendingSteer";
import { takeBackSteer, takesSteersBack } from "./conversation/pendingSteerModel";
import { TurnActionsContext } from "./conversation/turnActions";
import type { AcpmuxRow } from "./model";

const { createRoot } = await importWithDom(() => import("react-dom/client"));
const { Composer } = await importWithDom(() => import("./Composer"));
const { assistant, chat, user } = await importWithDom(() => import("../../gallery/fixtures/acpmux"));

const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
  "IS_REACT_ACT_ENVIRONMENT",
  "ResizeObserver",
] as const;

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window as unknown as Record<string, unknown>;
  for (const key of KEYS) {
    saved.set(key, scope[key]);
    scope[key] = key === "window" ? dom.window : key === "IS_REACT_ACT_ENVIRONMENT" ? true : win[key];
  }
  for (const key of ["requestAnimationFrame", "cancelAnimationFrame", "getComputedStyle"] as const)
    scope[key] = (win[key] as (...args: unknown[]) => unknown).bind(dom.window);
  scope.ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  return dom.window.document.getElementById("root") as unknown as HTMLElement;
}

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

test("Antigravity/Gemini unread steer renders X beside Send now and restores text + attachments into composer", async () => {
  const summary = {
    harness: "antigravity",
    family: "antigravity",
    steering: true,
    backgroundsWork: false,
    takesSteersBack: true,
  };
  expect(takesSteersBack(summary, true)).toBe(true);

  const row: AcpmuxRow = {
    id: "user-agy-1",
    version: 1,
    at: 100,
    kind: "user",
    text: "actual video!",
    steer: "waiting",
    steerPromptId: "p-agy-1",
    images: [{ id: "img-1", mimeType: "image/png", name: "clip.png" }],
  };
  const restored: { text: string; attachments: ComposerAttachment[] }[] = [];
  const withdrawn: string[] = [];
  const attachment: ComposerAttachment = {
    id: "att-1",
    kind: "image",
    name: "clip.png",
    mimeType: "image/png",
    size: 2,
    data: "AA==",
  };
  const unsteer = (target: AcpmuxRow) =>
    takeBackSteer(target, {
      withdraw: async (promptId) => {
        withdrawn.push(promptId);
        return true;
      },
      attachments: async () => [attachment],
      draft: async (_rowId, text) => ({ input: text, attachments: [attachment] }),
      restore: (text, attachments) => restored.push({ text, attachments }),
    });

  const container = installDom();
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <TurnActionsContext.Provider value={{ unsteer }}>
        <PendingSteer row={row} send={async () => true} />
      </TurnActionsContext.Provider>,
    );
  });

  const xButton = container.querySelector<HTMLButtonElement>(".cv-user__take-back");
  expect(xButton).not.toBeNull();
  expect(container.querySelector(".cv-user__send-now")).not.toBeNull();

  await act(async () => {
    xButton!.click();
  });
  await settleReact();

  expect(withdrawn).toEqual(["p-agy-1"]);
  expect(restored).toEqual([{ text: "actual video!", attachments: [attachment] }]);
});

test("Antigravity/Gemini steer already read by model refuses take-back and keeps the message with note", async () => {
  const row: AcpmuxRow = {
    id: "user-agy-read",
    version: 1,
    at: 101,
    kind: "user",
    text: "actual video!",
    steer: "waiting",
    steerPromptId: "p-agy-read",
  };
  const restored: string[] = [];
  const unsteer = (target: AcpmuxRow) =>
    takeBackSteer(target, {
      withdraw: async () => false,
      attachments: async () => [],
      restore: (text) => restored.push(text),
    });

  const container = installDom();
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <TurnActionsContext.Provider value={{ unsteer }}>
        <PendingSteer row={row} send={async () => true} />
      </TurnActionsContext.Provider>,
    );
  });

  await act(async () => {
    container.querySelector<HTMLButtonElement>(".cv-user__take-back")!.click();
  });
  await settleReact();

  expect(restored).toEqual([]);
  expect(container.querySelector(".cv-user__kept")).not.toBeNull();
});

test("ArrowUp on an empty composer retracts the newest unread steer and guards against double-pull while in flight", async () => {
  const container = installDom();
  root = createRoot(container);
  const Chips = () => <span data-test-chips="" />;
  let calls = 0;
  let resolveRetract: (() => void) | undefined;
  const onRetractSteer = () => {
    calls += 1;
    return new Promise<void>((resolve) => {
      resolveRetract = resolve;
    });
  };

  await act(async () => {
    root!.render(
      <Composer
        snapshot={chat([user("first prompt", 2), assistant("working", 1)])}
        chips={Chips}
        onSend={() => true}
        onStop={() => undefined}
        onRetractSteer={onRetractSteer}
      />,
    );
  });

  const editor = container.querySelector<HTMLElement>("[contenteditable='true'], textarea");
  expect(editor).not.toBeNull();

  const pressUp = () => {
    const ev = new dom!.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true, cancelable: true });
    editor!.dispatchEvent(ev);
    return ev.defaultPrevented;
  };

  await act(async () => {
    expect(pressUp()).toBe(true);
    // Second ArrowUp while in flight is ignored instead of double-retracting.
    expect(pressUp()).toBe(true);
  });
  expect(calls).toBe(1);

  await act(async () => {
    resolveRetract?.();
  });
  await settleReact();

  await act(async () => {
    expect(pressUp()).toBe(true);
  });
  expect(calls).toBe(2);
  resolveRetract?.();
});
