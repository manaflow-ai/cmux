// l10n-allow-file: test fixture file names and commit messages, not shipped UI.
// The diff viewer stages and commits (cx-ueuc8, dogfood run hq #1893): the chat header's ± opens it,
// and it had no Stage, Commit or Push. On a host that serves `cmux.diff.git.*` it now shows the
// changes view's own Commit and Push (useGitWrite, GitActions) and a file header's Stage, in the
// viewer's language, and each runs as the host's op; the host picks the repository. From a chat
// the ± opens Branch, so there a file with work-tree changes gets Stage too (cx-4ukqc, run 2).
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  customElements: dom.window.customElements,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  // The menu places itself with floating-ui, which reads the page's styles.
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (
    /^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|PointerEvent|MouseEvent|FocusEvent)/.test(key) &&
    !(key in scope)
  )
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const { currentLanguage, setPaneLanguage } = await import("../src/agent-session/acpmux/i18n");

// diffGitSource installs the viewer's git strings over the agent pane's string tables and switches
// the pane's language to the viewer's (diff-viewer/git.ts). Both are process-wide, and bun runs
// every file in one process, so they are saved here, before anything changes them, and restored
// after: left as they are, later files read a table with only the git strings, in Japanese, and
// render raw keys.
const paneLanguageBefore = currentLanguage();
const paneStringsBefore = globalThis.__cmuxPaneStrings;

Object.defineProperty(dom.window.navigator, "languages", { configurable: true, get: () => ["ja"] });

const { act, useState } = await import("react");
const { createRoot } = await import("react-dom/client");
const { loadDiffViewerLabels } = await import("../src/labels");
await loadDiffViewerLabels("ja");
const { diffGitSource, useDiffStageAction } = await import("../src/diff-viewer/git");
const { GitToolbarButtons, GitWriteBar } = await import("../src/agent-session/acpmux/changes/GitActions");
const { useGitWrite } = await import("../src/agent-session/acpmux/changes/useGitWrite");
const { FileHeader } = await import("../src/diff-viewer/FileHeader");
const { createDiffViewerLabelResolver } = await import("../src/labels");

const host = dom.window.document.getElementById("root")!;
const root = createRoot(host);

afterAll(async () => {
  act(() => root.unmount());
  await teardownDom(saved, { window: dom.window, scope });
  globalThis.__cmuxPaneStrings = paneStringsBefore;
  setPaneLanguage(paneLanguageBefore);
});

const HEAD = "0123456789abcdef0123456789abcdef01234567";
const OPS = [
  "cmux.diff.git.status",
  "cmux.diff.git.diff",
  "cmux.diff.git.commit",
  "cmux.diff.git.push",
  "cmux.diff.git.stage",
  "cmux.diff.git.unstage",
];
const calls: [string, unknown][] = [];
const page = {
  call: async (op: string, params: unknown) => {
    calls.push([op, params]);
    if (op === "cmux.diff.git.status")
      return { head: HEAD, branch: "main", upstream: "origin/main", detached: false, ahead: 0 };
    if (op === "cmux.diff.git.diff" && (params as { scope?: string }).scope === "unstaged")
      return { scope: "unstaged", files: [{ path: "src/upload.ts", additions: 1, deletions: 1 }] };
    if (op === "cmux.diff.git.commit")
      return { result: { commit: HEAD, summary: "Retry the upload", filesChanged: 1 }, replayed: false };
    return { ok: true };
  },
  subscribe: async () => () => {},
};
const buttons = () => [...dom.window.document.querySelectorAll("button")];
const button = (text: string) => buttons().find((element) => element.textContent?.trim() === text);

test("a host without the git ops gets no git controls", () => {
  expect(diffGitSource(page as never, ["cmux.diff.prefs.get"])).toBeUndefined();
  expect(diffGitSource(null, OPS)).toBeUndefined();
});

