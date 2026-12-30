// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { LedgerExportKind } from "./ledgerModel";
import type { LedgerSaveOutcome } from "./LedgerScreen";
import { settleReact } from "../../../../test/support/domTeardown";
import { importWithDom } from "../../../../test/support/importWithDom";

const { translate } = await importWithDom(() => import("../i18n"));
const { LedgerScreen } = await importWithDom(() => import("./LedgerScreen"));
const { LEDGER_EXPORT_LIMIT } = await importWithDom(() => import("./ledgerModel"));

const NOW = 1_800_000_000_000;
let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  class FakeResizeObserver {
    observe() {}
    unobserve() {}
    disconnect() {}
  }
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    MouseEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: FakeResizeObserver,
    addEventListener: dom.window.addEventListener.bind(dom.window),
    removeEventListener: dom.window.removeEventListener.bind(dom.window),
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

async function flush() {
  for (let i = 0; i < 4; i++) {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  }
}

function makeReply(params: Record<string, unknown>, total = 10, returned = 2) {
  return {
    priceTable: { version: "2026-11-08", currency: "USD" },
    range: { since: params.since, until: params.until },
    totals: { costUsd: total, harnessCostUsd: total, turns: total, sessions: total },
    rows: Array.from({ length: returned }, (_, i) => ({
      costUsd: 1,
      harnessCostUsd: 1,
      turns: 1,
      sessions: 1,
      sessionId: `s${i}`,
      title: `Session ${i}`,
      models: [],
      pullRequests: [],
    })),
    rollups: {},
  };
}

test("LedgerScreen aborts pending save panel when range changes during export fetch and handles sync copy throws", async () => {
  const container = installDom();
  let resolveExportFetch!: (value: unknown) => void;
  let saveCalls = 0;
  let copyCalls = 0;

  const load = (params: Record<string, unknown>) => {
    if (Number(params.limit) === LEDGER_EXPORT_LIMIT) {
      return new Promise((resolve) => {
        resolveExportFetch = resolve;
      });
    }
    return Promise.resolve(makeReply(params, 10, 2));
  };
  const save = async (_text: string, _name: string, _kind: LedgerExportKind): Promise<LedgerSaveOutcome> => {
    saveCalls += 1;
    return "saved";
  };
  const copy = () => {
    copyCalls += 1;
    throw new Error("clipboard sync fail");
  };

  await act(async () => {
    root = createRoot(container);
    root.render(<LedgerScreen load={load} openSession={() => {}} copy={copy} save={save} now={NOW} initialSaveOpen />);
  });
  await flush();

  // Start Save CSV (triggers full-session fetch since 10 > 2).
  const csvItem = Array.from(document.querySelectorAll<HTMLElement>("[role='menuitem']")).find(
    (el) => el.textContent?.trim() === translate("ledger.export.csv"),
  )!;
  await act(async () => {
    csvItem.click();
  });

  // Switch range to 30d before full-session fetch settles.
  const tab30d = Array.from(container.querySelectorAll<HTMLButtonElement>("[role='tab']")).find(
    (el) => el.textContent?.trim() === translate("ledger.range.30d"),
  )!;
  await act(async () => {
    tab30d.click();
  });
  await flush();

  // Resolve the stale export fetch: save() must NOT be called for the stale range.
  await act(async () => {
    resolveExportFetch(makeReply({ since: NOW - 7 * 86_400_000, until: NOW }, 10, 10));
    await Promise.resolve();
  });
  expect(saveCalls).toBe(0);

  // Copy CSV with a synchronous throw shows copyFailed notice instead of throwing uncaught.
  const copyButton = Array.from(container.querySelectorAll<HTMLButtonElement>("button")).find(
    (el) => el.textContent?.trim() === translate("ledger.copyCsv"),
  )!;
  await act(async () => {
    copyButton.click();
    await Promise.resolve();
  });
  expect(copyCalls).toBe(1);
  expect(container.textContent).toContain(translate("ledger.copyFailed"));
});
