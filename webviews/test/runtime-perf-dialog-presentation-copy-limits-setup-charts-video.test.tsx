import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const PAGE_HIDDEN_ATTRIBUTE = "data-cmux-page-hidden";

const DOM_GLOBALS = [
  "window",
  "document",
  "navigator",
  "localStorage",
  "sessionStorage",
  "HTMLElement",
  "Element",
  "Node",
  "MutationObserver",
  "Event",
  "CustomEvent",
  "KeyboardEvent",
  "StorageEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

type DomEnv = {
  dom: JSDOM;
  win: JSDOM["window"];
  doc: Document;
  saved: Array<readonly [string, boolean, unknown]>;
};

function setupDom(): DomEnv {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.test/" });
  const win = dom.window;
  const scope = globalThis as Record<string, unknown>;
  const saved = DOM_GLOBALS.map((key) => [key, key in scope, scope[key]] as const);
  const assign = (key: string, value: unknown) => {
    Object.defineProperty(scope, key, { value, configurable: true, writable: true });
  };
  assign("window", win);
  assign("document", win.document);
  assign("navigator", win.navigator);
  assign("localStorage", win.localStorage);
  assign("sessionStorage", win.sessionStorage);
  assign("HTMLElement", win.HTMLElement);
  assign("Element", win.Element);
  assign("Node", win.Node);
  assign("MutationObserver", win.MutationObserver);
  assign("Event", win.Event);
  assign("CustomEvent", win.CustomEvent);
  assign("KeyboardEvent", win.KeyboardEvent);
  assign("StorageEvent", win.StorageEvent);
  assign("getComputedStyle", win.getComputedStyle.bind(win));
  assign("requestAnimationFrame", (cb: FrameRequestCallback) => {
    cb(0);
    return 1;
  });
  assign("cancelAnimationFrame", () => {});
  assign("IS_REACT_ACT_ENVIRONMENT", true);
  return { dom, win, doc: win.document, saved };
}

function setHidden(doc: Document, hidden: boolean) {
  if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
  else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
}

const flushMicrotasks = () => new Promise<void>((r) => queueMicrotask(r));

describe("Wave 5F safe parked-tab hibernation & hot-path spread/??= cuts", () => {
  test("Dialog hibernates capture chord-Escape keydown guard while hidden and re-attaches on reveal", async () => {
    const env = setupDom();
    try {
      const [{ act }, { createRoot }, { Dialog }] = await importWithDom(() =>
        Promise.all([import("react"), import("react-dom/client"), import("../src/ui/Dialog")]),
      );
      const host = env.doc.createElement("div");
      env.doc.body.appendChild(host);
      const root = createRoot(host);

      await act(async () => {
        root.render(
          <Dialog open onOpenChange={() => {}} label="Test" className="ui-glass">
            <div>body</div>
          </Dialog>,
        );
      });

      const dispatchChordEscape = () => {
        const ev = new env.win.KeyboardEvent("keydown", { key: "Escape", metaKey: true, cancelable: true });
        env.doc.dispatchEvent(ev);
        return ev.defaultPrevented;
      };

      expect(dispatchChordEscape()).toBe(true);

      setHidden(env.doc, true);
      await flushMicrotasks();
      expect(dispatchChordEscape()).toBe(false);

      setHidden(env.doc, false);
      await flushMicrotasks();
      expect(dispatchChordEscape()).toBe(true);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("home-channels/presentation hibernates storage listener while hidden and catches up on reveal", async () => {
    const env = setupDom();
    try {
      const [{ act }, { createRoot }, pres] = await importWithDom(() =>
        Promise.all([import("react"), import("react-dom/client"), import("../src/pages/home-channels/presentation")]),
      );
      pres.resetDetails();
      const host = env.doc.createElement("div");
      env.doc.body.appendChild(host);
      const root = createRoot(host);
      let latest = "";
      let renders = 0;

      function Probe() {
        latest = pres.useDetail("conv-1");
        renders += 1;
        return <span>{latest}</span>;
      }

      await act(async () => {
        root.render(<Probe />);
      });
      expect(latest).toBe("messages");

      setHidden(env.doc, true);
      await flushMicrotasks();
      const rendersHidden = renders;

      env.win.localStorage.setItem("cmux.home.detail", JSON.stringify({ "conv-1": "verbose" }));
      await act(async () => {
        env.win.dispatchEvent(new env.win.StorageEvent("storage", { key: "cmux.home.detail" }));
      });
      expect(renders).toBe(rendersHidden);

      setHidden(env.doc, false);
      await act(async () => {
        await flushMicrotasks();
      });
      expect(latest).toBe("verbose");
      expect(renders).toBeGreaterThan(rendersHidden);

      await act(async () => {
        root.unmount();
      });
      pres.resetDetails();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("artifacts/virtualCopy hibernates document copy listener while hidden and re-attaches on reveal", async () => {
    const env = setupDom();
    try {
      const virtualCopy = await importWithDom(() => import("../src/pages/artifacts/virtualCopy"));
      const blockRoot = env.doc.createElement("div");
      const line0 = env.doc.createElement("div");
      line0.dataset.line = "1";
      line0.dataset.index = "0";
      line0.textContent = "alpha";
      const line2 = env.doc.createElement("div");
      line2.dataset.line = "1";
      line2.dataset.index = "2";
      line2.textContent = "gamma";
      blockRoot.append(line0, line2);
      env.doc.body.appendChild(blockRoot);

      const stop = virtualCopy.registerVirtualCopy(env.doc, {
        getRoot: () => blockRoot,
        lineSelector: "[data-line]",
        lineCount: () => 3,
        mountedCount: () => 2,
        sliceText: () => "alpha\nbeta\ngamma",
      });

      const range = env.doc.createRange();
      range.setStart(line0.firstChild!, 0);
      range.setEnd(line2.firstChild!, 5);
      const sel = env.win.getSelection()!;
      sel.removeAllRanges();
      sel.addRange(range);

      const fireCopy = () => {
        const data = new Map<string, string>();
        const ev = new env.win.Event("copy", { cancelable: true }) as ClipboardEvent;
        Object.defineProperty(ev, "clipboardData", {
          value: { setData: (k: string, v: string) => data.set(k, v) },
        });
        env.doc.dispatchEvent(ev);
        return { prevented: ev.defaultPrevented, text: data.get("text/plain") };
      };

      setHidden(env.doc, true);
      await flushMicrotasks();
      expect(fireCopy()).toEqual({ prevented: false, text: undefined });

      setHidden(env.doc, false);
      await flushMicrotasks();
      expect(fireCopy()).toEqual({ prevented: true, text: "alpha\nbeta\ngamma" });

      stop();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("hot-path spread-free and ??=-free builders preserve exact output across 8 modules", async () => {
    const env = setupDom();
    try {
      const [cloudLimitMod, screenActionsMod, setupMod, hoverMod, chartMod, queuedMod, videoMod, senderMod] =
        await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/cloudLimit"),
            import("../src/agent-session/acpmux/newtab/screenActions"),
            import("../src/pages/setup-card/setupModel"),
            import("../src/agent-session/acpmux/conversation/messageGroupHoverModel"),
            import("../src/agent-session/acpmux/conversation/chartSpec"),
            import("../src/agent-session/acpmux/queuedImagesModel"),
            import("../src/agent-session/acpmux/composer/videoPrompt"),
            import("../src/agent-session/acpmux/senderIdentity"),
          ]),
        );

      const limit = cloudLimitMod.cloudLimit("cloud_inference_limit", {
        limit: {
          kind: "inference_zdr",
          plan: "next_plus",
          used: 50,
          limit: 100,
          unit: "usd",
          resets_at: 1_700_000_000_000,
          window_hours: 168,
          scope: "team",
          switch_to: "retained",
          retained_multiplier: 5,
          credits: { kind: "inference", balance: 20, can_buy: true },
        },
      });
      expect(limit).toMatchObject({
        kind: "inference_zdr",
        plan: "next_plus",
        upgradeTo: "next_pro",
        used: 50,
        limit: 100,
        windowHours: 168,
        scope: "team",
        switchTo: "retained",
        retainedMultiplier: 5,
        credits: { kind: "inference", balance: 20, canBuy: true },
      });

      const calls: Array<[string, Record<string, unknown> | undefined]> = [];
      const actions = screenActionsMod.newTabScreenActions({
        callNative: async (method, params) => {
          calls.push([method, params]);
          return {};
        },
        cwd: "/repo",
        leave: () => {},
        selectSession: () => {},
        showAllChats: () => {},
        runShell: () => {},
      });
      actions.onShell("ls");
      actions.onOpenInNewProfile?.("https://example.com", "Work");
      expect(calls[0]).toEqual([
        "tab.open",
        { kind: "terminal", text: "ls", run: true, inPlace: true, pick: true, cwd: "/repo" },
      ]);
      expect(calls[1]).toEqual([
        "tab.open",
        { kind: "browser", text: "https://example.com", newProfile: true, inPlace: true, profileName: "Work" },
      ]);

      const strings = {
        language: "en",
        t: (k: string) => k,
        format: (k: string, ...a: string[]) => `${k}:${a.join(",")}`,
      };
      const steps = setupMod.setupSteps(
        {
          agents: [
            { id: "claude", name: "Claude Code", state: "unverified" },
            { id: "codex", name: "Codex", state: "missing" },
          ],
          account: { signedIn: false, signInBackend: "cmux.com" },
          cli: "missing",
          classic: { workspaces: 2, app: "cmux", savedAt: 1000, resumes: true },
        },
        strings,
      );
      expect(steps[0]?.note).toBe("home.setup.classic.resumes");
      expect(steps[1]?.tertiary?.run).toEqual({ kind: "installAgent", id: "codex" });
      expect(steps[2]?.note).toBe("cmux.com");

      const hover = hoverMod.inboxHover([
        {
          from: ["alice"],
          fromSession: "s1",
          fromHarness: "claude",
          count: 2,
          preview: "hi",
          unverified: true,
        } as never,
      ]);
      expect(hover.messages[0]).toMatchObject({
        name: "alice",
        sessionId: "s1",
        harness: "claude",
        unverified: true,
        text: "hi",
      });

      const specJson = chartMod.chartSpec(
        JSON.stringify({
          type: "bar",
          title: "Sales",
          xTitle: "Month",
          yTitle: "USD",
          data: [{ month: "Jan", sales: 10, cost: 4 }],
          x: "month",
          y: ["sales", "cost"],
        }),
      );
      const spec = JSON.parse(specJson!);
      expect(spec.title).toBe("Sales");
      expect(spec.encoding.x.title).toBe("Month");
      expect(spec.encoding.y.title).toBe("USD");
      expect(spec.encoding.xOffset.field).toBe("series");

      const tiles = queuedMod.queuedTiles(
        [{ id: "f1", mimeType: "image/jpeg", name: "clip.mp4 frame at 0:01.0" }],
        [{ name: "clip.mp4", durationMs: 5000, frames: 2 }],
      );
      expect(tiles[0]).toMatchObject({ kind: "video", name: "clip.mp4", durationMs: 5000 });

      const note = videoMod.framesNote("clip.mp4", 5000, 1280, 720, [1000]);
      const video = videoMod.videoFromFrames(note, [{ name: "clip.mp4 frame at 0:01.0", data: "AA==", scene: true }]);
      expect(video?.frames[0]).toEqual({ atMs: 1000, data: "AA==", scene: true });
      const cleaned = videoMod.withoutVideoFrames({
        text: `hello\n${note}\nclip.mp4 frame at 0:01.0 (new scene)`,
        images: [{ id: "1", mimeType: "image/jpeg", name: "clip.mp4 frame at 0:01.0", data: "AA==" }],
      });
      expect(cleaned.text).toBe("hello");
      expect(cleaned.images).toEqual([]);

      const sender = senderMod.resolveSenderIdentity({ name: "box/alice", sessionId: "s1" }, {
        sessionId: "s1",
        harness: "claude",
        peer: "box",
        formerNames: ["old"],
      } as never);
      expect(sender).toEqual({
        name: "alice",
        known: true,
        sessionId: "s1",
        harness: "claude",
        formerNames: ["old"],
        host: "box",
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
