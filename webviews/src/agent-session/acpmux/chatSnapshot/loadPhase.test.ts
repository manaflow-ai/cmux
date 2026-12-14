// The chat's load phase (shared.ts `setChatLoadPhase`): "loading" while the copy shows its history,
// "loaded" once the live page took over, the history kept.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { removeChatSnapshot } from "./live";
import { CHAT_LOAD_ATTRIBUTE, SNAPSHOT_HOST_TAG, setChatLoadPhase } from "./shared";

test("loading while the copy shows, loaded after the swap, with the live history in place", () => {
  const doc = new JSDOM(`<!doctype html><body><div id="root"><p>turn 1</p><p>turn 2</p></div></body>`).window.document;
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  host.attachShadow({ mode: "open" }).innerHTML = "<p>turn 1</p><p>turn 2</p>";
  doc.body.appendChild(host);
  setChatLoadPhase(doc, "loading");
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");
  expect(host.shadowRoot!.querySelectorAll("p").length).toBe(2);
  expect(removeChatSnapshot(doc)).toBe(true);
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loaded");
  expect(doc.querySelectorAll("#root p").length).toBe(2);
});
