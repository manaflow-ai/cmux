// The chat's load phase (shared.ts `setChatLoadPhase`): "loading" while the copy shows its history,
// "loaded" once the live page took over, the history kept.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { removeChatSnapshot } from "./live";
import {
  CHAT_LOAD_ATTRIBUTE,
  SNAPSHOT_HOST_TAG,
  SNAPSHOT_LOAD_CUE_ATTRIBUTE,
  SNAPSHOT_LOAD_CUE_STYLE_ATTRIBUTE,
  SNAPSHOT_LOAD_HOLD_ATTRIBUTE,
  SNAPSHOT_LOAD_HOLD_QUERY,
  setChatLoadPhase,
} from "./shared";

test("loading while the copy shows, loaded after the swap, with the live history in place", () => {
  const doc = new JSDOM(`<!doctype html><body><div id="root"><p>turn 1</p><p>turn 2</p></div></body>`).window.document;
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  host.attachShadow({ mode: "open" }).innerHTML = "<p>turn 1</p><p>turn 2</p>";
  doc.body.appendChild(host);
  const cue = doc.createElement("div");
  cue.setAttribute(SNAPSHOT_LOAD_CUE_ATTRIBUTE, "");
  const cueStyle = doc.createElement("style");
  cueStyle.setAttribute(SNAPSHOT_LOAD_CUE_STYLE_ATTRIBUTE, "");
  doc.body.append(cue, cueStyle);
  setChatLoadPhase(doc, "loading");
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");
  expect(host.shadowRoot!.querySelectorAll("p").length).toBe(2);
  expect(removeChatSnapshot(doc)).toBe(true);
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loaded");
  expect(doc.querySelectorAll("#root p").length).toBe(2);
  expect(doc.querySelector(`[${SNAPSHOT_LOAD_CUE_ATTRIBUTE}]`)).toBeNull();
  expect(doc.querySelector(`[${SNAPSHOT_LOAD_CUE_STYLE_ATTRIBUTE}]`)).toBeNull();
});

test("capture-only query hold keeps the history cue visible before the swap", async () => {
  const holdMs = 10;
  const win = new JSDOM(`<!doctype html><body><div id="root"><p>turn 1</p></div></body>`, {
    url: `https://cmux.test/chat?${SNAPSHOT_LOAD_HOLD_QUERY}=${holdMs}`,
  }).window;
  const host = win.document.createElement(SNAPSHOT_HOST_TAG);
  host.attachShadow({ mode: "open" }).innerHTML = "<p>turn 1</p>";
  win.document.body.appendChild(host);
  setChatLoadPhase(win.document, "loading");

  expect(removeChatSnapshot(win.document)).toBe(true);
  expect(host.hasAttribute(SNAPSHOT_LOAD_HOLD_ATTRIBUTE)).toBe(true);
  expect(win.document.querySelector(SNAPSHOT_HOST_TAG)).not.toBeNull();
  await new Promise<void>((resolve) => win.setTimeout(resolve, holdMs + 5));
  expect(win.document.querySelector(SNAPSHOT_HOST_TAG)).toBeNull();
  expect(win.document.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loaded");
});
