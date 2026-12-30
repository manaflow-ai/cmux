import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { parseUIPick, pickSnippet, UI_PICK_HEADER } from "../src/agent-session/acpmux/composer/uiPickModel";
import { useAnchoredCollapse } from "../src/agent-session/acpmux/conversation/useAnchoredCollapse";
import {
  approvePlan,
  observePlanEdit,
  planScopeFromMarkdown,
  resetPlanScopeDriftForTest,
} from "../src/agent-session/acpmux/planScopeDriftStore";
import { patchName, repositoryFile } from "../src/agent-session/acpmux/turnChanges/viewChanges";
import { planUsedFraction } from "../src/agent-session/acpmux/usageLimits";
import { homeToolGroup, homeToolKind, homeToolTitle } from "../src/pages/home-channels/runBlocks";
import type { HomeRunStep } from "../src/pages/home-channels/types";
import { groupBySite, loginList, siteInitial, tokens } from "../src/pages/passwords/model";
import { hourShares } from "../src/pages/stats/shape";
import { onPopupInsetChange, popupInsetOf, setPopupInsetTop } from "../src/ui/popupInset";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

function withDom(run: (dom: JSDOM) => void): void {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
  });
  const saved = {
    window: globalThis.window,
    document: globalThis.document,
    HTMLElement: globalThis.HTMLElement,
    Node: globalThis.Node,
    CustomEvent: globalThis.CustomEvent,
    Event: globalThis.Event,
    IS_REACT_ACT_ENVIRONMENT: (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT,
  };
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    CustomEvent: dom.window.CustomEvent,
    Event: dom.window.Event,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  try {
    run(dom);
  } finally {
    Object.assign(globalThis, saved);
    dom.window.close();
  }
}

function makeStep(overrides: Partial<HomeRunStep>): HomeRunStep {
  return {
    id: "step-1",
    at: 1,
    kind: "tool",
    attachments: [],
    tool: {
      name: "tool",
      files: [],
    },
    ...overrides,
  } as HomeRunStep;
}

