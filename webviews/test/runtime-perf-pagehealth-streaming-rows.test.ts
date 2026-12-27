import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { filterPermissionRows } from "../src/agent-session/acpmux/conversation/filterPermissionRows";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installPageHealth, PAGE_HEARTBEAT_OP, UNSAVED_EDITS_ATTRIBUTE } from "../src/pages/shared/pageHealth";
import { pageLoops } from "../src/ui/pageLoops";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

describe("pageHealth input hot path and data-cmux-page-hidden", () => {
  test("typing 200 inputs in a 3,000-node document runs 0 full-DOM querySelector scans and coalesces burst timers", () => {
    const dom = new JSDOM(
      `<!doctype html><body><div id="composer"><div contenteditable="true" id="field"></div></div><div id="transcript"></div></body>`,
      { url: "https://cmux.agent/", pretendToBeVisual: true },
    );
    const doc = dom.window.document;
    const transcript = doc.getElementById("transcript")!;
    const frag = doc.createDocumentFragment();
    for (let i = 0; i < 3000; i += 1) {
      const span = doc.createElement("span");
      span.textContent = `row-${i}`;
      frag.appendChild(span);
    }
    transcript.appendChild(frag);

    const turns: Array<() => void> = [];
    let timeoutCount = 0;
    (dom.window as unknown as Record<string, unknown>).setTimeout = (run: () => void) => {
      timeoutCount += 1;
      turns.push(run);
      return timeoutCount;
    };
    (dom.window as unknown as Record<string, unknown>).clearTimeout = () => {};

    const calls: Array<{ op: string; params: unknown }> = [];
    const client = {
      call: async <R>(op: string, params: unknown): Promise<R> => {
        calls.push({ op, params });
        return null as R;
      },
      handle: () => () => {},
    };

    installPageHealth(client, doc);
    // Drain boot timer turns before measuring typing hot path.
    for (const run of turns.splice(0)) run();

    let querySelectorCalls = 0;
    const origQuerySelector = doc.querySelector.bind(doc);
    doc.querySelector = ((selector: string) => {
      querySelectorCalls += 1;
      return origQuerySelector(selector);
    }) as typeof doc.querySelector;

    const field = doc.getElementById("field")!;
    timeoutCount = 0;
    // Burst of 10 input events before timer turn fires -> coalesced into 1 setTimeout(0).
    for (let i = 0; i < 10; i += 1) {
      field.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
    }
    expect(timeoutCount).toBe(1);
    for (const run of turns.splice(0)) run();

    // 200 sequential keystrokes -> 0 full-document doc.querySelector scans.
    for (let i = 0; i < 200; i += 1) {
      field.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
      for (const run of turns.splice(0)) run();
    }
    expect(querySelectorCalls).toBe(0);
    expect(calls.filter((c) => c.op === PAGE_HEARTBEAT_OP)).toHaveLength(1);

    // Marking an ancestor or editor itself with data-cmux-unsaved-edits is still detected immediately in O(depth).
    field.setAttribute(UNSAVED_EDITS_ATTRIBUTE, "");
    field.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
    for (const run of turns.splice(0)) run();
    expect(querySelectorCalls).toBe(0);
    expect(calls.filter((c) => c.op === PAGE_HEARTBEAT_OP).at(-1)?.params).toEqual({ handled: 0, edits: true });

    dom.window.close();
  });

  test("pageHealth stops heartbeat interval when data-cmux-page-hidden is set even if visibilityState stays visible", async () => {
    const dom = new JSDOM("<!doctype html><body><main></main></body>", {
      url: "https://cmux.agent/",
      pretendToBeVisual: true,
    });
    const doc = dom.window.document;
    const intervals = new Map<number, () => void>();
    let nextId = 1;
    (dom.window as unknown as Record<string, unknown>).setInterval = (run: () => void) => {
      const id = nextId++;
      intervals.set(id, run);
      return id;
    };
    (dom.window as unknown as Record<string, unknown>).clearInterval = (id: number) => {
      intervals.delete(id);
    };
    const calls: Array<{ op: string; params: unknown }> = [];
    const client = {
      call: async <R>(op: string, params: unknown): Promise<R> => {
        calls.push({ op, params });
        return null as R;
      },
      handle: () => () => {},
    };

    installPageHealth(client, doc);
    expect(intervals.size).toBe(1);
    expect(calls.filter((c) => c.op === PAGE_HEARTBEAT_OP)).toHaveLength(1);

    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await Promise.resolve();
    expect(intervals.size).toBe(0);

    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await Promise.resolve();
    expect(intervals.size).toBe(1);
    expect(calls.filter((c) => c.op === PAGE_HEARTBEAT_OP)).toHaveLength(2);

    dom.window.close();
  });
});

describe("filterPermissionRows zero-allocation streaming fast path", () => {
  const row = (id: string, kind: AcpmuxRow["kind"], permission?: AcpmuxRow["permission"]): AcpmuxRow =>
    ({ id, kind, permission }) as AcpmuxRow;

  test("returns the exact input array reference with zero copies when no permission rows are excluded", () => {
    const rows: AcpmuxRow[] = Array.from({ length: 2000 }, (_, i) => row(`r-${i}`, i % 2 === 0 ? "assistant" : "tool"));
    const result = filterPermissionRows(rows, { supported: true, groups: [] }, undefined);
    expect(result).toBe(rows);
  });

  test("excludes grouped and individual permission rows identically when present", () => {
    const rows: AcpmuxRow[] = [
      row("u-1", "user"),
      row("p-grouped-attr", "permission", { permissionId: "perm-1", groupId: "grp-1" } as AcpmuxRow["permission"]),
      row("p-grouped-list", "permission", { permissionId: "perm-2" } as AcpmuxRow["permission"]),
      row("p-individual", "permission", { permissionId: "perm-3" } as AcpmuxRow["permission"]),
      row("p-kept", "permission", { permissionId: "perm-4" } as AcpmuxRow["permission"]),
      row("a-1", "assistant"),
    ];
    const groups = {
      supported: true,
      groups: [{ items: [{ permissionId: "perm-2" }] }],
    };
    const filtered = filterPermissionRows(rows, groups, "perm-3");
    expect(filtered.map((r) => r.id)).toEqual(["u-1", "p-kept", "a-1"]);
  });
});

describe("pageLoops data-cmux-page-hidden reporting", () => {
  test("counts running infinite animations as hidden_loops when data-cmux-page-hidden is set", () => {
    const dom = new JSDOM("<!doctype html><body><div class=spin></div></body>");
    const doc = dom.window.document;
    const fakeAnim = {
      playState: "running",
      animationName: "cmux-spin",
      effect: {
        target: doc.querySelector(".spin"),
        getComputedTiming: () => ({ iterations: Infinity, duration: 2000 }),
      },
    };
    (doc as unknown as { getAnimations: () => unknown[] }).getAnimations = () => [fakeAnim];
    expect(pageLoops(doc).hidden_loops).toBe(0);
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    expect(pageLoops(doc).hidden_loops).toBe(1);
    dom.window.close();
  });
});
