// The chat's load phase (shared.ts `setChatLoadPhase`): "loading" while the copy shows its history,
// "loaded" once the live page took over, the history kept.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { removeChatSnapshot } from "./live";
import { CHAT_LOAD_ATTRIBUTE, SNAPSHOT_HOST_TAG, chatLoadCueHold, setChatLoadPhase } from "./shared";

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

test("an explicit capture hold keeps the history cue in its requested phase", () => {
  const loading = new JSDOM(
    `<!doctype html><body><div id="root"><p>turn 1</p></div><${SNAPSHOT_HOST_TAG}></${SNAPSHOT_HOST_TAG}></body>`,
    { url: "http://localhost/?chat-load-cue=loading" },
  ).window.document;
  setChatLoadPhase(loading, "loading");
  expect(chatLoadCueHold(loading)).toBe("loading");
  expect(removeChatSnapshot(loading)).toBe(true);
  expect(loading.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");

  const loaded = new JSDOM("<!doctype html><body></body>", { url: "http://localhost/?chat-load-cue=loaded" }).window
    .document;
  expect(chatLoadCueHold(loaded)).toBe("loaded");
});
