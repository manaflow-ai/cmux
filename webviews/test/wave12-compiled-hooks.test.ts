import { transformSync } from "@babel/core";
import { plugin } from "bun";
import { afterAll, afterEach, expect, test } from "bun:test";
import babelPluginReactCompiler from "babel-plugin-react-compiler";
import { readFileSync } from "node:fs";
import path from "node:path";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import type { Root } from "react-dom/client";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import type { HeaderPullRequest } from "../src/agent-session/acpmux/header/headerState";
import type { MergeResult } from "../src/agent-session/acpmux/header/PullRequestMerge";
import type { PullRequestOps } from "../src/agent-session/acpmux/header/pullRequestOps";
import type { StableImage } from "../src/agent-session/acpmux/conversation/imageEntries";
import type { UploadCancelled, UploadResult } from "../src/agent-session/acpmux/cloudUploads";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";

const COMPILER_TARGETS = [
  "promptFocus.ts",
  "composerView.ts",
  "useTurnCheckpoints.ts",
  "pullRequestOps.ts",
  "imageEntries.ts",
  "attachmentIntakeModel.ts",
];

const compiledFiles = new Set<string>();
plugin({
  name: "react-compiler-wave12-hooks",
  setup(build) {
    build.onLoad(
      {
        filter:
          /(?:promptFocus|composerView|useTurnCheckpoints|pullRequestOps|imageEntries|attachmentIntakeModel)\.ts$/,
      },
      (args) => {
        const source = readFileSync(args.path, "utf8");
        const transformed = transformSync(source, {
          filename: args.path,
          babelrc: false,
          configFile: false,
          parserOpts: { plugins: ["typescript"] },
          plugins: [[babelPluginReactCompiler, { target: REACT_COMPILER_TARGET }]],
        });
        if (!transformed?.code) {
          throw new Error(`React Compiler produced no code for ${path.basename(args.path)}`);
        }
        if (!transformed.code.includes("react/compiler-runtime")) {
          throw new Error(`Expected React Compiler memoization in ${path.basename(args.path)}`);
        }
        compiledFiles.add(path.basename(args.path));
        return { contents: transformed.code, loader: "ts" };
      },
    );
  },
});

const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Node: dom.window.Node,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const host = dom.window.document.getElementById("root")!;
let root: Root | undefined;

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
    root = undefined;
  }
  host.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("compiled useTurnCheckpoints switches in one render and resets across A -> B -> A", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useTurnCheckpoints } = await import("../src/agent-session/acpmux/changes/useTurnCheckpoints");
  expect(compiledFiles.has("useTurnCheckpoints.ts")).toBe(true);

  const reads: string[] = [];
  const read = async ({ rowId }: { rowId: string }) => {
    reads.push(rowId);
    return new Promise<unknown>(() => {});
  };
  let renders = 0;
  let api: ReturnType<typeof useTurnCheckpoints> | undefined;
  function Probe({ sessionId }: { sessionId: string }) {
    renders += 1;
    api = useTurnCheckpoints(read, sessionId);
    return null;
  }

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Probe, { sessionId: "wave12-a" }));
  });
  await act(async () => {
    api!.request("turn-1");
  });
  expect(api!.get("turn-1")).toEqual({ state: "loading" });

  const beforeSwitch = renders;
  await act(async () => {
    root!.render(createElement(Probe, { sessionId: "wave12-b" }));
  });
  expect(renders - beforeSwitch).toBe(1);
  expect(api!.get("turn-1")).toBeUndefined();

  await act(async () => {
    root!.render(createElement(Probe, { sessionId: "wave12-a" }));
  });
  expect(api!.get("turn-1")).toBeUndefined();
  await act(async () => {
    api!.request("turn-1");
  });
  expect(reads).toEqual(["turn-1", "turn-1"]);
  expect(api!.get("turn-1")).toEqual({ state: "loading" });
});

