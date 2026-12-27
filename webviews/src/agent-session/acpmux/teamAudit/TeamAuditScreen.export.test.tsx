// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { LedgerSaveOutcome } from "../ledger/LedgerScreen";
import { settleReact } from "../../../../test/support/domTeardown";
import { importWithDom } from "../../../../test/support/importWithDom";

const { translate } = await importWithDom(() => import("../i18n"));
const { TeamAuditScreen } = await importWithDom(() => import("./TeamAuditScreen"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const w = dom.window as unknown as Record<string, unknown>;
  const next: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    MouseEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(next)) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, next);
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function flush() {
  for (let i = 0; i < 4; i++) {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  }
}

const totals = {
  inputTokens: 100,
  outputTokens: 20,
  cacheReadTokens: 0,
  cacheWriteTokens: 0,
  cacheHitRate: 0,
  turns: 3,
  toolCalls: 4,
  wallMs: 60_000,
  sessions: 1,
};

const okReply = {
  status: "ok",
  audit: {
    scope: "team",
    range: { since: "2026-10-11", until: "2026-11-09" },
    groupBy: "person",
    totals,
    rows: [{ key: "ada", ...totals }],
  },
};

function menuItem(text: string): HTMLElement {
  const item = Array.from(document.querySelectorAll<HTMLElement>("[role='menuitem']")).find(
    (el) => el.textContent?.trim() === text,
  );
  if (!item) throw new Error(`missing menuitem: ${text}`);
  return item;
}

test("TeamAuditScreen drops stale CSV export notice after range switch and handles sync export throw", async () => {
  const container = installDom();
  let resolveCsv!: (value: unknown) => void;
  let csvCalls = 0;
  const load = (params: Record<string, unknown>) => {
    if (params.format === "csv") {
      csvCalls += 1;
      if (csvCalls === 1) {
        return new Promise((resolve) => {
          resolveCsv = resolve;
        });
      }
      throw new Error("sync csv fail");
    }
    return Promise.resolve(okReply);
  };

  await act(async () => {
    root = createRoot(container);
    root.render(<TeamAuditScreen load={load} now={Date.UTC(2026, 10, 9, 15)} initialExportOpen />);
  });
  await flush();

  // Trigger CSV export, then immediately switch range to 7d before CSV settles.
  await act(async () => {
    menuItem(translate("teamAudit.export")).click();
  });
  expect(csvCalls).toBe(1);

  const tab7d = Array.from(container.querySelectorAll<HTMLButtonElement>("[role='tab']")).find(
    (el) => el.textContent?.trim() === translate("ledger.range.7d"),
  )!;
  await act(async () => {
    tab7d.click();
  });
  await flush();

  // Resolve the stale CSV export: must NOT show a stale saved notice on the 7d view.
  await act(async () => {
    resolveCsv({ status: "saved", path: "/tmp/old-30d.csv" });
    await Promise.resolve();
  });
  expect(container.querySelector(".cst-table-note")?.textContent ?? "").not.toContain("/tmp/old-30d.csv");

  // Trigger CSV again where load throws synchronously: must show failure notice instead of crashing.
  await act(async () => {
    menuItem(translate("teamAudit.export")).click();
    await Promise.resolve();
  });
  expect(csvCalls).toBe(2);
  expect(container.textContent).toContain(translate("teamAudit.failed"));
});

test("TeamAuditScreen drops superseded JSON export notice when a newer export runs", async () => {
  const container = installDom();
  let resolveJson!: (outcome: LedgerSaveOutcome) => void;
  const save = () =>
    new Promise<LedgerSaveOutcome>((resolve) => {
      resolveJson = resolve;
    });
  const load = (params: Record<string, unknown>) => {
    if (params.format === "csv") return Promise.resolve({ status: "saved", path: "/tmp/latest.csv" });
    return Promise.resolve(okReply);
  };

  await act(async () => {
    root = createRoot(container);
    root.render(<TeamAuditScreen load={load} save={save} now={Date.UTC(2026, 10, 9, 15)} initialExportOpen />);
  });
  await flush();

  await act(async () => {
    menuItem(translate("teamAudit.exportJson")).click();
  });
  await act(async () => {
    menuItem(translate("teamAudit.export")).click();
    await Promise.resolve();
  });
  expect(container.textContent).toContain("/tmp/latest.csv");

  // Resolve the earlier JSON export with "copied": must NOT overwrite the newer CSV notice.
  await act(async () => {
    resolveJson("copied");
    await Promise.resolve();
  });
  expect(container.textContent).toContain("/tmp/latest.csv");
  expect(container.textContent).not.toContain(translate("ledger.export.copied"));
});
