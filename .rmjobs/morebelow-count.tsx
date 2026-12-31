// Re-measure of #83960: counts in JSDOM (not Chromium) for the four scenarios of the PR body.
// Usage (from webviews/): bun THIS PATH_TO_moreBelow.ts LABEL
import { JSDOM } from "jsdom";
import { act, createElement as h } from "react";
import { createRoot } from "react-dom/client";
const [modPath, label] = process.argv.slice(2);
const { useMoreBelow, MORE_BELOW } = await import(modPath!);
const dom = new JSDOM("<!doctype html><div id='root'></div>", { pretendToBeVisual: true });
const { window } = dom;
let roCreated = 0, roDisconnected = 0;
const observers: { cb: ResizeObserverCallback; targets: Set<Element> }[] = [];
class FakeRO {
  rec: { cb: ResizeObserverCallback; targets: Set<Element> };
  constructor(cb: ResizeObserverCallback) { roCreated++; this.rec = { cb, targets: new Set() }; observers.push(this.rec); }
  observe(t: Element) { this.rec.targets.add(t); }
  unobserve(t: Element) { this.rec.targets.delete(t); }
  disconnect() { roDisconnected++; this.rec.targets.clear(); }
}
(window as any).ResizeObserver = FakeRO;
Object.assign(globalThis as any, { window, document: window.document, HTMLElement: window.HTMLElement, Element: window.Element, Node: window.Node, IS_REACT_ACT_ENVIRONMENT: true });
let contentH = 500;
let writes = 0, readRuns = 0, lastWasRead = false;
const proto = window.Element.prototype as any;
Object.defineProperty(proto, "clientHeight", { configurable: true, get() { return 100; } });
Object.defineProperty(proto, "scrollHeight", { configurable: true, get() { if (!lastWasRead) readRuns++; lastWasRead = true; return contentH; } });
const origToggle = proto.toggleAttribute;
proto.toggleAttribute = function (n: string, f?: boolean) { if (n === MORE_BELOW) { writes++; lastWasRead = false; } return origToggle.call(this, n, f); };
const origSet = proto.setAttribute, origRemove = proto.removeAttribute;
proto.setAttribute = function (n: string, v: string) { if (n === MORE_BELOW) { writes++; lastWasRead = false; } return origSet.call(this, n, v); };
proto.removeAttribute = function (n: string) { if (n === MORE_BELOW) { writes++; lastWasRead = false; } return origRemove.call(this, n); };
function Card({ content }: { content: string }) {
  const ref = useMoreBelow(content);
  return h("div", { ref, className: "box" }, h("pre", null, content));
}
const reset = () => { writes = 0; readRuns = 0; lastWasRead = false; roCreated = 0; roDisconnected = 0; };
const flush = () => new Promise((r) => setTimeout(r, 0));
const out: Record<string, number> = {};
const root = createRoot(window.document.getElementById("root")!);
const render = (chunks: number) => h("div", null, ...Array.from({ length: 25 }, (_, i) => h(Card, { key: i, content: i === 0 ? "x".repeat(chunks) : `card${i}` })));
reset();
await act(async () => { root.render(render(0)); }); await act(flush);
Object.assign(out, { s1_ro_alloc: roCreated, s1_writes: writes, s1_read_runs: readRuns });
reset();
for (let c = 1; c <= 30; c++) { await act(async () => { root.render(render(c)); }); await act(flush); }
Object.assign(out, { s2_ro_create: roCreated, s2_ro_disconnect: roDisconnected, s2_writes: writes });
reset(); contentH = 50;
await act(async () => { for (const o of observers) if (o.targets.size) o.cb([...o.targets].map((target) => ({ target }) as ResizeObserverEntry), {} as ResizeObserver); });
await act(flush);
Object.assign(out, { s3_writes: writes, s3_read_runs: readRuns });
reset(); contentH = 500;
const box = window.document.querySelector(".box")!;
await act(async () => { box.dispatchEvent(new window.Event("scroll")); }); await act(flush);
reset();
for (let i = 0; i < 20; i++) { (box as any).scrollTop = i * 5; box.dispatchEvent(new window.Event("scroll")); }
await act(flush);
Object.assign(out, { s4_writes: writes });
console.log(`MOREBELOW_COUNT ${label} ${JSON.stringify(out)}`);
await act(async () => root.unmount());
process.exit(0);
