// The anchored list's folds on a page: what the reader toggles in a row is held through the engine
// (never by a write to the scroller), a collapsible's ask to be held is answered, and a turn's end
// folds from the rows read before its commit.
//
// jsdom has no layout: each row's box is its inline `top` and `height`, as
// test/turn-end-fold-out-of-view.test.ts lays its rows out. Every animation is recorded, never timed.
import { afterAll, afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { Root } from "react-dom/client";
import { teardownDom } from "../../../../test/support/domTeardown";
import type { AcpmuxRow } from "../model";
import type { HoldWait } from "./listEngine";
import type { ListFoldProps } from "./useListFolds";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
});
const { window } = dom;
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window,
  document: window.document,
  navigator: window.navigator,
  HTMLElement: window.HTMLElement,
  Element: window.Element,
  Node: window.Node,
  MutationObserver: window.MutationObserver,
  getComputedStyle: window.getComputedStyle.bind(window),
  requestAnimationFrame: window.requestAnimationFrame.bind(window),
  cancelAnimationFrame: window.cancelAnimationFrame.bind(window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
/// The nodes an animation started on.
let played: HTMLElement[] = [];
const proto = window.HTMLElement.prototype;
proto.getBoundingClientRect = function (this: HTMLElement) {
  const top = Number.parseFloat(this.style.top) || 0;
  const height = Number.parseFloat(this.style.height) || 0;
  return { top, bottom: top + height, height, left: 0, right: 100, width: 100, x: 0, y: top, toJSON() {} };
};
proto.animate = function (this: HTMLElement) {
  played.push(this);
  return { finish() {}, cancel() {}, onfinish: null, oncancel: null } as unknown as Animation;
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { ANCHORED_COLLAPSE_EVENT } = await import("../conversation/foldAnchor");
const { TURN_END_ATTR } = await import("../conversation/turnEndFold");
const { TURN_FOLD_ATTR } = await import("../conversation/turnFold");
const { LIVE_THINKING } = await import("../conversation/turns");
const { geometryFromHeights } = await import("../conversationGeometry");
const { useListFolds } = await import("./useListFolds");

let root: Root | undefined;
let host: HTMLElement | undefined;
/// Whether a case hid the page.
let hidden = false;

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  host?.remove();
  host = undefined;
  played = [];
  if (hidden) {
    hidden = false;
    delete (window.document as unknown as Record<string, unknown>).visibilityState;
    window.document.dispatchEvent(new window.Event("visibilitychange"));
    // The page's first frames back pass (shared/pageReveal.ts asked for its two before these).
    await new Promise<void>((resolve) =>
      window.requestAnimationFrame(() => window.requestAnimationFrame(() => setTimeout(resolve, 0))),
    );
  }
});

afterAll(async () => {
  await teardownDom(saved, { window, scope });
});

const row = (id: string, kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: 1,
  ...fields,
});
const PROMPT = row("prompt", "user");
/// A running turn: its open header, the work under it, the answer streaming in, the running line.
const RUNNING = [
  PROMPT,
  row("working-u", "working"),
  row("work", "activity"),
  row("answer", "assistant"),
  row(LIVE_THINKING, "thinking", { below: true }),
];
/// The same turn ended: the closed Worked for and the answer.
const ENDED = [PROMPT, row("worked-u", "worked"), row("answer", "assistant")];
const HEIGHTS: Record<string, number> = {
  user: 40,
  working: 34,
  worked: 34,
  activity: 60,
  assistant: 50,
  thinking: 22,
};

type Hold = { id: string; line: HTMLElement | undefined; at: number | undefined };

