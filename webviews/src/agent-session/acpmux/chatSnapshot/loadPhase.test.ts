// The chat's load phase (shared.ts `setChatLoadPhase`): "loading" while the copy shows its history,
// "loaded" once the live page took over, the history kept.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  CHAT_LOAD_CAPTURE_HOLD_MS,
  CHAT_LOAD_CUE_RELEASE_GLOBAL,
  chatLoadHoldForCapture,
  removeChatSnapshot,
  removeOrHoldChatSnapshot,
} from "./live";
import {
  appendChatLoadCue,
  CHAT_LOAD_ATTRIBUTE,
  CHAT_LOAD_CUE_ATTRIBUTE,
  CHAT_LOAD_CUE_CLASS,
  SNAPSHOT_HOST_TAG,
  setChatLoadPhase,
} from "./shared";

test("loading while the copy shows, loaded after the swap, with the live history in place", () => {
  const doc = new JSDOM(`<!doctype html><body><div id="root"><p>turn 1</p><p>turn 2</p></div></body>`).window.document;
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  host.attachShadow({ mode: "open" }).innerHTML = `
    <cmux-snapshot-html>
      <cmux-snapshot-body>
        <div class="acpmux-spacer">
          <div class="acpmux-thread">
            <div class="acpmux-row" data-row-id="turn-1"></div>
            <div class="acpmux-row" data-row-id="turn-2"></div>
          </div>
        </div>
      </cmux-snapshot-body>
    </cmux-snapshot-html>
    <p>turn 1</p><p>turn 2</p>`;
  doc.body.appendChild(host);
  setChatLoadPhase(doc, "loading");
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");
  expect(host.shadowRoot!.firstElementChild?.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");
  const cue = appendChatLoadCue(host.shadowRoot!);
  expect(cue?.className).toBe(CHAT_LOAD_CUE_CLASS);
  expect(cue?.hasAttribute(CHAT_LOAD_CUE_ATTRIBUTE)).toBe(true);
  expect(cue?.style.top).toBe("6px");
  expect(host.shadowRoot!.querySelectorAll("p").length).toBe(2);
  expect(removeChatSnapshot(doc)).toBe(true);
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loaded");
  expect(doc.querySelectorAll("#root p").length).toBe(2);
});

test("capture hold is dev-only and query controlled", () => {
  const held = new JSDOM("", { url: "https://cmux.test/?chatLoadHold=1" }).window;
  const ordinary = new JSDOM("", { url: "https://cmux.test/" }).window;
  expect(chatLoadHoldForCapture(held, true)).toBe(true);
  expect(chatLoadHoldForCapture(ordinary, true)).toBe(false);
  expect(chatLoadHoldForCapture(held, false)).toBe(false);
});

test("capture hold keeps loading visible until release, then loads", () => {
  const doc = new JSDOM(`<!doctype html><body><div id="root"></div></body>`).window.document;
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  doc.body.appendChild(host);
  setChatLoadPhase(doc, "loading");

  removeOrHoldChatSnapshot(doc, { ms: 4, matched: true }, true);
  expect(doc.querySelector(SNAPSHOT_HOST_TAG)).toBe(host);
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loading");
  expect(typeof (doc.defaultView as unknown as Record<string, unknown>)[CHAT_LOAD_CUE_RELEASE_GLOBAL]).toBe("function");

  (doc.defaultView as unknown as Record<string, unknown>)[CHAT_LOAD_CUE_RELEASE_GLOBAL]!();
  expect(doc.querySelector(SNAPSHOT_HOST_TAG)).toBeNull();
  expect(doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE)).toBe("loaded");
  expect(CHAT_LOAD_CAPTURE_HOLD_MS).toBeGreaterThan(0);
});