test("the viewer commits through the host and stages a file from its header, in its language", async () => {
  const source = diffGitSource(page as never, OPS)!;
  const staged: string[] = [];
  function Viewer() {
    const [open, setOpen] = useState(false);
    const git = useGitWrite(source, () => {});
    const stage = useDiffStageAction(source, { kind: "unstaged", repoRoot: "/r" }, 0, {
      staged: () => staged.push("refreshed"),
      failed: () => {},
    });
    return (
      <div className="diff-git">
        <GitToolbarButtons git={git} formOpen={open} onToggleForm={() => setOpen((value) => !value)} />
        <GitWriteBar git={git} formOpen={open} onCloseForm={() => setOpen(false)} />
        <FileHeader
          item={{ id: "f1", fileDiff: { name: "src/upload.ts", hunks: [] } } as never}
          label={createDiffViewerLabelResolver(undefined, { language: "ja" })}
          onLoadDiff={() => {}}
          onToggleCollapsed={() => {}}
          onToggleViewed={() => {}}
          stage={stage}
          viewedState="unviewed"
        />
      </div>
    );
  }
  await act(async () => root.render(<Viewer />));
  await act(async () => {});
  expect(calls.map(([op]) => op)).toContain("cmux.diff.git.status");

  // Stage, in Japanese, stages that file through the host.
  await act(async () => button("ステージ")!.click());
  expect(calls).toContainEqual(["cmux.diff.git.stage", { paths: ["src/upload.ts"] }]);
  expect(staged).toEqual(["refreshed"]);

  // Commit opens the changes view's form; its Commit sends the message.
  await act(async () =>
    buttons()
      .find((element) => element.dataset.tool === "commit")!
      .click(),
  );
  const message = dom.window.document.querySelector<HTMLTextAreaElement>(".acpmux-git-message")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLTextAreaElement.prototype, "value")!.set!;
    setter.call(message, "Retry the upload");
    message.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });
  await act(async () => dom.window.document.querySelector<HTMLButtonElement>(".acpmux-git-primary")!.click());
  const commit = calls.find(([op]) => op === "cmux.diff.git.commit");
  expect(commit?.[1]).toMatchObject({ message: "Retry the upload", expected_head: HEAD });
});

test("in Branch, as the chat's ± opens it, a file with work-tree changes gets Stage and a committed one doesn't", async () => {
  const source = diffGitSource(page as never, OPS)!;
  const label = createDiffViewerLabelResolver(undefined, { language: "ja" });
  function Header({ name }: { name: string }) {
    const stage = useDiffStageAction(source, { kind: "branch", repoRoot: "/r", baseRef: "main" }, 0, {
      staged: () => {},
      failed: () => {},
    });
    return (
      <FileHeader
        item={{ id: name, fileDiff: { name, hunks: [] } } as never}
        label={label}
        onLoadDiff={() => {}}
        onToggleCollapsed={() => {}}
        onToggleViewed={() => {}}
        stage={stage}
        viewedState="unviewed"
      />
    );
  }
  await act(async () =>
    root.render(
      <div>
        <Header name="src/upload.ts" />
        <Header name="docs/committed.md" />
      </div>,
    ),
  );
  await act(async () => {});
  const stages = buttons().filter((element) => element.textContent?.trim() === "ステージ");
  expect(stages.length).toBe(1);
  calls.length = 0;
  await act(async () => stages[0]!.click());
  expect(calls).toContainEqual(["cmux.diff.git.stage", { paths: ["src/upload.ts"] }]);
});

const { PullRequestActionButton, PullRequestActionStatus, usePullRequestAction } =
  await import("../src/diff-viewer/PullRequestAction");
type Source = NonNullable<ReturnType<typeof diffGitSource>>;
function PullRequestViewer({ source, disabled = false }: { source: Source; disabled?: boolean }) {
  const action = usePullRequestAction(source);
  return (
    <>
      <PullRequestActionButton action={action} disabled={disabled} />
      <PullRequestActionStatus action={action} />
    </>
  );
}
const prButton = () => host.querySelector<HTMLButtonElement>('[data-tool="pull-request"]')!;

