// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { AddProjectPanel } from "../src/agent-session/acpmux/AddProjectPanel";
import { EmojiMenu } from "../src/agent-session/acpmux/EmojiMenu";
import type { EmojiMatch } from "../src/agent-session/acpmux/emojiShortcodes";
import { Inspector } from "../src/agent-session/acpmux/Inspector";
import { ProjectChooser } from "../src/agent-session/acpmux/ProjectChooser";
import { SavedEnvironmentPanel } from "../src/agent-session/acpmux/SavedEnvironmentPanel";
import { EnvVarsSection } from "../src/agent-session/acpmux/cloudOptions/EnvVarsSection";
import { SnapshotSection } from "../src/agent-session/acpmux/cloudOptions/SnapshotSection";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { AcpWireLog, WireEntry } from "../src/agent-session/acpmux/wire";
import type { CloudEnvironment } from "../src/pages/cloud/environmentModel";
import { Menu, MenuPopup } from "../src/ui/Menu";
import { UiProvider } from "../src/ui/UiProvider";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM;
let activeRoot: Root | null = null;
let hiddenFlag = false;

function setHidden(next: boolean) {
  hiddenFlag = next;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

beforeAll(() => {
  dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => hiddenFlag,
  });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hiddenFlag ? "hidden" : "visible"),
  });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    DocumentFragment: dom.window.DocumentFragment,
    ShadowRoot: dom.window.ShadowRoot,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, val] of Object.entries(globals)) {
    saved.set(key, scope[key]);
    Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
  }
});

afterEach(async () => {
  hiddenFlag = false;
  if (activeRoot) {
    const r = activeRoot;
    activeRoot = null;
    act(() => r.unmount());
    await settleReact();
  }
  const container = dom.window.document.getElementById("root");
  if (container) container.innerHTML = "";
});

afterAll(() => {
  dom?.window.close();
  for (const [key, val] of saved) {
    if (val === undefined) delete scope[key];
    else Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
  }
});

function rootEl(): HTMLElement {
  return dom.window.document.getElementById("root")!;
}

function mountRoot(): Root {
  const container = rootEl();
  const root = createRoot(container);
  activeRoot = root;
  return root;
}

function makeWire(entries: WireEntry[]): AcpWireLog {
  return {
    entries: () => entries,
    subscribe: () => () => {},
    stats: () => ({ sent: entries.length, received: 0, dropped: 0 }),
    clear: () => {},
    record: () => {},
  } as unknown as AcpWireLog;
}

function makeEnv(id: string, name: string): CloudEnvironment {
  return {
    id,
    scope: "personal",
    name,
    is_default: false,
    setup_script: null,
    env_vars: [{ name: `${name.toUpperCase()}_URL`, value: "https://example.test" }],
    secrets: [],
    network: { mode: "full", package_managers: true, domains: [] },
    created_at: "",
    updated_at: "",
    updated_by: "",
  };
}

