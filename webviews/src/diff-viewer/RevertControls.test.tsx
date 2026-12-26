import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import type { DiffSource } from "../diff/generated/protocol";
import type { DiffItem } from "../diff-stream";
import type { DiffViewerLabelKey } from "../labels";
import { DiffBulkBar, REVERT_NOTICE_MS, useDiffRevert, type DiffRevert } from "./RevertControls";
import type { DiffRevertSource } from "./revert";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

type Scheduled = { id: number; fn: () => void; delay: number; cleared: boolean };

function installDom() {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "setTimeout",
    "clearTimeout",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);

  const timers: Scheduled[] = [];
  let nextId = 1;
  const fakeSetTimeout = ((fn: () => void, delay = 0) => {
    const entry: Scheduled = { id: nextId++, fn, delay, cleared: false };
    timers.push(entry);
    return entry.id;
  }) as unknown as typeof setTimeout;
  const fakeClearTimeout = ((id: number) => {
    const entry = timers.find((item) => item.id === id);
    if (entry) entry.cleared = true;
  }) as unknown as typeof clearTimeout;

  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    setTimeout: fakeSetTimeout,
    clearTimeout: fakeClearTimeout,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  return { container: dom.window.document.getElementById("root")!, timers };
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

const label = (key: DiffViewerLabelKey) => key;

const sampleItem: DiffItem = {
  id: "file-1",
  fileDiff: {
    name: "src/app.ts",
    type: "change",
    deletionLines: ["old\n"],
    additionLines: ["new\n"],
    hunks: [
      {
        hunkSpecs: "@@ -1,1 +1,1 @@",
        deletionStart: 1,
        deletionCount: 1,
        additionStart: 1,
        additionCount: 1,
        hunkContent: [{ type: "change", deletions: 1, additions: 1, deletionLineIndex: 0, additionLineIndex: 0 }],
      },
    ],
  },
} as unknown as DiffItem;

function Harness({
  source,
  shown,
  refresh,
  onRevert,
}: {
  source: DiffRevertSource;
  shown: DiffSource;
  refresh: () => void;
  onRevert: (revert: DiffRevert) => void;
}) {
  const revert = useDiffRevert({
    source,
    stage: undefined,
    shown,
    items: [sampleItem],
    complete: true,
    label,
    refresh,
  });
  onRevert(revert);
  return <DiffBulkBar revert={revert} label={label} />;
}