test("Create PR is optional and invokes one host operation for a fresh clean branch, showing remote errors", async () => {
  expect(diffGitSource(page as never, OPS)?.pullRequest).toBeUndefined();
  Object.defineProperty(dom.window.navigator, "languages", { configurable: true, get: () => ["en"] });
  let finish!: (value: unknown) => void;
  let fail!: (error: Error) => void;
  const requests: [string, unknown][] = [];
  const source = diffGitSource(
    {
      ...page,
      call: (op: string, params: unknown) => {
        requests.push([op, params]);
        return new Promise((resolve, reject) => {
          finish = resolve;
          fail = reject;
        });
      },
    } as never,
    [...OPS, "cmux.diff.git.pullRequest"],
  )!;
  await act(async () => root.render(<PullRequestViewer source={source} />));
  expect(prButton().disabled).toBe(false);
  expect(prButton().textContent).toBe("Create PR");
  await act(async () => {
    prButton().click();
    prButton().click();
  });
  expect(requests).toEqual([["cmux.diff.git.pullRequest", {}]]);
  expect(prButton().disabled).toBe(true);
  expect(host.querySelector("output")?.textContent).toBe("Pushing…");
  await act(async () => finish({ url: "https://github.com/o/r/pull/7", number: 7 }));
  expect(prButton().disabled).toBe(false);
  expect(host.querySelector("output")).toBeNull();
  await act(async () => prButton().click());
  await act(async () => fail(new Error("The remote branch is protected; push a feature branch.")));
  expect(host.querySelector('[role="alert"]')?.textContent).toBe(
    "The remote branch is protected; push a feature branch.",
  );
  expect(prButton().textContent).toBe("Create PR");
  expect(prButton().disabled).toBe(false);
  await act(async () => root.render(<PullRequestViewer source={source} disabled />));
  expect(prButton().disabled).toBe(true);
});

test("Create PR discards completion from an old repository and from an unmounted page", async () => {
  let fail!: (error: Error) => void;
  const source = {
    ...diffGitSource(page as never, OPS)!,
    pullRequest: () =>
      new Promise((_, reject) => {
        fail = reject;
      }),
  };
  const next = { ...source, pullRequest: async () => ({ url: "https://github.com/o/next/pull/9" }) };
  await act(async () => root.render(<PullRequestViewer source={source} />));
  await act(async () => prButton().click());
  await act(async () => root.render(<PullRequestViewer source={next} />));
  await act(async () => fail(new Error("Old repository rejection")));
  expect(host.querySelector('[role="alert"]')).toBeNull();
  expect(prButton().disabled).toBe(false);
  await act(async () => root.render(<PullRequestViewer source={source} />));
  await act(async () => prButton().click());
  await act(async () => root.render(null));
  await act(async () => fail(new Error("Closed page rejection")));
  expect(host.textContent).toBe("");
});

// Commit and Push show only where they work (ceremony audit, Leo 2026-11-17): a chat whose folder is
// not on this Mac lists only the read ops, so the viewer has no Commit or Push to refuse with "this
// chat's folder isn't on this Mac"; a merge or rebase that stopped partway turns Commit off instead
// of answering "finish it in a terminal first".
test("a remote chat's viewer, whose host lists only the reads, gets no Commit or Push", () => {
  const reads = ["cmux.diff.git.status", "cmux.diff.git.diff", "cmux.diff.git.fingerprint"];
  expect(diffGitSource(page as never, reads)).toBeUndefined();
});

test("Commit is off while a merge or rebase is in progress, and on again once it ends", async () => {
  let inProgress: string | undefined = "rebase";
  const committed: unknown[] = [];
  const source = {
    ...diffGitSource(page as never, OPS)!,
    status: async () => ({
      head: HEAD,
      branch: "main",
      upstream: "origin/main",
      detached: false,
      ahead: 1,
      ...(inProgress ? { in_progress: inProgress } : {}),
    }),
    commit: async (params: unknown) => {
      committed.push(params);
      return { value: { commit: HEAD, summary: "s" } };
    },
  };
  let refresh!: () => void;
  function Viewer() {
    const git = useGitWrite(source, () => {});
    refresh = git.refresh;
    return <GitToolbarButtons git={git} formOpen={false} onToggleForm={() => {}} />;
  }
  await act(async () => root.render(<Viewer />));
  await act(async () => {});
  const tool = (name: string) => host.querySelector<HTMLButtonElement>(`[data-tool="${name}"]`)!;
  expect(tool("commit").disabled).toBe(true);
  // Push is not about the merge: the branch is still ahead.
  expect(tool("push").disabled).toBe(false);
  expect(host.querySelector('[role="alert"]')).toBeNull();

  inProgress = undefined;
  await act(async () => refresh());
  await act(async () => {});
  expect(tool("commit").disabled).toBe(false);
  expect(committed).toEqual([]);
  await act(async () => root.render(null));
});

