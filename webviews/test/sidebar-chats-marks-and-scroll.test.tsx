// Regression and differential coverage for SidebarChats event delegation, cached CSS data-URI marks
// (zero inline <svg> per row for brand/account marks), theme reactivity, and O(1) DOM counts across N.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Event",
  "MouseEvent",
  "MutationObserver",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let view: Window & typeof globalThis;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    Element: window.Element,
    Event: window.Event,
    MouseEvent: window.MouseEvent,
    MutationObserver: window.MutationObserver,
    getComputedStyle: window.getComputedStyle.bind(window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  view = window as unknown as Window & typeof globalThis;
});

afterAll(async () => {
  await teardownDom(saved, { scope });
});

const { mountSidebarChats } = await import("../src/pages/sidebar-chats/mount");
const { rowLabel, SidebarChatsOps } = await import("../src/pages/sidebar-chats/model");
const { FIXTURE_STRINGS, fixtureBlock, fixtureRows } = await import("../src/pages/sidebar-chats/fixtures");
const { rememberHarnessIcons } = await import("../src/agent-session/shared/harnessIcons");

const mounted: Array<{ unmount(): void }> = [];
afterEach(async () => {
  await act(async () => mounted.splice(0).forEach((chats) => chats.unmount()));
  view.document.body.replaceChildren();
  delete view.document.documentElement.dataset.theme;
  delete view.document.documentElement.dataset.agentMarks;
  view.document.documentElement.style.removeProperty("--cmux-app-success");
  rememberHarnessIcons([]);
});

async function mountWithCalls() {
  const host = view.document.createElement("div");
  view.document.body.replaceChildren(host);
  const calls: Array<{ op: string; params: Record<string, unknown> }> = [];
  const client = {
    call: (op: string, params: Record<string, unknown>) => {
      calls.push({ op, params });
      return Promise.resolve(undefined);
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  let chats!: ReturnType<typeof mountSidebarChats>;
  await act(async () => {
    chats = mountSidebarChats(host, client as never, FIXTURE_STRINGS, { nextFrame: () => () => {} });
  });
  mounted.push(chats);
  return { host, chats, calls };
}

test("rowLabel matches reference filter/join across every combination of title, harness and meta", () => {
  const values = ["", "Fix scroll", null, undefined] as const;
  for (const title of ["", "Fix scroll"]) {
    for (const harness of values) {
      for (const meta of values) {
        const row = { id: "c", title, harness, meta };
        const expected = [title, harness, meta].filter((part): part is string => !!part).join(", ");
        expect(rowLabel(row)).toBe(expected);
      }
    }
  }
});

test("delegated clicks and context menus work from nested mark, title, and meta nodes and ignore header/tail/spacer", async () => {
  const { host, chats, calls } = await mountWithCalls();
  await act(async () => {
    chats.show(fixtureBlock({ revision: 9, rows: fixtureRows(20) }));
    chats.showSlice({ revision: 9, top: 300, height: 120 });
  });

  const row = host.querySelector<HTMLElement>('.sc-row[data-chat="chat-10"]')!;
  expect(row).not.toBeNull();

  // Click nested descendants: mark, title, meta, and button itself.
  for (const target of [
    row.querySelector(".sc-mark")!,
    row.querySelector(".sc-title")!,
    row.querySelector(".sc-meta")!,
    row,
  ]) {
    await act(async () => {
      target.dispatchEvent(new view.MouseEvent("click", { bubbles: true, button: 0 }));
    });
  }
  expect(calls.filter((c) => c.op === SidebarChatsOps.open)).toEqual([
    { op: SidebarChatsOps.open, params: { revision: 9, chat: "chat-10" } },
    { op: SidebarChatsOps.open, params: { revision: 9, chat: "chat-10" } },
    { op: SidebarChatsOps.open, params: { revision: 9, chat: "chat-10" } },
    { op: SidebarChatsOps.open, params: { revision: 9, chat: "chat-10" } },
  ]);

  // Right-click nested descendant calls preventDefault and sends menu op.
  const ctx = new view.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 18, clientY: 42 });
  await act(async () => {
    row.querySelector(".sc-title")!.dispatchEvent(ctx);
  });
  expect(ctx.defaultPrevented).toBe(true);
  expect(calls.filter((c) => c.op === SidebarChatsOps.menu)).toEqual([
    { op: SidebarChatsOps.menu, params: { revision: 9, chat: "chat-10", point: { x: 18, y: 42 } } },
  ]);

  // Right-click on spacer or header prevents default without emitting menu op.
  const spacer = host.querySelector<HTMLElement>(".sc-spacer")!;
  const spacerCtx = new view.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 5, clientY: 5 });
  await act(async () => {
    spacer.dispatchEvent(spacerCtx);
  });
  expect(spacerCtx.defaultPrevented).toBe(true);
  expect(calls.filter((c) => c.op === SidebarChatsOps.menu).length).toBe(1);

  // Clicking Show More emits only `more`, not `open`.
  const openBefore = calls.filter((c) => c.op === SidebarChatsOps.open).length;
  await act(async () => {
    host.querySelector(".sc-tail")!.dispatchEvent(new view.MouseEvent("click", { bubbles: true, button: 0 }));
  });
  expect(calls.filter((c) => c.op === SidebarChatsOps.open).length).toBe(openBefore);
  expect(calls.filter((c) => c.op === SidebarChatsOps.more)).toEqual([
    { op: SidebarChatsOps.more, params: { revision: 9 } },
  ]);
});