test("compiled usePullRequestOps guards synchronous double-clicks and drops stale A -> B -> A completions", async () => {
  const { createRoot } = await import("react-dom/client");
  const { usePullRequestOps } = await import("../src/agent-session/acpmux/header/pullRequestOps");
  expect(compiledFiles.has("pullRequestOps.ts")).toBe(true);

  const prA: HeaderPullRequest = {
    number: 10,
    title: "PR A",
    url: "https://github.com/org/repo/pull/10",
    state: "open",
    mergeable: "mergeable",
    review: "approved",
    headSha: "aaa111",
    checks: { state: "passing", passed: 1, total: 1 },
    checkList: [],
  };
  const prB: HeaderPullRequest = {
    ...prA,
    number: 11,
    title: "PR B",
    url: "https://github.com/org/repo/pull/11",
    headSha: "bbb222",
  };
  const resolvers: Array<(res: MergeResult) => void> = [];
  const merge = () =>
    new Promise<MergeResult>((resolve) => {
      resolvers.push(resolve);
    });

  let ops: PullRequestOps | undefined;
  function Probe({ pr }: { pr: HeaderPullRequest }) {
    ops = usePullRequestOps(pr, merge, undefined, "chat-1");
    return null;
  }

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Probe, { pr: prA }));
  });
  expect(ops?.merging.step).toBe("idle");
  expect(ops?.start).toBeDefined();

  await act(async () => {
    ops!.start!.run();
  });
  expect(ops?.merging.step).toBe("confirm");

  // Two synchronous confirm clicks before re-render must trigger only one merge.
  await act(async () => {
    ops!.confirm!.run();
    ops!.confirm!.run();
  });
  expect(resolvers.length).toBe(1);
  expect(ops?.merging.step).toBe("merging");

  // Switch A -> B -> A: new visit to A starts idle and ignores visit 1 completion.
  await act(async () => {
    root!.render(createElement(Probe, { pr: prB }));
  });
  expect(ops?.merging.step).toBe("idle");
  await act(async () => {
    root!.render(createElement(Probe, { pr: prA }));
  });
  expect(ops?.merging.step).toBe("idle");

  await act(async () => {
    resolvers.shift()!({ queued: false });
    await Promise.resolve();
  });
  expect(ops?.merging.step).toBe("idle");
});

test("compiled useStableImage recomputes size/decoded after onLoad measure and survives cache clear", async () => {
  const { createRoot } = await import("react-dom/client");
  const { clearImageEntries, keepSentImage, useStableImage } =
    await import("../src/agent-session/acpmux/conversation/imageEntries");
  expect(compiledFiles.has("imageEntries.ts")).toBe(true);
  clearImageEntries();

  const imgUrl = "data:image/png;base64,iVBORw0KGgo=";
  keepSentImage("img-wave12", { src: imgUrl });
  let latest: StableImage | undefined;
  function Probe({ tick }: { tick: number }) {
    void tick;
    latest = useStableImage({ id: "img-wave12", read: async () => undefined });
    return null;
  }

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Probe, { tick: 0 }));
  });
  expect(latest?.src).toBe(imgUrl);
  expect(latest?.width).toBeUndefined();
  expect(latest?.decoded).toBe(false);

  // Trigger onLoad with natural dimensions: compiled hook must recompute size and decoded.
  await act(async () => {
    latest!.onLoad({
      currentTarget: { naturalWidth: 640, naturalHeight: 480, currentSrc: imgUrl } as HTMLImageElement,
    });
  });
  expect(latest?.width).toBe(640);
  expect(latest?.height).toBe(480);
  expect(latest?.decoded).toBe(true);

  // Evict global cache and re-render: bubble still holds its resolved entry.
  clearImageEntries();
  await act(async () => {
    root!.render(createElement(Probe, { tick: 1 }));
  });
  expect(latest?.src).toBe(imgUrl);
});

