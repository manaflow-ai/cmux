import { afterEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { COPIED_MS } from "../conversation/copyButtonModel";
import { CheckpointReview } from "./Review";
import type { Checkpoint } from "./protocol";
import { checkpointStrings } from "./strings";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "ResizeObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  jest.useRealTimers();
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

const STRINGS = checkpointStrings();

const makeRecord = (id: string): Checkpoint => ({
  checkpoint_id: id,
  repository_id: "repo-1",
  worktree_id: "wt-1",
  ref: `refs/cmux/checkpoints/${id}`,
  object_id: "obj-1",
  revision: "rev-1",
  complete: true,
  base: { head: "abcdef1234567890", branch: "main", detached: false },
  created_at: "2026-12-26T00:00:00Z",
  expires_at: null,
  coverage: { included: 2, omitted: 0, unavailable: 0 },
  included: { tracked: 2, untracked: 0, staged_entries: 0 },
  bytes: { logical: 100, newly_stored: 100 },
  limits: { max_bytes: 1_000_000, max_files: 1_000, max_untracked_file_bytes: 100_000 },
  skipped_total: 0,
  skipped: [],
  pins: [],
});

test("Copy reference resets from copied back to ready after COPIED_MS and clears across checkpoint switches", async () => {
  jest.useFakeTimers();
  const container = installDom();
  root = createRoot(container);
  let resolveSlowCopy!: () => void;
  const cp1 = makeRecord("cp-1");
  const cp2 = makeRecord("cp-2");

  const renderRecord = (record: Checkpoint, onCopy: (r: Checkpoint) => Promise<void>) =>
    act(async () =>
      root!.render(
        <CheckpointReview
          record={record}
          strings={STRINGS}
          onCreate={() => {}}
          onRefresh={() => {}}
          onCopy={onCopy}
          onKeep={() => {}}
          onRelease={() => {}}
          onCancel={() => {}}
        />,
      ),
    );

  await renderRecord(cp1, async () => {});
  const copyButton = () => container.querySelector<HTMLButtonElement>("[data-copy-state]")!;
  expect(copyButton().dataset.copyState).toBe("ready");

  await act(async () => {
    copyButton().click();
    await Promise.resolve();
  });
  expect(copyButton().dataset.copyState).toBe("copied");
  expect(copyButton().textContent).toBe("Copied");

  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS);
  });
  expect(copyButton().dataset.copyState).toBe("ready");
  expect(copyButton().textContent).toBe("Copy reference");

  // Start a slow copy on cp1, switch to cp2 before it settles, then switch back to cp1:
  // late resolution from cp1's earlier copy must not flip cp2 or a freshly visited cp1 to copied.
  await renderRecord(
    cp1,
    () =>
      new Promise<void>((resolve) => {
        resolveSlowCopy = resolve;
      }),
  );
  await act(async () => copyButton().click());
  await renderRecord(cp2, async () => {});
  await act(async () => {
    resolveSlowCopy();
    await Promise.resolve();
  });
  expect(copyButton().dataset.copyState).toBe("ready");

  await renderRecord(cp1, async () => {});
  expect(copyButton().dataset.copyState).toBe("ready");
});