test("brand and account marks render via cached CSS data URIs with zero inline svgs per row and react to theme/custom icons", async () => {
  view.document.documentElement.style.setProperty("--cmux-app-success", "#2f8f46");
  const { host, chats } = await mountWithCalls();
  const rows = [
    ...fixtureRows(5),
    { id: "plain", title: "Plain chat", meta: "1m", harness: null, markColor: null },
    { id: "custom-emoji", title: "Fox chat", meta: "2m", harness: "fox-agent", markColor: null },
  ];
  await act(async () => {
    chats.show(fixtureBlock({ revision: 1, rows }));
  });

  // Brand rows (claude-code, codex) and markColor row (acme-agent) mount zero inline <svg>s.
  const claudeMark = host.querySelector<HTMLElement>('[data-chat="chat-0"] .sc-mark')!;
  const codexMark = host.querySelector<HTMLElement>('[data-chat="chat-1"] .sc-mark')!;
  const accountMark = host.querySelector<HTMLElement>('[data-chat="chat-4"] .sc-mark')!;
  expect(claudeMark.getAttribute("data-agent")).toBe("claude");
  expect(codexMark.getAttribute("data-agent")).toBe("openai");
  expect(accountMark.getAttribute("data-icon")).toBe("account");
  expect(claudeMark.style.backgroundImage).toContain("data:image/svg+xml,");
  expect(codexMark.style.backgroundImage).toContain("data:image/svg+xml,");
  expect(accountMark.style.backgroundImage).toContain("%232f8f46");
  expect(host.querySelectorAll(".sc-row svg").length).toBe(0);

  // Plain row omits .sc-mark and uses .sc-title-plain.
  expect(host.querySelector('[data-chat="plain"] .sc-mark')).toBeNull();
  expect(host.querySelector('[data-chat="plain"] .sc-title')?.classList.contains("sc-title-plain")).toBe(true);

  // Switching data-agent-marks to mono updates brand SVG data URI cleanly.
  const brandBgBefore = claudeMark.style.backgroundImage;
  await act(async () => {
    view.document.documentElement.dataset.agentMarks = "mono";
  });
  expect(host.querySelector<HTMLElement>('[data-chat="chat-0"] .sc-mark')!.style.backgroundImage).not.toBe(
    brandBgBefore,
  );

  // Custom profile emoji icon still delegates cleanly to AgentMark.
  await act(async () => {
    rememberHarnessIcons([{ id: "fox-agent", iconSpec: { kind: "emoji", text: "🦊", source: "profile" } }]);
  });
  expect(host.querySelector('[data-chat="custom-emoji"] .agent-mark-emoji')?.textContent).toBe("🦊");
});

test("sliced DOM node count stays flat (O(1)) across 1,000, 5,000 and 10,000 rows", async () => {
  const counts: Array<{ rows: number; nodes: number }> = [];
  for (const n of [1_000, 5_000, 10_000]) {
    const { host, chats } = await mountWithCalls();
    await act(async () => {
      chats.show(fixtureBlock({ revision: 1, rows: fixtureRows(n) }));
      chats.showSlice({ revision: 1, top: 6_000, height: 800 });
    });
    counts.push({
      rows: host.querySelectorAll(".sc-row[data-chat]").length,
      nodes: host.querySelectorAll("*").length,
    });
    await act(async () => mounted.splice(0).forEach((c) => c.unmount()));
  }
  expect(counts[0]).toEqual(counts[1]);
  expect(counts[1]).toEqual(counts[2]);
  expect(counts[0]!.rows).toBe(81);
  expect(counts[0]!.nodes).toBeLessThan(360);
});