describe("PR #2am runtime perf regressions", () => {
  test("useAnchoredCollapse fallback header correction skips rAF scheduling while parked", () => {
    withDom((dom) => {
      let rafCount = 0;
      const win = dom.window as unknown as {
        requestAnimationFrame: (cb: FrameRequestCallback) => number;
        cancelAnimationFrame: (id: number) => void;
      };
      win.requestAnimationFrame = () => {
        rafCount += 1;
        return rafCount;
      };
      win.cancelAnimationFrame = () => {};

      const scroller = dom.window.document.createElement("div");
      scroller.style.overflowY = "auto";
      Object.defineProperty(scroller, "scrollHeight", { value: 600, configurable: true });
      Object.defineProperty(scroller, "clientHeight", { value: 200, configurable: true });
      dom.window.document.body.appendChild(scroller);

      function Harness() {
        const collapse = useAnchoredCollapse({ defaultOpen: false });
        return (
          <div>
            <button ref={collapse.headerRef} type="button" onClick={(e) => collapse.toggle(e)}>
              Toggle
            </button>
            {collapse.present && <div {...collapse.bodyProps}>Body</div>}
          </div>
        );
      }

      const root = createRoot(scroller);
      act(() => {
        root.render(<Harness />);
      });
      const button = scroller.querySelector("button")!;

      dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
      act(() => {
        button.click();
      });
      expect(rafCount).toBe(0);

      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      act(() => {
        button.click();
      });
      expect(rafCount).toBeGreaterThan(0);

      act(() => {
        root.unmount();
      });
    });
  });

  test("spread-free planUsedFraction, hourShares, and setPopupInsetTop preserve exact max math", () => {
    expect(planUsedFraction(undefined)).toBeUndefined();
    expect(planUsedFraction({ windows: [] })).toBeUndefined();
    expect(
      planUsedFraction({
        windows: [
          { id: "5h", usedPercent: 18 },
          { id: "weekly", usedPercent: 74 },
          { id: "opus", usedPercent: 42 },
        ],
      }),
    ).toBe(0.74);

    expect(hourShares([]).every((share) => share === 0)).toBe(true);
    const shares = hourShares([0, 5, 10, 2.5]);
    expect(shares).toHaveLength(24);
    expect(shares[0]).toBe(0);
    expect(shares[1]).toBe(0.5);
    expect(shares[2]).toBe(1);
    expect(shares[3]).toBe(0.25);
    expect(shares[23]).toBe(0);

    let notifications = 0;
    const stop = onPopupInsetChange(() => {
      notifications += 1;
    });
    try {
      setPopupInsetTop(24, "perf-a");
      expect(popupInsetOf("perf-a")).toBe(24);
      const afterA = notifications;
      // Lower source does not raise the max inset, so listeners do not refire.
      setPopupInsetTop(12, "perf-b");
      expect(notifications).toBe(afterA);
      // Higher source raises the max inset and notifies listeners.
      setPopupInsetTop(48, "perf-b");
      expect(notifications).toBe(afterA + 1);
      setPopupInsetTop(0, "perf-b");
      expect(notifications).toBe(afterA + 2);
      setPopupInsetTop(0, "perf-a");
      expect(popupInsetOf("perf-a")).toBe(0);
    } finally {
      stop();
    }
  });

  test("hoisted uiPickModel, planScopeDriftStore, and viewChanges helpers stay consistent across repeated calls", () => {
    const report = [
      UI_PICK_HEADER,
      "Component: span",
      "Selector: .cv-li__text",
      "Text: the   Cloud",
      "version-check   status",
    ].join("\n");
    expect(parseUIPick(report)).toEqual({
      component: "span",
      selector: ".cv-li__text",
      text: "the Cloud version-check status",
    });
    expect(pickSnippet("the   Cloud   version-check,   status-line", 24)).toBe("the Cloud version-check…");

    resetPlanScopeDriftForTest();
    try {
      const md = "Update `src/auth/login.ts` and `webviews/src/ui/*` (ignore https://example.com/foo/bar.ts).";
      const first = planScopeFromMarkdown(md);
      const second = planScopeFromMarkdown(md);
      expect(first).toEqual(second);
      expect(first).toContain("src/auth/login.ts");
      expect(first).toContain("webviews/src/ui/");

      approvePlan("session-perf", md);
      expect(observePlanEdit("session-perf", ["src/auth/login.ts"])).toBeUndefined();
      expect(observePlanEdit("session-perf", ["webviews/src/ui/popupInset.ts"])).toBeUndefined();
      const drift = observePlanEdit("session-perf", ["billing/invoice.ts"]);
      expect(drift?.area).toBe("billing/");
      expect(observePlanEdit("session-perf", ["billing/other.ts"])).toBeUndefined();
    } finally {
      resetPlanScopeDriftForTest();
    }

    expect(repositoryFile("src/a.ts", "/private/tmp/repo/", "/tmp/repo/")).toBe("src/a.ts");
    expect(repositoryFile("/tmp/repo/src/../lib/b.ts", "/private/tmp/repo", "/tmp/repo")).toBe("lib/b.ts");
    expect(repositoryFile("~/notes.md", "/tmp/repo", "/tmp/repo")).toBeUndefined();
    expect(patchName("/repo/src/a.ts", "/repo/")).toBe("src/a.ts");
    expect(patchName("/tmp/outside.ts", "/repo/")).toBe("/tmp/outside.ts");
  });

  test("runBlocks zero-split titles, Set-backed kinds, and passwords model indexing work identically", () => {
    const cmdStep = makeStep({
      tool: { name: "Bash", files: [], input: { command: "  git status --short \n echo ok" } },
    });
    expect(homeToolTitle(cmdStep)).toBe("git status --short");
    expect(homeToolKind(cmdStep)).toBe("command");

    const todoStep = makeStep({ tool: { name: "TodoWrite", files: [] } });
    expect(homeToolKind(todoStep)).toBe("tool");

    const editStep = makeStep({ tool: { name: "applyPatch", files: [], input: { path: "a.ts" } } });
    expect(homeToolKind(editStep)).toBe("edit");

    const searchStep = makeStep({ tool: { name: "ripgrepSearch", files: [] } });
    expect(homeToolKind(searchStep)).toBe("search");

    const readStep = makeStep({ tool: { name: "readFile", files: [], input: { path: "b.ts" } } });
    expect(homeToolKind(readStep)).toBe("read");

    const captureStep = makeStep({
      tool: { name: "takeScreenshot", files: [] },
    });
    expect(homeToolKind(captureStep)).toBe("capture");

    const group = homeToolGroup([cmdStep, editStep, readStep]);
    expect(group.summary).toBe("Ran 1 command, 1 read, 1 edit");

    expect(tokens("  İSTANBUL   github.com ")).toEqual(["istanbul", "github.com"]);
    expect(siteInitial("www.github.com")).toBe("G");
    expect(siteInitial("www.1password.com")).toBe("1");
    expect(siteInitial("...")).toBe("?");

    const groups = groupBySite(
      [
        { id: "1", site: "github.com", username: "ada", url: "https://github.com", last_used: 10, times_used: 2 },
        { id: "2", site: "github.com", username: "bob", url: "https://github.com", last_used: 20, times_used: 5 },
      ] as Parameters<typeof groupBySite>[0],
      "site",
    );
    const list = loginList(groups);
    expect(list.keys).toEqual(["site:github.com", "login:1", "login:2"]);
    expect(list.place.get("site:github.com")).toBe(0);
    expect(list.place.get("login:2")).toBe(2);
    expect(list.firstStop).toBe(1);
    expect(list.lastStop).toBe(2);
  });
});
