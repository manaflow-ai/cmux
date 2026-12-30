import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, type ReactElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { readCloudServed } from "../src/agent-session/acpmux/cloudServed";
import { uploadToMachine } from "../src/agent-session/acpmux/cloudUploads";
import { dedupe, folderTail, readComposerStatus } from "../src/agent-session/acpmux/composerStatusModel";
import { dispatchCall } from "../src/agent-session/acpmux/conversation/dispatchCalls";
import { normalizeCatalog, normalizeFolderProfiles } from "../src/agent-session/acpmux/direct/catalog";
import { permissionFromMessage, permissionPlan } from "../src/agent-session/acpmux/direct/permissions";
import { planBuildReply, planBuildStarted } from "../src/agent-session/acpmux/planBuild/planBuild";
import { chatOutputs } from "../src/agent-session/acpmux/session-info/chatOutputs";
import { routeCard } from "../src/pages/settings/categories";
import { PopupResizeGrips } from "../src/ui/PopupResize";
import { teardownDom } from "./support/domTeardown";

const PAGE_HIDDEN_ATTR = "data-cmux-page-hidden";

const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});

const scope = globalThis as Record<string, unknown>;
const saved: Array<[string, boolean, unknown]> = [];
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MutationObserver: dom.window.MutationObserver,
  localStorage: dom.window.localStorage,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const [key, value] of Object.entries(replacements)) {
  saved.push([key, key in scope, scope[key]]);
  scope[key] = value;
}

const cleanups: Array<() => void> = [];

