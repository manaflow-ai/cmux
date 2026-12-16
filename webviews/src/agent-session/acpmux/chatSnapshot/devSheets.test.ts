// Under the Vite dev server (`bun run dev`, web-live) the page's own stylesheet comes as one
// `<style data-vite-dev-id>` per CSS file, not as the shipped page's one `#cmux-pane-styles` link. The copy
// carried those tags as page sheets: about 306 KB of rules from 71 tags, over SNAPSHOT_MAX_CHARS, so no
// copy of any dev chat was kept ("forgot: too large") and web-live could not show a chat-pane change as
// the shipped page draws it. Leo, 2026-12-16: "i need you guys to all be able to do renderings".
// The copy leaves those tags out as it leaves the link out; the page that paints it links the sheet.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "../../../../test/support/importWithDom";
const { captureMiss, captureSnapshot } = await importWithDom(() => import("./capture"));
const { SNAPSHOT_MAX_CHARS } = await importWithDom(() => import("./shared"));

/// One dev tag's worth of rules the copy's elements match (so the cut in usedRules.ts keeps them all).
function devSheet(index: number, bytes: number): string {
  const rules: string[] = [];
  for (let n = 0; rules.join("\n").length < bytes; n += 1)
    rules.push(`.acpmux-composer .x${index}-${n}, .acpmux-dock { padding: ${n}px; margin: ${n}px; color: red; }`);
  return rules.join("\n");
}

/// A chat page as the dev server serves it: TAGS Vite sheets of BYTES each, and the extra `<style>` given.
function devPage(tags: number, bytes: number, extra = ""): Document {
  const styles = Array.from(
    { length: tags },
    (_, index) =>
      `<style type="text/css" data-vite-dev-id="/webviews/src/agent-session/acpmux/sheet${index}.css">${devSheet(index, bytes)}</style>`,
  ).join("");
  const html = `<!doctype html><html><head>${styles}${extra}</head><body><main id="root"><div class="acpmux-scroll"></div><div class="acpmux-dock"><div class="acpmux-composer">prompt</div></div></main></body></html>`;
  return new JSDOM(html, { pretendToBeVisual: true }).window.document;
}

test("a dev page's Vite sheets, over the cap together, are left out and the copy is kept", () => {
  const doc = devPage(71, 4500);
  const carried = Array.from(doc.querySelectorAll("style"), (style) => style.textContent ?? "").join("").length;
  expect(carried).toBeGreaterThan(SNAPSHOT_MAX_CHARS);
  const snapshot = captureSnapshot(doc, "dark");
  expect(captureMiss()).toBe("");
  expect(snapshot).toBeDefined();
  expect(snapshot!.styles.join("\n")).not.toContain(".x0-0");
  expect(snapshot!.html).toContain("acpmux-composer");
});

test("a sheet that is not Vite's (theme.css, a chunk's rules) is still carried beside them", () => {
  const doc = devPage(3, 1000, `<style>.acpmux-composer { outline: 1px solid blue; }</style>`);
  const snapshot = captureSnapshot(doc, "dark");
  expect(snapshot).toBeDefined();
  expect(snapshot!.styles.join("\n")).toContain("outline");
  expect(snapshot!.styles.join("\n")).not.toContain(".x1-0");
});

test("the same rules outside Vite's tags are still over the cap: the miss names it, nothing is kept", () => {
  // The bound itself stands: a page whose own sheets beside the main one are this large is refused.
  const doc = devPage(0, 0, `<style>${devSheet(0, SNAPSHOT_MAX_CHARS + 10_000)}</style>`);
  expect(captureSnapshot(doc, "dark")).toBeUndefined();
  expect(captureMiss()).toStartWith("too large:");
});