describe("Wave 97 zero-shift pre-paint focus, scroll, and cloudOptions sync", () => {
  test("EmojiMenu scrolls active option synchronously in useLayoutEffect during flushSync", () => {
    const matches: EmojiMatch[] = [
      { key: "rocket", code: "rocket", emoji: "🚀", matched: 2, matchedAt: 0 },
      { key: "robot", code: "robot", emoji: "🤖", matched: 2, matchedAt: 0 },
    ];
    const scrolled: string[] = [];
    const origScrollIntoView = dom.window.HTMLElement.prototype.scrollIntoView;
    dom.window.HTMLElement.prototype.scrollIntoView = function () {
      scrolled.push(this.id);
    };
    try {
      const root = mountRoot();
      act(() => {
        flushSync(() => {
          root.render(
            <EmojiMenu look="wide" back={2} matches={matches} active={0} onHover={() => {}} onPick={() => {}} />,
          );
        });
        expect(scrolled).toContain("acpmux-emoji-0");
      });

      scrolled.length = 0;
      act(() => {
        flushSync(() => {
          root.render(
            <EmojiMenu look="wide" back={2} matches={matches} active={1} onHover={() => {}} onPick={() => {}} />,
          );
        });
        expect(scrolled).toEqual(["acpmux-emoji-1"]);
      });
    } finally {
      dom.window.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
    }
  });

  test("AddProjectPanel focuses input pre-paint and defers focus until visible when mounted hidden", () => {
    setHidden(true);
    const root = mountRoot();
    let input: HTMLInputElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <AddProjectPanel onPick={() => {}} onClose={() => {}} />
          </UiProvider>,
        );
      });
      input = dom.window.document.querySelector("input");
      expect(input !== null).toBe(true);
      expect(dom.window.document.activeElement === input).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === input).toBe(true);
  });

  test("ProjectChooser focuses search input pre-paint when opened and replays focus on visible return", () => {
    const root = mountRoot();
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <ProjectChooser
              projects={[{ cwd: "/tmp/alpha", label: "alpha" }]}
              current="/tmp/alpha"
              icon={<span>F</span>}
              onPick={() => {}}
            />
          </UiProvider>,
        );
      });
    });

    // Simulate opening while the tab is hidden (WebKit drops focus on hidden tabs).
    setHidden(true);
    const trigger = dom.window.document.querySelector("button")!;
    let search: HTMLInputElement | null = null;
    act(() => {
      flushSync(() => {
        trigger.click();
      });
      search = dom.window.document.querySelector("input");
      expect(search !== null).toBe(true);
      // Simulate hidden tab dropping focus after Base UI's initialFocus attempt.
      search!.blur();
      expect(dom.window.document.activeElement === search).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === search).toBe(true);
  });

  test("SavedEnvironmentPanel focuses name field pre-paint and replays on visible return", () => {
    setHidden(true);
    const root = mountRoot();
    let input: HTMLInputElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <SavedEnvironmentPanel
              folders={[{ id: "/tmp/app", label: "app" }]}
              machines={[]}
              machineFolders={() => []}
              onSave={async () => {}}
              onClose={() => {}}
            />
          </UiProvider>,
        );
      });
      input = dom.window.document.querySelector("input");
      expect(input !== null).toBe(true);
      expect(dom.window.document.activeElement === input).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === input).toBe(true);
  });

  test("Inspector focuses first control pre-paint/on-visible and syncs swapped wire entries on frame 0", () => {
    setHidden(true);
    const wireA = makeWire([
      { id: 1, at: 1000, direction: "out", method: "alpha.method", payload: {} } as unknown as WireEntry,
    ]);
    const wireB = makeWire([
      { id: 2, at: 2000, direction: "out", method: "beta.method", payload: {} } as unknown as WireEntry,
    ]);
    const snapshot = { sessionId: "s1", connection: "ready" } as unknown as AcpmuxSnapshot;
    const root = mountRoot();
    let firstBtn: HTMLButtonElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <Inspector snapshot={snapshot} sessionEvents={() => []} onClose={() => {}} wire={wireA} />
          </UiProvider>,
        );
      });
      expect(dom.window.document.body.textContent).toContain("alpha.method");
      firstBtn = dom.window.document.querySelector("button");
      expect(firstBtn !== null).toBe(true);
      expect(dom.window.document.activeElement === firstBtn).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === firstBtn).toBe(true);

    // Swapping wire updates rendered rows synchronously without a 1-frame stale entry flash.
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <Inspector snapshot={snapshot} sessionEvents={() => []} onClose={() => {}} wire={wireB} />
          </UiProvider>,
        );
      });
      expect(dom.window.document.body.textContent).toContain("beta.method");
      expect(dom.window.document.body.textContent).not.toContain("alpha.method");
    });
  });

  test("SnapshotSection clears stale snapshots synchronously on frame 0 when team changes", async () => {
    let resolveTeamB: ((v: unknown) => void) | undefined;
    const load = (team?: string) => {
      if (team === "team-a") {
        return Promise.resolve([{ id: "snap-a", name: "Alpha Snapshot" }]);
      }
      return new Promise((resolve) => {
        resolveTeamB = resolve;
      });
    };
    const root = mountRoot();
    await act(async () => {
      root.render(
        <UiProvider container={rootEl()}>
          <Menu open onOpenChange={() => {}}>
            <MenuPopup>
              <SnapshotSection value={{}} onChange={() => {}} team="team-a" load={load} />
            </MenuPopup>
          </Menu>
        </UiProvider>,
      );
    });
    expect(dom.window.document.querySelector('[data-cloud-snapshot="snap-a"]') !== null).toBe(true);

    // Switching team must immediately drop team-a's snapshot before useEffect runs.
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <Menu open onOpenChange={() => {}}>
              <MenuPopup>
                <SnapshotSection value={{}} onChange={() => {}} team="team-b" load={load} />
              </MenuPopup>
            </Menu>
          </UiProvider>,
        );
      });
      expect(dom.window.document.querySelector('[data-cloud-snapshot="snap-a"]') === null).toBe(true);
    });

    await act(async () => {
      resolveTeamB?.([{ id: "snap-b", name: "Beta Snapshot" }]);
    });
    expect(dom.window.document.querySelector('[data-cloud-snapshot="snap-b"]') !== null).toBe(true);
  });

  test("EnvVarsSection reflects updated environments prop and clears stale folder vars synchronously on frame 0", async () => {
    const envA = makeEnv("env_a", "alpha-env");
    const envB = makeEnv("env_b", "beta-env");
    let resolveFolderB: ((v: unknown) => void) | undefined;
    const post = (method: string, params: Record<string, unknown>) => {
      if (method === "cloud.folderEnv.read" && params.cwd === "/repo/a") {
        return Promise.resolve({
          files: [".env"],
          variables: [{ name: "ALPHA_KEY", file: ".env", secret: false }],
        });
      }
      return new Promise((resolve) => {
        resolveFolderB = resolve;
      });
    };
    const root = mountRoot();
    await act(async () => {
      root.render(
        <UiProvider container={rootEl()}>
          <EnvVarsSection value={{}} onChange={() => {}} cwd="/repo/a" environments={[envA]} post={post} />
        </UiProvider>,
      );
    });
    expect(dom.window.document.body.textContent).toContain("ALPHA_KEY");
    expect(dom.window.document.body.textContent).toContain("alpha-env");

    // Switching cwd and environments prop must immediately update without a 1-frame stale flash.
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <EnvVarsSection value={{}} onChange={() => {}} cwd="/repo/b" environments={[envB]} post={post} />
          </UiProvider>,
        );
      });
      expect(dom.window.document.body.textContent).toContain("beta-env");
      expect(dom.window.document.body.textContent).not.toContain("alpha-env");
      expect(dom.window.document.body.textContent).not.toContain("ALPHA_KEY");
    });

    await act(async () => {
      resolveFolderB?.({
        files: [".env"],
        variables: [{ name: "BETA_KEY", file: ".env", secret: false }],
      });
    });
    expect(dom.window.document.body.textContent).toContain("BETA_KEY");
  });
});
