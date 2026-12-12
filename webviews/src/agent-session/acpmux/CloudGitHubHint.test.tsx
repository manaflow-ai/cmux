import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { TipHost } from "../../ui/featureTips/store";
import type { GitHubStatus } from "./githubRepos";
import { CloudGitHubHint } from "./CloudGitHubHint";
import { CLOUD_GITHUB_HINT_ID, useCloudGitHubHint } from "./cloudGitHubHintModel";

const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
const globals = globalThis as Record<string, unknown>;
const savedGlobals = new Map<string, [boolean, unknown]>();
for (const [key, value] of Object.entries({
  window: dom.window,
  document: dom.window.document,
  HTMLElement: dom.window.HTMLElement,
  IS_REACT_ACT_ENVIRONMENT: true,
})) {
  savedGlobals.set(key, [key in globals, globals[key]]);
  globals[key] = value;
}
afterAll(() => {
  for (const [key, [existed, prev]] of savedGlobals) {
    if (existed) globals[key] = prev;
    else Reflect.deleteProperty(globals, key);
  }
  dom.window.close();
});

let root: Root | null = null;
let container: HTMLDivElement | null = null;

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  document.documentElement.removeAttribute("data-agent-motion");
});

function mount(element: React.ReactElement) {
  document.documentElement.setAttribute("data-agent-motion", "off");
  container = document.createElement("div");
  document.body.appendChild(container);
  root = createRoot(container);
  return act(async () => {
    root!.render(element);
  });
}

function makeTipHost(records: Record<string, string> | undefined = {}): {
  host: TipHost;
  writes: Array<{ id: string; state: "closed" | "used" }>;
  claims: string[];
} {
  const writes: Array<{ id: string; state: "closed" | "used" }> = [];
  const claims: string[] = [];
  const host: TipHost = {
    async read() {
      return { used: new Set<string>(), ...(records !== undefined ? { records } : { records: {} }) };
    },
    async claim(id) {
      claims.push(id);
      return true;
    },
    async write(id, state) {
      writes.push({ id, state });
    },
  };
  return { host, writes, claims };
}