function mount(given: Partial<ListFoldProps> = {}) {
  const calls = {
    holds: [] as Hold[],
    /// How each hold ends, in the order of `holds`.
    waits: [] as (HoldWait | undefined)[],
    toggles: [] as [string, readonly string[] | undefined][],
    order: [] as string[],
  };
  const scroller = { current: null as HTMLDivElement | null };
  const thread = { current: null as HTMLElement | null };
  const refs = { scroller, thread, placed: { current: undefined as (() => void) | undefined } };
  const engine = {
    following: false,
    holding: false,
    holdRow(id: string, line?: HTMLElement, at?: number, wait?: HoldWait) {
      calls.holds.push({ id, line, at });
      calls.waits.push(wait);
      calls.order.push(`hold ${id}`);
    },
    row: (id: string) => props.rows.find((each) => each.id === id),
    node: (id: string) => refs.thread.current?.querySelector<HTMLElement>(`[data-row-id="${id}"]`) ?? undefined,
    /// The rows as placed, by the heights the probe draws them at.
    placed: () => ({
      rows: props.rows,
      geometry: geometryFromHeights(Float64Array.from(props.rows, (each) => HEIGHTS[each.kind] ?? 30)),
    }),
  };
  let props: ListFoldProps = {
    rows: RUNNING,
    sessionId: "chat",
    expanded: new Set<string>(),
    onToggleActivity: (id, covers) => {
      calls.toggles.push([id, covers]);
      calls.order.push(`toggle ${id}`);
    },
    heldWorkedClosing: undefined,
    rowsAreCopy: false,
    ...given,
  };
  let hook!: ReturnType<typeof useListFolds>;
  function Probe({ value }: { value: ListFoldProps }) {
    hook = useListFolds(engine, refs, value);
    let top = 0;
    return (
      <>
        {hook.watch}
        <div className="acpmux-scroll" ref={refs.scroller} style={{ top: 0, height: 400 }}>
          <main className="acpmux-thread" ref={refs.thread}>
            {value.rows.map((each, index) => {
              const height = HEIGHTS[each.kind] ?? 30;
              const at = top;
              top += height;
              return (
                <article
                  key={each.id}
                  className={`acpmux-row acpmux-${each.kind}`}
                  data-row-id={each.id}
                  aria-posinset={index + 1}
                  style={{ top: at, height }}
                >
                  <button className="is-toggle" aria-expanded="false" data-line={each.id}>
                    {each.kind}
                  </button>
                  <div data-header={each.id}>body</div>
                </article>
              );
            })}
          </main>
        </div>
        <div data-outside="">outside the list</div>
      </>
    );
  }
  const page = window.document.createElement("main");
  window.document.body.append(page);
  host = page;
  root = createRoot(page);
  const draw = () => act(async () => root!.render(<Probe value={props} />));
  const find = (selector: string) => page.querySelector<HTMLElement>(selector)!;
  return {
    calls,
    engine,
    refs,
    draw,
    find,
    update: (change: Partial<ListFoldProps>) => {
      props = { ...props, ...change };
      return draw();
    },
    get hook() {
      return hook;
    },
    /// A collapsible's header asks to be held. Returns whether a list answered.
    ask(node: HTMLElement, detail?: unknown) {
      const event = new window.CustomEvent(ANCHORED_COLLAPSE_EVENT, { bubbles: true, cancelable: true, detail });
      return !node.dispatchEvent(event);
    },
    click(node: HTMLElement, at: { x: number; y: number } = { x: 10, y: 10 }, detail = 1) {
      node.dispatchEvent(
        new window.MouseEvent("click", { bubbles: true, clientX: at.x, clientY: at.y, detail, button: 0 }),
      );
    },
    press(node: HTMLElement, at: { x: number; y: number }) {
      const event = new window.MouseEvent("pointerdown", {
        bubbles: true,
        clientX: at.x,
        clientY: at.y,
        button: 0,
      });
      node.dispatchEvent(event);
    },
    folding: () => refs.thread.current!.hasAttribute(TURN_END_ATTR),
  };
}

test("a collapsible's ask to be held is answered, and its header is held through the engine", async () => {
  const page = mount();
  await page.draw();
  const header = page.find('[data-header="work"]');
  expect(page.ask(header)).toBe(true);
  expect(page.calls.holds).toEqual([{ id: "work", line: header, at: undefined }]);
  // A header outside the list's rows is not this list's to hold.
  expect(page.ask(page.find("[data-outside]"))).toBe(false);
  expect(page.calls.holds.length).toBe(1);
});

test("a line a regroup moved goes back where it was drawn, unless the view follows or a click holds it", async () => {
  const page = mount();
  await page.draw();
  const header = page.find('[data-header="work"]');
  expect(page.ask(header, { regroup: true, top: 120 })).toBe(true);
  expect(page.calls.holds).toEqual([{ id: "work", line: header, at: 120 }]);
  page.engine.following = true;
  expect(page.ask(header, { regroup: true, top: 120 })).toBe(true);
  page.engine.following = false;
  page.engine.holding = true;
  expect(page.ask(header, { regroup: true, top: 120 })).toBe(true);
  expect(page.calls.holds.length).toBe(1);
});

