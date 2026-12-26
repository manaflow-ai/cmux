// Verifies that the Markdown editor's pure DOM task checkbox matches `<TaskCheckbox>` markup
// attribute-for-attribute while keeping `react-dom/server` out of `src/pages/markdown/editor.ts`
// (~414 kB raw / ~105 kB gzip saved from `chunks/markdown-page.mjs`).
import { afterAll, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import { TaskCheckbox } from "../src/ui/TaskCheckbox";
import { createTaskCheckboxElement } from "../src/ui/taskCheckboxDom";

const dom = new JSDOM("<!doctype html><body></body>");
afterAll(() => dom.window.close());

function normalizeCheckboxElement(el: Element): {
  tag: string;
  attrs: Record<string, string>;
  innerHTML: string;
} {
  const attrs: Record<string, string> = {};
  for (const attr of Array.from(el.attributes)) {
    // Base UI generates a random `id="base-ui-..."` and editor.ts sets `contenteditable="false"`.
    if (attr.name === "id" || attr.name === "contenteditable") continue;
    attrs[attr.name] = attr.value;
  }
  return { tag: el.tagName, attrs, innerHTML: el.innerHTML };
}

for (const checked of [false, true]) {
  test(`createTaskCheckboxElement(doc, ${checked}) matches <TaskCheckbox checked={${checked}} />`, () => {
    const doc = dom.window.document;
    const template = doc.createElement("template");
    template.innerHTML = renderToStaticMarkup(createElement(TaskCheckbox, { checked }));
    const fromReact = template.content.firstElementChild!;
    const fromDom = createTaskCheckboxElement(doc, checked);

    expect(fromDom.contentEditable).toBe("false");
    expect(normalizeCheckboxElement(fromDom)).toEqual(normalizeCheckboxElement(fromReact));
  });
}

test("src/pages/markdown/editor.ts does not import react-dom/server", () => {
  const source = readFileSync(path.resolve(import.meta.dir, "../src/pages/markdown/editor.ts"), "utf8");
  expect(source).not.toContain("react-dom/server");
});