describe("CloudGitHubHint", () => {
  test("renders inline strip recommending the cmux GitHub App and fires setup/close callbacks", async () => {
    let setupClicks = 0;
    let closeClicks = 0;
    await mount(<CloudGitHubHint onSetUp={() => (setupClicks += 1)} onClose={() => (closeClicks += 1)} />);

    const strip = container!.querySelector<HTMLElement>("[data-cloud-github-hint]")!;
    expect(strip).not.toBeNull();
    expect(strip.getAttribute("data-fit")).toBe("line");
    expect(strip.querySelector('[data-testid="cloud-github-hint-body"]')!.textContent).toContain(
      "cmux GitHub App is recommended",
    );
    expect(strip.querySelector('[data-testid="cloud-github-hint-short"]')!.textContent).toBe("GitHub App recommended");
    expect(strip.querySelector(".acpmux-cloud-hint-text")!.getAttribute("title")).toBe(
      "Set up GitHub for Cloud — installing the cmux GitHub App is recommended.",
    );

    const setupBtn = strip.querySelector<HTMLButtonElement>('[data-testid="cloud-github-hint-setup"]')!;
    const closeBtn = strip.querySelector<HTMLButtonElement>('[data-testid="cloud-github-hint-close"]')!;
    expect(setupBtn.textContent).toBe("Set up");

    await act(async () => setupBtn.click());
    expect(setupClicks).toBe(1);

    await act(async () => closeBtn.click());
    expect(closeClicks).toBe(1);
  });

  test("useCloudGitHubHint shows on Cloud select when GitHub is unset, opens Settings -> Cloud, and never claims global tip cooldown", async () => {
    const { host, writes, claims } = makeTipHost({});
    const hostCalls: Array<{ method: string; params: Record<string, unknown> }> = [];
    let controller!: ReturnType<typeof useCloudGitHubHint>;

    function Harness() {
      controller = useCloudGitHubHint({
        host,
        readStatus: async () => ({
          state: "not_connected",
          reposScope: null,
          githubAuthMode: "unset",
          useMyGitHubLogin: false,
        }),
        isKey: () => true,
        call: async (method, params) => {
          hostCalls.push({ method, params });
          return { ok: true };
        },
      });
      return controller.shown ? (
        <CloudGitHubHint onSetUp={controller.openSettings} onClose={controller.dismiss} />
      ) : null;
    }

    await mount(<Harness />);
    expect(container!.querySelector("[data-cloud-github-hint]")).toBeNull();

    await act(async () => {
      controller.onCloudSelected();
      await Promise.resolve();
      await Promise.resolve();
    });

    expect(container!.querySelector("[data-cloud-github-hint]")).not.toBeNull();
    expect(claims).toEqual([]);

    const setupBtn = container!.querySelector<HTMLButtonElement>('[data-testid="cloud-github-hint-setup"]')!;
    await act(async () => {
      setupBtn.click();
      await Promise.resolve();
    });

    expect(container!.querySelector("[data-cloud-github-hint]")).toBeNull();
    expect(writes).toEqual([{ id: CLOUD_GITHUB_HINT_ID, state: "used" }]);
    expect(hostCalls).toEqual([{ method: "action.run", params: { id: "openSettings", section: "cloud" } }]);
  });

  test("dismiss button folds away and persists closed so later Cloud selections do not show it again", async () => {
    const { host, writes } = makeTipHost({});
    let controller!: ReturnType<typeof useCloudGitHubHint>;

    function Harness() {
      controller = useCloudGitHubHint({
        host,
        readStatus: async () => ({ state: "not_connected", reposScope: null, githubAuthMode: "unset" }),
        isKey: () => true,
      });
      return controller.shown ? (
        <CloudGitHubHint onSetUp={controller.openSettings} onClose={controller.dismiss} />
      ) : null;
    }

    await mount(<Harness />);
    await act(async () => {
      controller.onCloudSelected();
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(container!.querySelector("[data-cloud-github-hint]")).not.toBeNull();

    const closeBtn = container!.querySelector<HTMLButtonElement>('[data-testid="cloud-github-hint-close"]')!;
    await act(async () => closeBtn.click());
    expect(container!.querySelector("[data-cloud-github-hint]")).toBeNull();
    expect(writes).toEqual([{ id: CLOUD_GITHUB_HINT_ID, state: "closed" }]);

    // Selecting Cloud again in this tab does not re-open it.
    await act(async () => {
      controller.onCloudSelected();
      await Promise.resolve();
    });
    expect(container!.querySelector("[data-cloud-github-hint]")).toBeNull();
  });

  test("stays hidden when GitHub App is already connected or hint was already dismissed", async () => {
    const connected: GitHubStatus = { state: "ready", reposScope: "selected" };
    const { host, writes } = makeTipHost({});
    let controller!: ReturnType<typeof useCloudGitHubHint>;

    function Harness({ status, tipHost }: { status: GitHubStatus; tipHost: TipHost }) {
      controller = useCloudGitHubHint({
        host: tipHost,
        readStatus: async () => status,
        isKey: () => true,
      });
      return controller.shown ? (
        <CloudGitHubHint onSetUp={controller.openSettings} onClose={controller.dismiss} />
      ) : null;
    }

    await mount(<Harness status={connected} tipHost={host} />);
    await act(async () => {
      controller.onCloudSelected();
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(container!.querySelector("[data-cloud-github-hint]")).toBeNull();
    expect(writes).toEqual([{ id: CLOUD_GITHUB_HINT_ID, state: "used" }]);

    const seen = makeTipHost({ [CLOUD_GITHUB_HINT_ID]: "closed" });
    await act(async () => {
      root!.render(
        <Harness status={{ state: "not_connected", reposScope: null, githubAuthMode: "unset" }} tipHost={seen.host} />,
      );
    });
    await act(async () => {
      controller.onCloudSelected();
      await Promise.resolve();
    });
    expect(container!.querySelector("[data-cloud-github-hint]")).toBeNull();
  });
});
