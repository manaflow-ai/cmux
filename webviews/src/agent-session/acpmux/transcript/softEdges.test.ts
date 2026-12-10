import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import { paintSoftEdges } from "./softEdges";

const scroller = () => new JSDOM("<!doctype html><div></div>").window.document.querySelector("div")!;

test("soft edges: none at the chat's ends, both in its middle, none below a followed view", () => {
  const node = scroller();
  paintSoftEdges(node, 0, 0, true);
  expect(node.hasAttribute("data-fade-top")).toBe(false);
  expect(node.hasAttribute("data-fade-bottom")).toBe(false);
  expect(node.style.getPropertyValue("--acpmux-fade-top-reach")).toBe("0");
  expect(node.style.getPropertyValue("--acpmux-fade-bottom-reach")).toBe("0");

  paintSoftEdges(node, 2000, 2000, false);
  expect(node.getAttribute("data-fade-top")).toBe("true");
  expect(node.getAttribute("data-fade-bottom")).toBe("true");
  expect(node.style.getPropertyValue("--acpmux-fade-top-reach")).toBe("1");
  expect(node.style.getPropertyValue("--acpmux-fade-bottom-reach")).toBe("1");

  paintSoftEdges(node, 2000, 2000, true);
  expect(node.hasAttribute("data-fade-bottom")).toBe(false);
  expect(node.style.getPropertyValue("--acpmux-fade-bottom-reach")).toBe("0");
});

test("soft edges write nothing when nothing they draw changed", () => {
  const node = scroller();
  paintSoftEdges(node, 2000, 2000, false);
  const writes: string[] = [];
  new node.ownerDocument.defaultView!.MutationObserver((records) =>
    writes.push(...records.map((record) => record.attributeName ?? "")),
  ).observe(node, { attributes: true });
  // Deep inside the chat the reach is whole: scrolling there changes nothing the edges draw.
  for (let top = 2000; top < 2400; top += 10) paintSoftEdges(node, top, 4400 - top, false);
  return new Promise<void>((resolve) =>
    setTimeout(() => {
      expect(writes).toEqual([]);
      resolve();
    }, 0),
  );
});

test("conversation mask eases the bottom edge when more transcript is below", () => {
  const css = readFileSync(new URL("../conversation/conversation.css", import.meta.url), "utf8");
  expect(css).toContain(".acpmux-scroll[data-fade-bottom]");
  expect(css).toContain("--acpmux-fade-bottom: 24px");
  expect(css).toContain("var(--acpmux-view-foot) - var(--acpmux-fade-bottom");
  expect(css).toContain("rgb(0 0 0 / 0.316)");
});