test("a click on a disclosure line holds it before the row's own handler runs", async () => {
  const page = mount();
  await page.draw();
  const line = page.find('[data-line="work"]');
  const seen: number[] = [];
  line.addEventListener("click", () => seen.push(page.calls.holds.length));
  page.click(line);
  expect(seen).toEqual([1]);
  expect(page.calls.holds).toEqual([{ id: "work", line, at: undefined }]);
  // The change that click makes plays in its hold: no second one.
  let applied = 0;
  page.hook.runDisclosure("work", () => void (applied += 1));
  expect(applied).toBe(1);
  expect(page.calls.holds.length).toBe(1);
  // Nor does the header's own ask in the same click read the rows again, though it is held.
  expect(page.ask(line)).toBe(true);
  expect(page.calls.holds.length).toBe(2);
  // A change from elsewhere, later: its row is held by its top.
  await new Promise((resolve) => setTimeout(resolve, 0));
  page.hook.runDisclosure("work", () => void (applied += 1));
  expect(applied).toBe(2);
  expect(page.calls.holds.at(-1)).toEqual({ id: "work", line: undefined, at: undefined });
});

test("a drag that ends on a disclosure line holds nothing, a keyboard click does", async () => {
  const page = mount();
  await page.draw();
  const line = page.find('[data-line="work"]');
  page.press(line, { x: 10, y: 10 });
  page.click(line, { x: 60, y: 10 });
  expect(page.calls.holds).toEqual([]);
  page.click(line, { x: 0, y: 0 }, 0);
  expect(page.calls.holds.length).toBe(1);
});

test("a toggle of a row that opens other rows holds the row, then tells the pane", async () => {
  const page = mount();
  await page.draw();
  page.hook.toggleRow("working-u");
  expect(page.calls.order).toEqual(["hold working-u", "toggle working-u"]);
  expect(page.calls.holds).toEqual([{ id: "working-u", line: undefined, at: undefined }]);
});

test("a Worked for the reader opens starts its fold from the rows as placed, and says it reveals rows", async () => {
  const page = mount({ rows: ENDED });
  await page.draw();
  expect(page.hook.foldOpening()).toBe(false);
  page.hook.toggleRow("worked-u");
  expect(page.refs.thread.current!.getAttribute(TURN_FOLD_ATTR)).toBe("open");
  expect(page.hook.foldOpening()).toBe(true);
  expect(page.calls.order).toEqual(["hold worked-u", "toggle worked-u"]);
});

test("a Worked for the reader closes reveals nothing", async () => {
  const page = mount({ rows: ENDED, expanded: new Set(["worked-u"]) });
  await page.draw();
  page.hook.toggleRow("worked-u");
  expect(page.refs.thread.current!.getAttribute(TURN_FOLD_ATTR)).toBe("close");
  expect(page.hook.foldOpening()).toBe(false);
});

test("a turn's end folds from the rows drawn before its commit", async () => {
  const page = mount();
  await page.draw();
  expect(page.folding()).toBe(false);
  await page.update({ rows: ENDED });
  expect(page.folding()).toBe(true);
  expect(played.length).toBeGreaterThan(0);
  // The work the end took away leaves a drawn copy that folds away: a row with no id.
  const copies = [...page.refs.thread.current!.querySelectorAll(".acpmux-row:not([data-row-id])")];
  expect(copies.map((copy) => copy.classList.contains("acpmux-activity"))).toContain(true);
});

test("rows that change with no turn ending fold nothing", async () => {
  const page = mount();
  await page.draw();
  await page.update({ rows: [...RUNNING.slice(0, -1), row("more", "activity"), RUNNING.at(-1)!] });
  expect(page.folding()).toBe(false);
  expect(played).toEqual([]);
});

test("a turn that ends in a copy of the rows draws in place", async () => {
  const page = mount({ rowsAreCopy: true });
  await page.draw();
  await page.update({ rows: ENDED, rowsAreCopy: false });
  expect(page.folding()).toBe(false);
  expect(played).toEqual([]);
});

test("another chat's rows in place of a running turn are a switch, never a fold", async () => {
  const page = mount();
  await page.draw();
  await page.update({ rows: ENDED, sessionId: "other" });
  expect(page.folding()).toBe(false);
  expect(played).toEqual([]);
});

test("a turn that ends while the page is away draws in place", async () => {
  const page = mount();
  await page.draw();
  hidden = true;
  Object.defineProperty(window.document, "visibilityState", { configurable: true, get: () => "hidden" });
  window.document.dispatchEvent(new window.Event("visibilitychange"));
  await page.update({ rows: ENDED });
  expect(page.folding()).toBe(false);
  expect(played).toEqual([]);
});

