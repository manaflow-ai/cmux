import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { openAppLink, setLinkScheme, settingsLink } from "./links";

let dom: JSDOM | undefined;
afterEach(() => {
  delete (globalThis as { window?: unknown }).window;
  delete (globalThis as { document?: unknown }).document;
  dom?.window.close();
  dom = undefined;
  setLinkScheme(undefined);
});

// A Chromium chat hears link clicks only on `window` (PageChromiumDocumentScripts navigationScript). A detached
// anchor's click never gets there, so the environment picker's plan gate and the cloud-limit card's Settings
// buttons opened nothing in Chromium.
test("openAppLink clicks an anchor in the document, so the click reaches window, and removes it", () => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "cmux-agent://pane/index.html" });
  Object.assign(globalThis, { window: dom.window, document: dom.window.document });
  setLinkScheme("cmux-dev-tag");
  const heard: string[] = [];
  dom.window.addEventListener("click", (event) => {
    const link = event
      .composedPath()
      .find((node) => node instanceof dom!.window.HTMLAnchorElement) as HTMLAnchorElement;
    if (link) heard.push(link.href);
    event.preventDefault();
  });
  openAppLink(settingsLink("cloud"));
  openAppLink(settingsLink("models"));
  expect(heard).toEqual(["cmux-dev-tag://settings/cloud", "cmux-dev-tag://settings/models"]);
  expect(dom.window.document.querySelectorAll("a").length).toBe(0);
});