test("switching diff scope clears prior notice/busy and ignores late settlements from the previous scope", async () => {
  const { container } = installDom();
  let rejectRepoA!: (error: Error) => void;
  let resolveRepoB!: () => void;
  let refreshes = 0;
  let calls = 0;
  const source: DiffRevertSource = {
    revert: {
      discard: () => {
        calls += 1;
        if (calls === 1) {
          return new Promise((_, reject) => {
            rejectRepoA = reject;
          });
        }
        return new Promise<void>((resolve) => {
          resolveRepoB = resolve;
        });
      },
      discardHunk: async () => undefined,
      undo: async () => undefined,
    },
  };
  let latest!: DiffRevert;
  const repoA: DiffSource = { kind: "unstaged", repoRoot: "/repo-a" };
  const repoB: DiffSource = { kind: "unstaged", repoRoot: "/repo-b" };

  await act(async () => {
    root = createRoot(container);
    root.render(
      <Harness source={source} shown={repoA} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });

  // Start revert in repo A, then switch to repo B while repo A is still in flight.
  await act(async () => latest.revertAll!());
  expect(latest.busy).toBe(true);

  await act(async () => {
    root!.render(
      <Harness source={source} shown={repoB} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });
  expect(latest.busy).toBe(false);
  expect(latest.notice).toBeUndefined();

  // Start revert in repo B, then let repo A fail late.
  await act(async () => latest.revertAll!());
  expect(latest.busy).toBe(true);

  await act(async () => {
    rejectRepoA(new Error("repo A failed"));
    await Promise.resolve();
  });
  // Repo A's late failure must not clear repo B's busy lock, show an error in repo B, or refresh repo B.
  expect(latest.busy).toBe(true);
  expect(latest.notice).toBeUndefined();
  expect(refreshes).toBe(0);

  await act(async () => {
    resolveRepoB();
    await Promise.resolve();
  });
  expect(latest.busy).toBe(false);
  expect(refreshes).toBe(1);
});

test("a second failure with the same message cancels the first notice timer so it cannot clear early", async () => {
  const { container, timers } = installDom();
  const source: DiffRevertSource = {
    revert: {
      discard: async () => {
        throw new Error("boom");
      },
      discardHunk: async () => undefined,
      undo: async () => undefined,
    },
  };
  let latest!: DiffRevert;
  const repo: DiffSource = { kind: "unstaged", repoRoot: "/repo-timer" };

  await act(async () => {
    root = createRoot(container);
    root.render(<Harness source={source} shown={repo} refresh={() => undefined} onRevert={(r) => (latest = r)} />);
  });

  await act(async () => latest.revertAll!());
  await act(async () => {});
  expect(latest.notice).toBe("revertFailed");
  const firstTimer = timers.find((entry) => entry.delay === REVERT_NOTICE_MS && !entry.cleared)!;
  expect(firstTimer).toBeDefined();

  // Trigger a second failure with the same fallback message.
  await act(async () => latest.revertAll!());
  await act(async () => {});
  expect(firstTimer.cleared).toBe(true);
  expect(latest.notice).toBe("revertFailed");

  const secondTimer = timers.find(
    (entry) => entry.id !== firstTimer.id && entry.delay === REVERT_NOTICE_MS && !entry.cleared,
  )!;
  expect(secondTimer).toBeDefined();

  // Firing the stale first timer callback must be a no-op; the second timer clears the notice.
  await act(async () => firstTimer.fn());
  expect(latest.notice).toBe("revertFailed");

  await act(async () => secondTimer.fn());
  expect(latest.notice).toBeUndefined();
});

test("a synchronous throw from revert recovers busy cleanly and surfaces the error", async () => {
  const { container } = installDom();
  let refreshes = 0;
  const source: DiffRevertSource = {
    revert: {
      discard: () => {
        throw new Error("sync failure");
      },
      discardHunk: async () => undefined,
      undo: async () => undefined,
    },
  };
  let latest!: DiffRevert;
  const repo: DiffSource = { kind: "unstaged", repoRoot: "/repo-sync" };

  await act(async () => {
    root = createRoot(container);
    root.render(
      <Harness source={source} shown={repo} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });

  await act(async () => latest.revertAll!());
  await act(async () => {});
  expect(latest.busy).toBe(false);
  expect(latest.notice).toBe("revertFailed");
  expect(refreshes).toBe(1);
});

test("pending hunk revert records its Undo token for the originating scope even after switching scopes and returning", async () => {
  const { container } = installDom();
  let resolveHunk!: (token: string | undefined) => void;
  let refreshes = 0;
  const undone: string[] = [];
  const source: DiffRevertSource = {
    revert: {
      discard: async () => undefined,
      discardHunk: () =>
        new Promise<string | undefined>((resolve) => {
          resolveHunk = resolve;
        }),
      undo: async (token) => {
        undone.push(token);
      },
    },
  };
  let latest!: DiffRevert;
  const unstaged: DiffSource = { kind: "unstaged", repoRoot: "/repo-undo" };
  const staged: DiffSource = { kind: "staged", repoRoot: "/repo-undo" };

  await act(async () => {
    root = createRoot(container);
    root.render(
      <Harness source={source} shown={unstaged} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });

  // Start a hunk revert in Unstaged, switch to Staged before it resolves, then resolve it.
  const actions = latest.hunkActions(sampleItem)!;
  await act(async () => actions.revert!.run(0));
  expect(latest.busy).toBe(true);

  await act(async () => {
    root!.render(
      <Harness source={source} shown={staged} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });
  expect(latest.busy).toBe(false);
  expect(latest.undo).toBeUndefined();

  await act(async () => {
    resolveHunk("tok-1");
    await Promise.resolve();
  });
  // Staged must not refresh or expose Unstaged's Undo token.
  expect(refreshes).toBe(0);
  expect(latest.undo).toBeUndefined();

  // Returning to Unstaged exposes the recorded Undo token.
  await act(async () => {
    root!.render(
      <Harness source={source} shown={unstaged} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });
  expect(latest.undo).toBeDefined();
  await act(async () => latest.undo!());
  await act(async () => {});
  expect(undone).toEqual(["tok-1"]);
  expect(latest.undo).toBeUndefined();
});

test("pending Undo spends its originating token even if the user switched scopes before it settled", async () => {
  const { container } = installDom();
  let resolveUndo!: () => void;
  let refreshes = 0;
  const source: DiffRevertSource = {
    revert: {
      discard: async () => undefined,
      discardHunk: async () => "tok-spend",
      undo: () =>
        new Promise<void>((resolve) => {
          resolveUndo = resolve;
        }),
    },
  };
  let latest!: DiffRevert;
  const unstaged: DiffSource = { kind: "unstaged", repoRoot: "/repo-spend" };
  const staged: DiffSource = { kind: "staged", repoRoot: "/repo-spend" };

  await act(async () => {
    root = createRoot(container);
    root.render(
      <Harness source={source} shown={unstaged} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });

  // Earn an Undo token in Unstaged.
  await act(async () => latest.hunkActions(sampleItem)!.revert!.run(0));
  await act(async () => {});
  expect(latest.undo).toBeDefined();
  expect(refreshes).toBe(1);

  // Trigger Undo, switch to Staged before it resolves, then let it resolve.
  await act(async () => latest.undo!());
  await act(async () => {
    root!.render(
      <Harness source={source} shown={staged} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });
  await act(async () => {
    resolveUndo();
    await Promise.resolve();
  });
  // Staged must not refresh from Unstaged's settled Undo.
  expect(refreshes).toBe(1);

  // Returning to Unstaged must not still offer the already-spent token.
  await act(async () => {
    root!.render(
      <Harness source={source} shown={unstaged} refresh={() => (refreshes += 1)} onRevert={(r) => (latest = r)} />,
    );
  });
  expect(latest.undo).toBeUndefined();
});