test("a Worked for held open while the reader was scrolled up closes in the same motion", async () => {
  const held = { current: false };
  const open = [PROMPT, row("worked-u", "worked"), row("work", "activity"), row("answer", "assistant")];
  const page = mount({ rows: open, heldWorkedClosing: held });
  await page.draw();
  // Other rows than a turn's end, with nothing held: no fold.
  await page.update({ rows: [...open] });
  expect(page.folding()).toBe(false);
  held.current = true;
  await page.update({ rows: ENDED });
  expect(page.folding()).toBe(true);
});

test("a line an update moved between the press and the click goes back where it was pressed", async () => {
  const page = mount();
  await page.draw();
  const line = page.find('[data-line="work"]');
  line.style.top = "100px";
  page.press(line, { x: 10, y: 10 });
  // A reply streams on: the line is drawn 20 px lower when the click lands.
  line.style.top = "120px";
  page.click(line);
  expect(page.calls.holds).toEqual([{ id: "work", line, at: 100 }]);
  // A press the browser took back is no place: the next click holds the line where it is drawn.
  page.press(line, { x: 10, y: 10 });
  line.dispatchEvent(new window.MouseEvent("pointercancel", { bubbles: true }));
  line.style.top = "140px";
  await new Promise((resolve) => setTimeout(resolve, 0));
  page.click(line);
  expect(page.calls.holds[1]).toEqual({ id: "work", line, at: undefined });
});

test("a keyboard click takes no older press for its place", async () => {
  const page = mount();
  await page.draw();
  const line = page.find('[data-line="work"]');
  line.style.top = "100px";
  page.press(line, { x: 10, y: 10 });
  line.style.top = "120px";
  page.click(line, { x: 0, y: 0 }, 0);
  expect(page.calls.holds).toEqual([{ id: "work", line, at: undefined }]);
});

test("a click's hold waits for the control's change to be drawn, then lasts the fold and its settle", async () => {
  const page = mount();
  await page.draw();
  const line = page.find('[data-line="work"]');
  page.click(line);
  const wait = page.calls.waits[0]!;
  // No fold motion in this page: the shortest hold (foldAnchor.ts FOLD_HOLD_MIN_MS).
  expect(wait.ms).toBe(400);
  expect(wait.drawn?.()).toBe(false);
  line.setAttribute("aria-expanded", "true");
  expect(wait.drawn?.()).toBe(true);
});

test("a held line an update draws anew is found again by its id", async () => {
  const page = mount();
  await page.draw();
  const line = page.find('[data-line="work"]');
  line.setAttribute("data-tool-id", "call-1");
  page.click(line);
  const again = line.cloneNode(true) as HTMLElement;
  line.replaceWith(again);
  expect(page.calls.waits[0]!.find?.()).toBe(again);
  // A line with no id of its own is not looked for.
  const plain = page.find('[data-line="answer"]');
  page.click(plain);
  expect(page.calls.waits[1]!.find).toBeUndefined();
});

test("the row's own toggle in a click keeps that click's hold, and holds the row with no click", async () => {
  const page = mount({ rows: ENDED });
  await page.draw();
  const line = page.find('[data-line="worked-u"]');
  line.addEventListener("click", () => page.hook.toggleRow("worked-u"));
  page.click(line);
  expect(page.calls.holds).toEqual([{ id: "worked-u", line, at: undefined }]);
  expect(page.calls.toggles.length).toBe(1);
  await new Promise((resolve) => setTimeout(resolve, 0));
  // A toggle from elsewhere (a key the row handles itself) holds the row's top.
  page.hook.toggleRow("worked-u");
  expect(page.calls.holds[1]).toEqual({ id: "worked-u", line: undefined, at: undefined });
});

test("a collapsible's ask in a click keeps the place the line was pressed at, and the click's control", async () => {
  const page = mount();
  await page.draw();
  const line = page.find('[data-line="work"]');
  line.style.top = "100px";
  page.press(line, { x: 10, y: 10 });
  line.style.top = "120px";
  line.addEventListener("click", () => {
    // The row's handler opens the body, and its collapsible asks for the same line.
    line.setAttribute("aria-expanded", "true");
    page.ask(line);
  });
  page.click(line);
  expect(page.calls.holds).toEqual([
    { id: "work", line, at: 100 },
    { id: "work", line, at: 100 },
  ]);
  // The control's state from before the click: the change it already shows is the one waited for.
  expect(page.calls.waits[1]!.drawn?.()).toBe(true);
});
