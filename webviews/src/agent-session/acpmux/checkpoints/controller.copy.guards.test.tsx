import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { StrictMode, act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { useCheckpoints } from "./controller";
import { CHECKPOINT_OPS, type Checkpoint, type CheckpointList, type CheckpointTarget } from "./protocol";
import { checkpointStrings } from "./strings";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

const STRINGS = checkpointStrings();

function makeRecord(id: string): Checkpoint {
  return {
    checkpoint_id: id,
    repository_id: "repo-1",
    worktree_id: "wt-1",
    ref: `refs/cmux/checkpoints/${id}`,
    object_id: "obj-1",
    revision: "1",
    complete: true,
    base: { head: "abcdef1234567890", branch: "main", detached: false },
    created_at: "2026-12-26T00:00:00Z",
    expires_at: null,
    coverage: { included: 1, omitted: 0, unavailable: 0 },
    included: { tracked: 1, untracked: 0, staged_entries: 0 },
    bytes: { logical: 100, newly_stored: 100 },
    limits: { max_bytes: 1_000_000, max_files: 1_000, max_untracked_file_bytes: 100_000 },
    skipped_total: 0,
    skipped: [],
    pins: [],
  };
}

function makeList(record: Checkpoint): CheckpointList {
  return {
    repository_id: "repo-1",
    worktree_id: "wt-1",
    checkpoints: [record],
    next_cursor: null,
    candidates: [],
    limits: { max_bytes: 1_000_000, max_files: 1_000, max_untracked_file_bytes: 100_000 },
  };
}

function Harness({
  target,
  request,
}: {
  target: CheckpointTarget;
  request: (method: string, params: Record<string, unknown>) => Promise<unknown>;
}) {
  const { show, review } = useCheckpoints({
    request,
    target,
    online: true,
    strings: STRINGS,
    options: {
      capabilities: async () => ({ checkpoints: true }),
      persistence: {
        get: async () => undefined,
        set: async () => {},
        delete: async () => {},
      },
    },
  });
  return (
    <div>
      <button type="button" data-testid="open-review" onClick={show}>
        Open
      </button>
      {review}
    </div>
  );
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("useCheckpoints onCopy stale rejection guards", () => {
  test("ignores rejected clipboard write after target switch while showing error for active target", async () => {
    const recA = makeRecord("cp-a");
    const recB = makeRecord("cp-b");
    const request = async (method: string, params: Record<string, unknown>) => {
      if (method === CHECKPOINT_OPS.list) {
        return makeList(params.cwd === "/repo-a" ? recA : recB);
      }
      if (method === CHECKPOINT_OPS.create) {
        return {
          result: params.cwd === "/repo-a" ? recA : recB,
          revision: "2",
          replayed: false,
        };
      }
      return { checkpoints: true };
    };

    let rejectWrite!: (err: Error) => void;
    Object.defineProperty(window.navigator, "clipboard", {
      configurable: true,
      value: {
        writeText: () =>
          new Promise<void>((_resolve, reject) => {
            rejectWrite = reject;
          }),
      },
    });

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <StrictMode>
          <Harness target={{ cwd: "/repo-a", sessionId: "s1", hostKind: "local" }} request={request} />
        </StrictMode>,
      );
      await Promise.resolve();
    });

    // Open review on /repo-a and create checkpoint so Copy reference button appears.
    await act(async () => {
      container!.querySelector<HTMLButtonElement>('[data-testid="open-review"]')!.click();
      await Promise.resolve();
    });
    const createBtn = [...container.querySelectorAll<HTMLButtonElement>("button")].find(
      (b) => b.textContent?.trim() === STRINGS.create,
    );
    expect(createBtn).toBeDefined();
    await act(async () => {
      createBtn!.click();
      await Promise.resolve();
    });

    const copyBtnA = container.querySelector<HTMLButtonElement>("[data-copy-state]");
    expect(copyBtnA).toBeTruthy();
    await act(async () => {
      copyBtnA!.click();
    });
    const staleReject = rejectWrite;

    // Switch target to /repo-b and open its review before /repo-a's clipboard write rejects.
    await act(async () => {
      root?.render(
        <StrictMode>
          <Harness target={{ cwd: "/repo-b", sessionId: "s2", hostKind: "local" }} request={request} />
        </StrictMode>,
      );
      await Promise.resolve();
    });
    await act(async () => {
      container!.querySelector<HTMLButtonElement>('[data-testid="open-review"]')!.click();
      await Promise.resolve();
    });

    // Reject stale /repo-a copy: /repo-b must NOT show strings.failed.
    await act(async () => {
      staleReject(new Error("denied-a"));
      await Promise.resolve();
    });
    expect(container.textContent).not.toContain(STRINGS.failed);

    // Now create & fail copy on active /repo-b: MUST show strings.failed.
    const createBtnB = [...container.querySelectorAll<HTMLButtonElement>("button")].find(
      (b) => b.textContent?.trim() === STRINGS.create,
    );
    expect(createBtnB).toBeDefined();
    await act(async () => {
      createBtnB!.click();
      await Promise.resolve();
    });
    const copyBtnB = container.querySelector<HTMLButtonElement>("[data-copy-state]");
    expect(copyBtnB).toBeTruthy();
    await act(async () => {
      copyBtnB!.click();
    });
    await act(async () => {
      rejectWrite(new Error("denied-b"));
      await Promise.resolve();
    });
    expect(container.textContent).toContain(STRINGS.failed);
  });
});
