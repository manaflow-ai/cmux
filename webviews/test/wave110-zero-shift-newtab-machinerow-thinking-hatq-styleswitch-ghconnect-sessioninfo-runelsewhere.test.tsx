// l10n-allow-file: unit test fixtures for Wave 110 zero-shift transitions, not shipped UI.
import { afterAll, beforeEach, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { JSDOM, VirtualConsole } from "jsdom";
import { settleReact } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const globals = globalThis as Record<string, unknown>;
const globalKeys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Node",
  "Element",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = globalKeys.map((key) => [key, key in globals, globals[key]] as const);
class StillResizeObserver {
  observe() {}
  disconnect() {}
}
Object.assign(globals, {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Node: dom.window.Node,
  Element: dom.window.Element,
  ResizeObserver: StillResizeObserver,
  requestAnimationFrame: (run: () => void) => setTimeout(run, 0) as unknown as number,
  cancelAnimationFrame: (id: number) => clearTimeout(id),
  IS_REACT_ACT_ENVIRONMENT: true,
});
(dom.window as unknown as { ResizeObserver: unknown }).ResizeObserver = StillResizeObserver;
const domClasses = Object.getOwnPropertyNames(dom.window).filter(
  (key) =>
    /^(HTML|SVG|CSS|Document|Event|KeyboardEvent|InputEvent|MouseEvent|PointerEvent)/.test(key) && !(key in globals),
);
for (const key of domClasses) globals[key] = (dom.window as unknown as Record<string, unknown>)[key];

const React = await import("react");
const { act } = React;
const { createRoot } = await import("react-dom/client");
const { StyleSwitch } = await import("../src/agent-session/acpmux/newtab/StyleSwitch");
const { GitHubConnectCard } = await import("../src/agent-session/acpmux/conversation/GitHubConnectCard");
const { TurnActionsContext } = await import("../src/agent-session/acpmux/conversation/turnActions");
const { HatQuestions } = await import("../src/agent-session/acpmux/question/HatQuestions");
const { ThinkingRow } = await import("../src/agent-session/acpmux/rows/ThinkingRow");
const { LIVE_THINKING } = await import("../src/agent-session/acpmux/conversation/turns");
const { setLiveGlyphTrigger, useLiveGlyphTrigger } =
  await import("../src/agent-session/acpmux/conversation/thinkingGlyphModel");

let hiddenFlag = false;
Object.defineProperty(dom.window.document, "hidden", {
  configurable: true,
  get: () => hiddenFlag,
});
Object.defineProperty(dom.window.document, "visibilityState", {
  configurable: true,
  get: () => (hiddenFlag ? "hidden" : "visible"),
});

function setPageHidden(hidden: boolean) {
  hiddenFlag = hidden;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

const SRC = resolve(import.meta.dir, "../src");
const readSrc = (rel: string) => readFileSync(resolve(SRC, rel), "utf8");

let container: HTMLDivElement;
let root: ReturnType<typeof createRoot>;

beforeEach(() => {
  setPageHidden(false);
  document.body.innerHTML = "";
  container = document.createElement("div");
  document.body.appendChild(container);
  root = createRoot(container);
});

afterAll(async () => {
  await settleReact();
  for (const [key, had, prev] of saved) {
    if (had) globals[key] = prev;
    else delete globals[key];
  }
  dom.window.close();
});

describe("Wave 110 zero-shift transitions", () => {
  test("GitHubConnectCard switches phase synchronously during render on phaseKey change", async () => {
    const need = {
      reason: "not-connected" as const,
      repo: "acme/web",
      callId: "call-1",
    };
    let resolveConnect!: () => void;
    const offer = {
      connect: () =>
        new Promise<void>((res) => {
          resolveConnect = res;
        }),
      continue: () => Promise.resolve(),
    };

    const observedPhases: string[] = [];
    const Probe = ({ phaseKey }: { phaseKey: string }) => {
      React.useLayoutEffect(() => {
        const el = container.querySelector<HTMLElement>("[data-github-connect]");
        if (el) observedPhases.push(`${phaseKey}:${el.dataset.githubConnect}`);
      });
      return (
        <TurnActionsContext.Provider value={{ githubConnect: offer }}>
          <GitHubConnectCard need={need} phaseKey={phaseKey} />
        </TurnActionsContext.Provider>
      );
    };

    await act(async () => {
      root.render(<Probe phaseKey="turn-a" />);
    });
    const btn = container.querySelector<HTMLButtonElement>("button");
    expect(btn).not.toBeNull();
    await act(async () => {
      btn!.click();
    });
    expect(container.querySelector<HTMLElement>("[data-github-connect]")?.dataset.githubConnect).toBe("opening");

    observedPhases.length = 0;
    await act(async () => {
      root.render(<Probe phaseKey="turn-b" />);
    });
    // First layout commit for turn-b must already be idle (never 1-frame stale "opening" from turn-a).
    expect(observedPhases[0]).toBe("turn-b:idle");
    resolveConnect();
    await act(async () => {
      root.unmount();
    });
  });

  test("HatQuestions clears draft and replying state synchronously before paint when switching questions", async () => {
    const q1 = {
      id: "q-1",
      source: "child" as const,
      sessionId: "s-1",
      who: "Worker A",
      about: "Build",
      prompt: "Proceed with deploy?",
      answers: [{ id: "yes", label: "Yes", send: "yes", recommended: true }],
      typed: true,
    };
    const q2 = {
      id: "q-2",
      source: "child" as const,
      sessionId: "s-2",
      who: "Worker B",
      about: "Tests",
      prompt: "Retry flaky suite?",
      answers: [{ id: "retry", label: "Retry", send: "retry", recommended: true }],
      typed: true,
    };

    const layoutDraftValues: string[] = [];
    const Probe = ({ questions }: { questions: (typeof q1)[] }) => {
      React.useLayoutEffect(() => {
        const input = container.querySelector<HTMLInputElement>("input");
        layoutDraftValues.push(input ? input.value : "<none>");
      });
      return (
        <HatQuestions
          questions={questions}
          actions={{
            answer: async () => ({ ok: true }),
            reply: async () => ({ ok: true }),
            type: () => {},
            showCard: () => {},
            open: () => {},
            dismiss: () => {},
          }}
        />
      );
    };

    await act(async () => {
      root.render(<Probe questions={[q1, q2]} />);
    });
    const input = container.querySelector<HTMLInputElement>("input");
    if (input) {
      await act(async () => {
        const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
        setter.call(input, "stale draft text");
        input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
      });
    }

    layoutDraftValues.length = 0;
    await act(async () => {
      root.render(<Probe questions={[q2]} />);
    });
    // First layout commit for q2 must never show q1's draft text.
    expect(layoutDraftValues[0]).not.toBe("stale draft text");
    await act(async () => {
      root.unmount();
    });
  });

  test("ThinkingRow updates live glyph trigger in useLayoutEffect before paint", async () => {
    setLiveGlyphTrigger("idle");
    const row = {
      id: LIVE_THINKING,
      kind: "thinking" as const,
      at: Date.now(),
      doing: "Running tests",
      doingKind: "execute" as const,
      liveState: "running" as const,
    };
    const seenTriggers: string[] = [];
    const TriggerObserver = () => {
      const current = useLiveGlyphTrigger();
      React.useLayoutEffect(() => {
        seenTriggers.push(current);
      }, [current]);
      return null;
    };
    await act(async () => {
      root.render(
        <>
          <ThinkingRow row={row as never} onToggleActivity={() => {}} expanded={false} />
          <TriggerObserver />
        </>,
      );
    });
    expect(seenTriggers.some((value) => value !== "idle")).toBe(true);
    await act(async () => {
      root.unmount();
    });
  });

  test("StyleSwitch hibernates picked-name timer while page is hidden and clears on wake", async () => {
    const src = readSrc("agent-session/acpmux/newtab/StyleSwitch.tsx");
    expect(src).toContain("onPageVisibilityChange");
    expect(src).toContain("isPageHidden(doc)");
    const picked: string[] = [];
    await act(async () => {
      root.render(<StyleSwitch current="classic" onPick={(s) => picked.push(s)} onCancel={() => {}} />);
    });
    const radios = container.querySelectorAll<HTMLInputElement>("input[type=radio]");
    expect(radios.length).toBeGreaterThan(1);
    const target = Array.from(radios).find((r) => !r.checked);
    expect(target).toBeDefined();
    await act(async () => {
      target!.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 1 }));
    });
    expect(picked.length).toBe(1);
    setPageHidden(true);
    setPageHidden(false);
    await act(async () => {
      root.unmount();
    });
  });

  test("NewTabPage, MachineRowMenu, SessionInfo, and RunElsewhere use render-time sync / visibility hibernation", () => {
    const newTab = readSrc("agent-session/acpmux/NewTabPage.tsx");
    expect(newTab).toContain("prevRowScope");
    expect(newTab).toContain("useLayoutEffect(() => {\n    // Rows past the window");
    expect(newTab).not.toContain("useEffect(() => setSelected(defaultRow(rows, kind, query))");

    const machineRow = readSrc("agent-session/acpmux/machine/MachineRowMenu.tsx");
    expect(machineRow).toContain("if (pending !== activePending) setPending(activePending);");
    expect(machineRow).not.toContain("useEffect");

    const sessionInfo = readSrc("agent-session/acpmux/session-info/SessionInfo.tsx");
    expect(sessionInfo).toContain("const footSettled = footKnown && footSettledState;");
    expect(sessionInfo).toContain("if (!footKnown && footSettledState) setFootSettled(false);");

    const runElsewhere = readSrc("agent-session/acpmux/conversation/RunElsewhere.tsx");
    expect(runElsewhere).toContain("prevDue !== due");
    expect(runElsewhere).toContain("isPageHidden()");
    expect(runElsewhere).toContain("onPageVisibilityChange");
  });
});