test("compiled PromptFocusProvider, useComposerView, and useSendWhenAttached keep identity and reactivity", async () => {
  const { createRoot } = await import("react-dom/client");
  const { PromptFocusProvider, usePromptFocus } = await import("../src/agent-session/acpmux/promptFocus");
  const { useComposerView } = await import("../src/agent-session/acpmux/composer/composerView");
  const { useSendWhenAttached } = await import("../src/agent-session/acpmux/composer/attachmentIntakeModel");
  for (const name of COMPILER_TARGETS) {
    expect(compiledFiles.has(name)).toBe(true);
  }

  const calls: string[] = [];
  const focusFns: Array<() => boolean> = [];
  const views: AcpmuxSnapshot[] = [];
  let holdApi: ReturnType<typeof useSendWhenAttached<string>> | undefined;

  function Child({ snapshot, pending, scope }: { snapshot: AcpmuxSnapshot; pending: number; scope: string }) {
    focusFns.push(usePromptFocus());
    views.push(useComposerView(snapshot));
    holdApi = useSendWhenAttached<string>(pending, scope, pending, () => `gesture-${scope}`);
    return null;
  }

  const baseSnapshot = {
    connection: "connected",
    sessionId: "s-1",
    rows: [],
    queued: [],
    working: false,
    turnTokens: 10,
  } as unknown as AcpmuxSnapshot;

  root = createRoot(host);
  await act(async () => {
    root!.render(
      createElement(
        PromptFocusProvider,
        { focus: () => calls.push("first") },
        createElement(Child, { snapshot: baseSnapshot, pending: 1, scope: "chat-a" }),
      ),
    );
  });
  expect(focusFns[0]!()).toBe(true);
  expect(calls).toEqual(["first"]);

  const sent: Array<string | undefined> = [];
  expect(holdApi!((g) => sent.push(g))).toBe(true);
  expect(sent).toEqual([]);

  // Re-render with new focus callback, irrelevant token update, and pending -> 0.
  const tokenOnlyUpdate = { ...baseSnapshot, turnTokens: 99 } as unknown as AcpmuxSnapshot;
  await act(async () => {
    root!.render(
      createElement(
        PromptFocusProvider,
        { focus: () => calls.push("second") },
        createElement(Child, { snapshot: tokenOnlyUpdate, pending: 0, scope: "chat-a" }),
      ),
    );
  });
  expect(focusFns[1]).toBe(focusFns[0]);
  expect(focusFns[1]!()).toBe(true);
  expect(calls).toEqual(["first", "second"]);
  expect(views[1]).toBe(views[0]);
  expect(sent).toEqual(["gesture-chat-a"]);
});

test("compiled useAttachmentIntake notifies upload cancellation with updated stagedNow when a staged image is removed", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useAttachmentIntake } = await import("../src/agent-session/acpmux/composer/attachmentIntakeModel");
  expect(compiledFiles.has("attachmentIntakeModel.ts")).toBe(true);

  const prevBitmap = scope.createImageBitmap;
  const prevCanvas = scope.OffscreenCanvas;
  scope.createImageBitmap = async () => ({ width: 40, height: 30, close() {} });
  scope.OffscreenCanvas = class {
    constructor(
      public width: number,
      public height: number,
    ) {}
    getContext() {
      return { drawImage() {}, fillRect() {}, fillStyle: "" };
    }
    async convertToBlob({ type }: { type: string }) {
      return new Blob(["pixels"], { type });
    }
  };

  let cancelledAtNotification: boolean[] = [];
  let uploadCancelled: UploadCancelled | undefined;
  let resolveUpload: ((result: UploadResult) => void) | undefined;
  let api: ReturnType<typeof useAttachmentIntake> | undefined;

  function Probe() {
    api = useAttachmentIntake({
      allowImages: true,
      scope: "chat-cancel",
      pasteTarget: () => undefined,
      upload: (_files, cancelled) => {
        uploadCancelled = cancelled;
        cancelled?.subscribe?.(0, () => {
          cancelledAtNotification.push(cancelled(0));
        });
        return new Promise<UploadResult>((resolve) => {
          resolveUpload = resolve;
        });
      },
    });
    return null;
  }

  try {
    root = createRoot(host);
    await act(async () => {
      root!.render(createElement(Probe));
    });

    const image = new File([new Uint8Array([1, 2, 3, 4])], "photo.png", { type: "image/png" });
    let attachDone: Promise<void> | undefined;
    await act(async () => {
      attachDone = api!.attach([image], true, "paste");
      for (let i = 0; i < 8 && !uploadCancelled; i++) {
        await Promise.resolve();
      }
    });
    expect(uploadCancelled).toBeDefined();
    expect(api!.attachments.length).toBe(1);
    expect(uploadCancelled!(0)).toBe(false);

    // Removing the staged image while its original upload is still pending must notify listeners
    // AFTER stagedNow.current is synced, so cancelled() is already true inside the notification.
    cancelledAtNotification = [];
    await act(async () => {
      api!.setAttachments([]);
    });
    expect(cancelledAtNotification).toContain(true);
    expect(uploadCancelled!(0)).toBe(true);

    resolveUpload?.({ paths: [] });
    await act(async () => {
      await attachDone;
    });
  } finally {
    if (prevBitmap === undefined) delete scope.createImageBitmap;
    else scope.createImageBitmap = prevBitmap;
    if (prevCanvas === undefined) delete scope.OffscreenCanvas;
    else scope.OffscreenCanvas = prevCanvas;
  }
});