test("a merge_in_progress refusal from a stale status reads the status again, so Commit turns off", async () => {
  let statusReads = 0;
  const source = {
    ...diffGitSource(page as never, OPS)!,
    status: async () => {
      statusReads += 1;
      return {
        head: HEAD,
        branch: "main",
        detached: false,
        ahead: 0,
        ...(statusReads > 1 ? { in_progress: "merge" } : {}),
      };
    },
    commit: async () => {
      throw { code: "operation.failed", details: { reason: "merge_in_progress" } };
    },
  };
  let write!: ReturnType<typeof useGitWrite>;
  function Viewer() {
    write = useGitWrite(source, () => {});
    return <GitToolbarButtons git={write} formOpen={false} onToggleForm={() => {}} />;
  }
  await act(async () => root.render(<Viewer />));
  await act(async () => {});
  const commit = () => host.querySelector<HTMLButtonElement>('[data-tool="commit"]')!;
  expect(commit().disabled).toBe(false);
  await act(async () => void (await write.commit("m", "staged", false)));
  await act(async () => {});
  expect(statusReads).toBe(2);
  expect(commit().disabled).toBe(true);
  await act(async () => root.render(null));
});

test("CommitForm restarts Include new files listing when refreshed while on Staged with a pending list request", async () => {
  const pendingLists: Array<(files: { paths: string[]; skipped: number }) => void> = [];
  const git = {
    available: true,
    status: { head: HEAD, branch: "main", upstream: "origin/main", detached: false, ahead: 0 },
    statusFailed: false,
    state: undefined,
    commit: async () => {},
    push: async () => {},
    stage: async () => {},
    unstage: async () => {},
    createPr: async () => {},
    dismiss: () => {},
    listNewFiles: () =>
      new Promise<{ paths: string[]; skipped: number }>((resolve) => {
        pendingLists.push(resolve);
      }),
  };

  let bumpReload!: () => void;
  function Harness() {
    const [reloadKey, setReloadKey] = useState(0);
    bumpReload = () => setReloadKey((value) => value + 1);
    return <GitWriteBar git={git as never} formOpen onCloseForm={() => {}} reloadKey={reloadKey} />;
  }

  await act(async () => root.render(<Harness />));

  const message = dom.window.document.querySelector<HTMLTextAreaElement>(".acpmux-git-message")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLTextAreaElement.prototype, "value")!.set!;
    setter.call(message, "Include fresh untracked files");
    message.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });

  const allRadio = dom.window.document.querySelector<HTMLInputElement>('input[type="radio"][value="all"]')!;
  const stagedRadio = dom.window.document.querySelector<HTMLInputElement>('input[type="radio"][value="staged"]')!;
  const includeNewBox = dom.window.document.querySelector<HTMLInputElement>(
    '.acpmux-git-include-new input[type="checkbox"]',
  )!;
  const submitButton = () => dom.window.document.querySelector<HTMLButtonElement>(".acpmux-git-primary")!;

  // Select All and enable Include new files: starts listNewFiles #1, Commit waits on the list.
  await act(async () => allRadio.click());
  await act(async () => includeNewBox.click());
  expect(pendingLists).toHaveLength(1);
  expect(submitButton().disabled).toBe(true);

  // Switch to Staged and trigger a reload while request #1 is still pending.
  await act(async () => stagedRadio.click());
  await act(async () => bumpReload());

  // Resolving stale request #1 must not leave stale/loading state stuck when returning to All.
  await act(async () => {
    pendingLists[0]!({ paths: ["stale.ts"], skipped: 0 });
    await Promise.resolve();
  });

  // Returning to All starts fresh request #2; once it resolves, Commit is enabled again.
  await act(async () => allRadio.click());
  expect(pendingLists).toHaveLength(2);
  expect(submitButton().disabled).toBe(true);

  await act(async () => {
    pendingLists[1]!({ paths: ["fresh.ts"], skipped: 0 });
    await Promise.resolve();
  });
  expect(submitButton().disabled).toBe(false);
});
