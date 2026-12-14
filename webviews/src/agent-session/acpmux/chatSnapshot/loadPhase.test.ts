import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { removeChatSnapshot } from "./live";
import { CHAT_LOAD_ATTRIBUTE, SNAPSHOT_HOST_TAG, setChatLoadPhase } from "./shared";

test("loading keeps saved history visible and loaded follows the live swap", () => {
  const doc = new JSDOM(
    `<!doctype html><html><body><div id="root"><p>turn 1</p><p>turn 2</p></div></body></html>`,
  ).window.document;
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  host.attachShadow({ mode: "open" }).innerHTML = "<p>turn 1</p><p>turn 2</p>";
  doc.body.appendChild(host);

  setChatLoadPhase(doc, "loading", host.shadowRoot!.host);
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");
  expect(host.shadowRoot!.host.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");
  expect(host.shadowRoot!.querySelectorAll("p").length).toBe(2);

  expect(removeChatSnapshot(doc)).toBe(true);
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loaded");
  expect(doc.querySelectorAll("#root p").length).toBe(2);
});

test("the capture hold is opt-in and keeps the live root covered until release", async () => {
  const dom = new JSDOM(
    `<!doctype html><html><body><div id="root"><p>live</p></div></body></html>`,
    {
      pretendToBeVisual: true,
    },
  );
  const { document: doc } = dom.window;
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  host.attachShadow({ mode: "open" }).innerHTML = "<p>saved</p>";
  doc.body.appendChild(host);
  doc.getElementById("root")!.style.opacity = "0";
  setChatLoadPhase(doc, "loading", host.shadowRoot!.host);
  (dom.window as unknown as Record<string, unknown>).__cmuxAcpmuxTestLoadCueHold = 25;

  expect(removeChatSnapshot(doc)).toBe(true);
  expect(doc.querySelector(SNAPSHOT_HOST_TAG)).not.toBeNull();
  expect(doc.getElementById("root")!.style.opacity).toBe("0");
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");
  // fixed-wait: the opt-in capture hold is the behavior under test, and JSDOM has no event for its timer.
  await new Promise((resolve) => setTimeout(resolve, 40));
  expect(doc.querySelector(SNAPSHOT_HOST_TAG)).toBeNull();
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loaded");
  delete (dom.window as unknown as Record<string, unknown>).__cmuxAcpmuxTestLoadCueHold;
});