afterEach(() => {
  while (cleanups.length > 0) cleanups.pop()?.();
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
  window.localStorage.clear();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

async function flushMicrotasks(): Promise<void> {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
}

function mount(element: ReactElement): { container: HTMLDivElement; unmount: () => void } {
  const container = document.createElement("div");
  document.body.appendChild(container);
  let root: Root | undefined;
  act(() => {
    root = createRoot(container);
    root.render(element);
  });
  const unmount = () => {
    act(() => {
      root?.unmount();
    });
    container.remove();
  };
  cleanups.push(unmount);
  return { container, unmount };
}

describe("PR #2az parked-tab PopupResize observer deferral and zero-flatMap hot paths", () => {
  test("PopupResizeGrips defers data-side/data-align MutationObserver updates while parked and catches up on reveal", async () => {
    const view = mount(
      <div className="popup-shell" data-side="bottom" data-align="start">
        <PopupResizeGrips resize={{ id: "test.parked.popup" }} side="bottom" align="start" />
      </div>,
    );

    const popup = view.container.querySelector<HTMLElement>(".popup-shell")!;
    const yGrip = () => view.container.querySelector<HTMLElement>('.ui-popup-resize[data-axis="y"]')!;
    expect(yGrip().dataset.side).toBe("bottom");

    // Park the page and mutate data-side -> stays deferred while parked.
    await act(async () => {
      document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
      await flushMicrotasks();
    });
    await act(async () => {
      popup.dataset.side = "top";
      await flushMicrotasks();
    });
    expect(yGrip().dataset.side).toBe("bottom");

    // Reveal flushes placement immediately.
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(yGrip().dataset.side).toBe("top");
  });

  test("composerStatusModel readComposerStatus, dedupe, and zero-split folderTail", () => {
    const parsed = readComposerStatus({
      items: [
        { kind: "queuePaused", level: "attention", words: "status.queuePaused.paused", since: 20 },
        { kind: "queuePaused", level: "problem", words: "status.queuePaused.why", since: 10 },
        { kind: "invalid", level: "info", words: "x" },
      ],
      facts: [{ kind: "branch", text: "main", live: true }, { kind: "unknown" }],
    });
    expect(parsed?.items.length).toBe(2);
    expect(parsed?.facts.length).toBe(1);
    const deduped = dedupe(parsed!.items);
    expect(deduped.length).toBe(1);
    expect(deduped[0]!.level).toBe("problem");

    expect(folderTail("/Users/leo/projects/cmux")).toBe("projects/cmux");
    expect(folderTail("/Users/leo/projects/cmux///")).toBe("projects/cmux");
    expect(folderTail("a\\b\\c")).toBe("b/c");
    expect(folderTail("/cmux")).toBe("/cmux");
    expect(folderTail("cmux")).toBe("cmux");
    expect(folderTail("a/b")).toBe("a/b");
  });

  test("dispatchCalls single-collector records and O(1) Codex envelope matching", () => {
    const call = dispatchCall({
      kind: "tool",
      text: "codex dispatch",
      tool: {
        id: "t1",
        title: "mcp",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({
          server: "acpmux",
          tool: "agent_dispatch",
          arguments: { title: "Audit", to: { name: "worker-1", host: "cmux35" }, brief: "Check perf" },
        }),
        output: JSON.stringify({ status: "queued", briefId: "b-1" }),
      },
    });
    expect(call?.kind).toBe("dispatch");
    expect(call?.title).toBe("Audit");
    expect(call?.to).toBe("worker-1");
    expect(call?.host).toBe("cmux35");
    expect(call?.status).toBe("queued");
    expect(call?.briefId).toBe("b-1");
  });

  test("cloudServed readCloudServed & cloudUploads legacy path filtering", async () => {
    const served = readCloudServed({
      runnableFamilies: ["claude", "codex", 123],
      families: { claude: true, codex: false },
      reasons: { codex: "signedOut" },
      servedHarnesses: ["claude-code", ""],
    });
    expect(served).toEqual({
      runnableFamilies: ["claude", "codex"],
      servedHarnesses: ["claude-code"],
      families: { claude: true, codex: false },
      reasons: { codex: "signedOut" },
    });

    const f1 = new File(["hello"], "a.txt", { type: "text/plain" });
    const f2 = new File(["world"], "b.txt", { type: "text/plain" });
    const result = await uploadToMachine(
      [f1, f2],
      async (method) => {
        if (method === "chat.upload.begin") {
          const err = new Error("unsupported") as Error & { code?: string };
          err.code = "unsupported";
          throw err;
        }
        return { uploads: [{ path: "/tmp/b.txt" }] };
      },
      (index) => index === 0,
    );
    expect(result).toEqual({ paths: ["", "/tmp/b.txt"] });
  });

  test("chatOutputs, direct/catalog, direct/permissions, planBuild, and settings/categories", () => {
    const outputs = chatOutputs(
      [
        {
          id: "r1",
          kind: "activity",
          at: 1,
          version: 1,
          items: [
            {
              kind: "tool",
              text: "write",
              tool: {
                id: "w1",
                title: "Write",
                kind: "edit",
                status: "completed",
                diffs: [{ path: "/work/report.pdf", newText: "pdf" }],
              },
            },
          ],
        } as never,
      ],
      "/work/",
    );
    expect(outputs).toEqual([{ path: "/work/report.pdf", displayPath: "report.pdf" }]);

    const catalog = normalizeCatalog({
      defaultHarness: "claude",
      harnesses: {
        claude: {
          displayName: "Claude Code",
          models: [{ id: "opus", curated: true, shortName: "Opus", efforts: ["high", 1] }],
          reported: {
            modes: [{ id: "auto", name: "Auto" }, { id: "" }],
            startModeId: "auto",
          },
          start: { model: "opus", effort: "high", modelSource: "saved" },
        },
      },
    });
    expect(catalog.length).toBe(1);
    expect(catalog[0]!.ownStartMode).toBe("auto");
    expect(catalog[0]!.start?.model).toBe("opus");
    expect(
      normalizeFolderProfiles({
        folderProfiles: [{ id: "p1", folder: "/repo", state: "enabled", diagnostics: [{ message: "ok" }] }],
      }).length,
    ).toBe(1);

    const perm = permissionFromMessage(
      {
        sessionId: "s1",
        permissionId: "p1",
        request: {
          title: "Run",
          toolCall: {
            kind: "read",
            locations: [{ path: "/repo/a.ts" }],
            _meta: {
              claude: { suggestions: ["allow-a", { rules: [{ toolName: "Bash", ruleContent: "git status" }] }] },
            },
          },
          options: [{ optionId: "allow", name: "Allow", kind: "allow_once" }],
        },
      },
      "s1",
    );
    expect(perm?.scope).toEqual({ kind: "resource", value: "/repo/a.ts" });
    expect(perm?.rule).toContain("allow-a, git status");
    expect(
      permissionPlan(
        { kind: "switch_mode", content: [{ type: "content", content: { type: "text", text: "Step 1" } }] },
        undefined,
      ),
    ).toBe("Step 1");

    const started = planBuildStarted({
      buildId: "b1",
      target: "compare",
      builds: [{ sessionId: "c1", harness: "claude" }],
      failed: [{ harness: "codex", error: "missing" }, {}],
    });
    expect(started?.failed).toEqual([{ harness: "codex", error: "missing" }]);
    const reply = planBuildReply({
      buildId: "b1",
      builds: [{ sessionId: "c1", added: 5, removed: 2, files: [{ path: "a.ts", added: 5, removed: 2 }, {}] }],
    });
    expect(reply?.builds[0]!.files.length).toBe(1);

    expect(routeCard("accounts", "card.machines:2", "accounts")).toBe("machines");
  });
});
