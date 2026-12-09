// The floating turn Preview window (liveFrames/FramesDock.tsx) opened by itself over the chat as soon
// as acpmux kept a turn frame, a picture of the cmux window in a turn that customized the app, and a
// new turn brought it back after a hide (issue https://github.com/manaflow-ai/cmux/issues/73995). It is
// now behind Settings > Agent Chat > Floating Turn Preview (`agentPane.display.framesPreview`), off by
// default: off, nothing draws and the chat never asks acpmux for a frame, even while a turn runs.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "IS_REACT_ACT_ENVIRONMENT"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const PIXEL = "data:image/png;base64,iVBORw0KGgo=";
const frame = { index: 0, trigger: "turn-end", at: 1, thumb: PIXEL, full: PIXEL, width: 1, height: 1, distance: 0 };

test("the floating turn Preview stays away until the person turns it on", async () => {
  const { createRoot } = await import("react-dom/client");
  const { FramesDock } = await import("../src/agent-session/acpmux/liveFrames/FramesDock");
  const { setChatDisplay, FRAMES_PREVIEW_KEY } = await import("../src/agent-session/acpmux/chatDisplay");
  let reads = 0;
  const latest = async (since: number) => {
    reads += 1;
    return { frame, seq: since + 1 };
  };
  const draw = () => root!.render(<FramesDock pane="chat-73995" latest={latest} working />);
  const settle = async () => {
    for (let pass = 0; pass < 4; pass += 1) await act(async () => await Promise.resolve());
  };
  root = createRoot(host);

  // The default (no key) and an explicit false: a chat with frames and a running turn draws no window
  // and never reads a frame.
  for (const display of [{}, { [FRAMES_PREVIEW_KEY]: false }]) {
    act(() => setChatDisplay(display));
    act(draw);
    await settle();
    expect(host.querySelector(".acpmux-frames-dock")).toBeNull();
    expect(reads).toBe(0);
  }

  // Turned on, the window shows the chat's newest frame under its Preview title.
  act(() => setChatDisplay({ [FRAMES_PREVIEW_KEY]: true }));
  await settle();
  expect(reads).toBeGreaterThan(0);
  expect(host.querySelector(".acpmux-frames-dock")).not.toBeNull();
  expect(host.querySelector(".acpmux-frames-dock__title")?.textContent).toBe("Preview");

  // Turned off again, it goes.
  act(() => setChatDisplay({ [FRAMES_PREVIEW_KEY]: false }));
  await settle();
  expect(host.querySelector(".acpmux-frames-dock")).toBeNull();
  act(() => root?.unmount());
  root = undefined;
});
