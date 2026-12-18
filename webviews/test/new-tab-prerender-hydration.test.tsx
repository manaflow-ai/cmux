// Verification for CMUX-2279: build-time prerendered minimal New Tab HTML, inline critical CSS,
// deferred pane.js + locale loader, instant-typing boot script, IME-safe zero-loss hydration
// handoff (including backward selection and queued Enter/Cmd+Enter/Alt+Enter), and light-mode CSS fallbacks.
import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { JSDOM } from "jsdom";
import { criticalNewTabCss, prerenderNewTabHtml } from "../scripts/agent-pane/prerenderNewTab.mjs";
import { splitStrings } from "../scripts/pages/split-strings.mjs";
import { initNewTabBoot } from "../src/agent-session/acpmux/newtab/boot";
import type { FolderTrust } from "../src/agent-session/acpmux/folderTrust";
import { keptTrustText } from "../src/agent-session/acpmux/useFolderTrustAsk";
import {
  activeNewTabBoot,
  dismissNewTabBoot,
  handOffNewTabBoot,
  markDocumentBecameChat,
  type BootHandoffTarget,
} from "../src/agent-session/acpmux/newtab/bootHandoff";

const ROOT = path.resolve(import.meta.dir, "../..");
const AGENT_PANE_OUT = path.join(ROOT, "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane");
const AGENT_PANE_INDEX = path.join(AGENT_PANE_OUT, "index.html");
const AGENT_PANE_BUILT = fs.existsSync(AGENT_PANE_INDEX);
if (!AGENT_PANE_BUILT && process.env.CI) {
  throw new Error(`new-tab-prerender-hydration: ${AGENT_PANE_INDEX} is not built`);
}
const EXPECTED_CSP = fs.readFileSync(path.join(import.meta.dir, "fixtures/agent-page-csp.txt"), "utf8").trim();
const SHARED_STYLES = fs.readFileSync(path.join(ROOT, "webviews/src/agent-session/shared/styles.css"), "utf8");

function makeBootDom(options: {
  context?: Record<string, unknown>;
  parked?: boolean;
  bridge?: "cmuxPage" | "agentSession" | "none";
  hasFocus?: boolean;
  /** The page's kept trust answers, as its storage holds them when the boot script runs. */
  keptTrust?: string;
}) {
  const html = `<!doctype html><html><head><style id="cmux-nt-critical">${criticalNewTabCss()}</style></head><body>${prerenderNewTabHtml()}<main id="root"></main></body></html>`;
  const dom = new JSDOM(html, { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  const doc = win.document;
  const posted: unknown[] = [];

  if (options.context !== undefined) win.__cmuxNewTabContext = options.context;
  if (options.keptTrust !== undefined) win.localStorage.setItem("cmux.agentPane.folderTrust.v1", options.keptTrust);
  if (options.parked) win.__cmuxPageParked = true;
  const rawWin = win as Record<string, unknown>;
  if (options.bridge === "cmuxPage") {
    rawWin.webkit = {
      messageHandlers: { cmuxPage: { postMessage: (msg: unknown) => posted.push(msg) } },
    };
  } else if (options.bridge === "agentSession") {
    rawWin.webkit = {
      messageHandlers: { agentSession: { postMessage: (msg: unknown) => posted.push(msg) } },
    };
  }
  doc.hasFocus = () => options.hasFocus !== false;

  const rafQueue: FrameRequestCallback[] = [];
  win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    rafQueue.push(cb);
    return rafQueue.length;
  }) as typeof win.requestAnimationFrame;
  win.cancelAnimationFrame = () => {};

  const flushRaf = () => {
    for (const cb of rafQueue.splice(0)) cb(16);
  };

  return { win, doc, posted, flushRaf };
}

describe("prerendered New Tab build output & CSP", () => {
  test("prerenderNewTab.mjs produces compact critical CSS with light-dark fallbacks and static boot markup", () => {
    const css = criticalNewTabCss();
    expect(css.length).toBeGreaterThan(800);
    expect(css.length).toBeLessThan(2300);
    expect(css).toContain("color-scheme:light dark");
    expect(css).toContain("light-dark(");
    expect(css).toContain("#nt-boot[hidden]{display:none!important}");
    expect(css).toContain(":where(#nt-boot>*){width:100%;min-width:0}");
    expect(css).toContain("html[data-nt-boot-active] #root{visibility:hidden;pointer-events:none}");

    const markup = prerenderNewTabHtml();
    expect(markup).toContain('<section id="nt-boot" class="nt-screen" data-minimal hidden>');
    expect(markup).toContain('<textarea id="nt-boot-input" class="nt-field"');
    expect(markup).toContain('<div class="nt-foot" aria-hidden="true"></div>');
    expect(markup).not.toContain("<script");
  });

  test("splitStrings --defer emits deferred script tags and async non-English loader without document.write", () => {
    const { files, tags } = splitStrings(
      { en: { hello: "Hello" }, de: { hello: "Hallo" } },
      { global: "__cmuxPaneStrings", dir: "locales", loaderFile: true, defer: true },
    );
    expect(tags).toContain('<script defer src="locales/en.js"></script>');
    expect(tags).toContain('<script defer src="locales/loader.js"></script>');
    expect(files["loader.js"]).not.toContain("document.write");
    expect(files["loader.js"]).toContain("__cmuxPaneStringsReady");
    expect(() =>
      splitStrings(
        { en: { hello: "Hello" } },
        { global: "__cmuxPaneStrings", dir: "locales", loaderFile: false, defer: true },
      ),
    ).toThrow(/defer requires loaderFile/);
  });

  test.skipIf(!AGENT_PANE_BUILT)(
    "built agent-pane/index.html keeps strict CSP, shared pane.css, deferred pane.js, and external nt-boot.js",
    () => {
      const html = fs.readFileSync(AGENT_PANE_INDEX, "utf8");
      const dom = new JSDOM(html);
      const doc = dom.window.document;

      const csp =
        doc.querySelector('meta[http-equiv="Content-Security-Policy"]')?.getAttribute("content")?.trim() ?? "";
      // Verify critical script/style directives match agent-page-csp.txt (zero inline <script>!).
      expect(EXPECTED_CSP).toContain("script-src 'self' 'wasm-unsafe-eval'");
      expect(csp).toContain("default-src 'none'");
      expect(csp).toContain("script-src 'self' 'wasm-unsafe-eval'");
      expect(csp).toContain("style-src 'self' 'unsafe-inline'");
      expect(csp).toContain("connect-src 'none'");
      expect(csp).not.toMatch(/script-src[^;]*unsafe-inline/);

      // Zero inline <script> anywhere in index.html.
      const scripts = Array.from(doc.querySelectorAll("script"));
      for (const script of scripts) {
        expect(script.getAttribute("src")).toBeTruthy();
        expect(script.textContent?.trim() ?? "").toBe("");
      }

      // Shared parsed stylesheet link remains intact so Blink shares it across pages.
      const paneStyles = doc.getElementById("cmux-pane-styles");
      expect(paneStyles?.tagName).toBe("LINK");
      expect(paneStyles?.getAttribute("rel")).toBe("stylesheet");
      expect(paneStyles?.getAttribute("href")).toMatch(/^pane\.css\?h=[a-f0-9]+$/);

      // Critical inline style and hidden static #nt-boot markup are present.
      expect(doc.getElementById("cmux-nt-critical")?.textContent).toContain("color-scheme:light dark");
      const bootSection = doc.getElementById("nt-boot");
      expect(bootSection?.hasAttribute("hidden")).toBe(true);
      expect(doc.getElementById("nt-boot-input")?.tagName).toBe("TEXTAREA");

      // Preload + deferred execution order: locales/en.js -> locales/loader.js -> pane.js.
      const preload = doc.querySelector('link[rel="preload"][as="script"]')?.getAttribute("href");
      expect(preload).toMatch(/^pane\.js\?h=[a-f0-9]+$/);
      const deferredSrcs = scripts.filter((s) => s.hasAttribute("defer")).map((s) => s.getAttribute("src"));
      expect(deferredSrcs.length).toBe(3);
      expect(deferredSrcs[0]).toBe("locales/en.js");
      expect(deferredSrcs[1]).toBe("locales/loader.js");
      expect(deferredSrcs[2]).toMatch(/^pane\.js\?h=[a-f0-9]+$/);

      // External nt-boot.js exists on disk and runs before #root / pane.js.
      const bootScript = scripts.find((s) => /^nt-boot\.js\?h=[a-f0-9]+$/.test(s.getAttribute("src") ?? ""));
      expect(bootScript).toBeTruthy();
      expect(fs.existsSync(path.join(AGENT_PANE_OUT, "nt-boot.js"))).toBe(true);
      expect(bootScript!.hasAttribute("defer")).toBe(false);
    },
  );

  test("shared/styles.css uses color-scheme + light-dark fallbacks without breaking dark cmux themes on light macOS", () => {
    expect(SHARED_STYLES).toContain("color-scheme: light dark;");
    expect(SHARED_STYLES).toContain("light-dark(");
    expect(SHARED_STYLES).toContain(':root[data-theme="light"]');
    expect(SHARED_STYLES).toContain(':root[data-theme="dark"]');
    expect(SHARED_STYLES).not.toContain("@media (prefers-color-scheme: light)");
    expect(SHARED_STYLES).not.toContain("--agent-text: var(--cmux-text, #ececec);");
  });
});

describe("nt-boot.js instant-typing activation & chat-tab isolation", () => {
  test("chat tabs leave #nt-boot hidden and post zero native messages", () => {
    const { win, doc, posted, flushRaf } = makeBootDom({ bridge: "cmuxPage" });
    const handle = initNewTabBoot(doc, win);
    flushRaf();
    expect(handle).toBeUndefined();
    expect(activeNewTabBoot(win)).toBeUndefined();
    expect(doc.getElementById("nt-boot")?.hidden).toBe(true);
    expect(doc.documentElement.dataset.ntBootActive).toBeUndefined();
    expect(posted).toEqual([]);
  });

  test("parked spares and non-minimal/history/app contexts leave #nt-boot hidden", () => {
    for (const opts of [
      { context: { template: "minimal" }, parked: true },
      { context: { template: "minimal", parked: true } },
      { context: { template: "classic" } },
      { context: { history: true } },
      { context: { app: { id: "demo" } } },
      { context: { focusesField: false } },
    ]) {
      const { win, doc, posted, flushRaf } = makeBootDom({ ...opts, bridge: "cmuxPage" });
      expect(initNewTabBoot(doc, win)).toBeUndefined();
      flushRaf();
      expect(doc.getElementById("nt-boot")?.hidden).toBe(true);
      expect(posted).toEqual([]);
    }
  });

  // Leo: "on loading agent chats, the center new tab page composer is there for a while until the transcript
  // properly loads. so you get an invisible text area there, and the focus is also there; the caret blinks in the center."
  // A document that became a chat and reloads still gets a New Tab context from the host's commit; its boot must
  // neither show nor take focus.
  test("a reloaded document that became a chat leaves #nt-boot hidden and unfocused", () => {
    const { win, doc, posted, flushRaf } = makeBootDom({
      context: { template: "minimal", inputToken: "tok-chat" },
      bridge: "cmuxPage",
    });
    win.sessionStorage.setItem("__cmuxBecameChat", "1");
    expect(initNewTabBoot(doc, win)).toBeUndefined();
    flushRaf();
    expect(doc.getElementById("nt-boot")?.hidden).toBe(true);
    expect(doc.documentElement.dataset.ntBootActive).toBeUndefined();
    expect(doc.activeElement).not.toBe(doc.getElementById("nt-boot-input"));
    expect(posted).toEqual([]);
  });

  test("cold minimal New Tab reveals #nt-boot, focuses input, and sends early inputReady + boot paint", () => {
    const { win, doc, posted, flushRaf } = makeBootDom({
      context: { template: "minimal", inputToken: "tok-42", placeholder: "Ask anything" },
      bridge: "cmuxPage",
      hasFocus: true,
    });
    const handle = initNewTabBoot(doc, win)!;
    expect(handle).toBeDefined();
    expect(doc.getElementById("nt-boot")?.hidden).toBe(false);
    expect(doc.documentElement.dataset.ntBootActive).toBe("1");
    expect(doc.activeElement).toBe(handle.input);
    expect(handle.input.placeholder).toBe("Ask anything");
    expect(handle.inputReadyToken).toBe("tok-42");

    flushRaf();
    expect(handle.bootPainted).toBe(true);
    expect(posted).toEqual([
      expect.objectContaining({ t: "call", op: "cmux.agent.newTab.inputReady", params: { token: "tok-42" } }),
      expect.objectContaining({ t: "call", op: "cmux.agent.pane.painted", params: { newTabDrawn: true, boot: true } }),
    ]);
  });

  // The boot frame's box stands where a page with no trust card has its composer. A page whose kept answer draws
  // the card puts its composer lower by the card's height: a box drawn first jumped by that much when the page came.
  test("a folder whose kept answer draws the trust card gets no box and no boot paint, and its field still takes the keys", () => {
    // As the page writes them: each under the spelling the chat asked with (acpmux answers for the resolved path).
    const keptTrust = keptTrustText(
      new Map<string, FolderTrust>([
        ["/tmp/asked", { cwd: "/private/tmp/asked", level: "unknown" }],
        ["/tmp/refused", { cwd: "/tmp/refused", level: "untrusted", decided: true }],
        [
          "/tmp/own",
          { cwd: "/tmp/own", level: "trusted", decided: false, harnesses: { claude: "trusted", codex: "unknown" } },
        ],
      ]),
    );
    for (const cwd of ["/tmp/asked", "/tmp/refused", "/tmp/own"]) {
      const { win, doc, posted, flushRaf } = makeBootDom({
        context: { template: "minimal", inputToken: "tok-7", cwd: "/tmp/trusted", start: { cwd } },
        bridge: "cmuxPage",
        hasFocus: true,
        keptTrust,
      });
      const handle = initNewTabBoot(doc, win)!;
      expect(handle).toBeDefined();
      const section = doc.getElementById("nt-boot")!;
      expect(section.hidden).toBe(false);
      expect(section.dataset.bare).toBe("1");
      expect(section.querySelector(".nt-above .acpmux-composer-strip")?.childElementCount).toBe(0);
      expect(doc.activeElement).toBe(handle.input);
      expect(handle.inputReadyToken).toBe("tok-7");

      flushRaf();
      expect(handle.bootPainted).toBe(false);
      expect(posted).toEqual([
        expect.objectContaining({ t: "call", op: "cmux.agent.newTab.inputReady", params: { token: "tok-7" } }),
      ]);

      handle.input.value = "ls";
      handle.input.dispatchEvent(new win.Event("input"));
      expect(handle.consume()).toMatchObject({ value: "ls", touched: true, focused: true });
    }
    expect(criticalNewTabCss()).toContain("#nt-boot[data-bare] .nt-box{opacity:0}");
  });

  test("a trusted folder, a folder with no kept answer, and a page with no start folder keep the box and the boot paint", () => {
    const keptTrust = keptTrustText(
      new Map<string, FolderTrust>([
        ["/tmp/trusted", { cwd: "/tmp/trusted", level: "trusted", decided: true }],
        ["/tmp/asked", { cwd: "/tmp/asked", level: "unknown" }],
      ]),
    );
    // The folder asked about is the one the page's new chat starts in (`start.cwd`), not the tab's own (`cwd`).
    for (const context of [
      { template: "minimal", start: { cwd: "/tmp/trusted" } },
      { template: "minimal", start: { cwd: "/tmp/never-read" } },
      { template: "minimal", cwd: "/tmp/asked", start: { chooseFolder: true } },
      { template: "minimal", cwd: "/tmp/asked" },
    ]) {
      const { win, doc, posted, flushRaf } = makeBootDom({ context, bridge: "cmuxPage", hasFocus: true, keptTrust });
      const handle = initNewTabBoot(doc, win)!;
      expect(doc.getElementById("nt-boot")!.dataset.bare).toBeUndefined();
      flushRaf();
      expect(handle.bootPainted).toBe(true);
      expect(posted).toEqual([
        expect.objectContaining({
          t: "call",
          op: "cmux.agent.pane.painted",
          params: { newTabDrawn: true, boot: true },
        }),
      ]);
    }
    // Kept answers that cannot be read ask for nothing: the frame is as it was.
    const { win, doc } = makeBootDom({
      context: { template: "minimal", start: { cwd: "/tmp/asked" } },
      bridge: "cmuxPage",
      keptTrust: "{not json",
    });
    initNewTabBoot(doc, win);
    expect(doc.getElementById("nt-boot")!.dataset.bare).toBeUndefined();
  });

  test("legacy agentSession bridge receives early inputReady + boot paint", () => {
    const { win, doc, posted, flushRaf } = makeBootDom({
      context: { inputToken: "legacy-tok" },
      bridge: "agentSession",
      hasFocus: true,
    });
    const handle = initNewTabBoot(doc, win)!;
    flushRaf();
    expect(handle.inputReadyToken).toBe("legacy-tok");
    expect(posted).toEqual([
      expect.objectContaining({ method: "newTab.inputReady", params: { token: "legacy-tok" } }),
      expect.objectContaining({ method: "pane.painted", params: { newTabDrawn: true, boot: true } }),
    ]);
  });
});

describe("atomic zero-loss hydration & IME-safe handoff", () => {
  function makeMockTarget() {
    const calls: Array<{
      value: string;
      start: number;
      end: number;
      direction: string | undefined;
    }> = [];
    let isFocused = false;
    const target: BootHandoffTarget = {
      writeText(value, start, end, direction) {
        calls.push({ value, start, end, direction });
      },
      focus() {
        isFocused = true;
      },
      setCaret() {},
      focused() {
        return isFocused;
      },
    };
    return {
      target,
      calls,
      get focused() {
        return isFocused;
      },
    };
  }

  test("preserves typed text, mid-string caret, and backward selection atomically on handoff", () => {
    const { win, doc } = makeBootDom({ context: { template: "minimal" } });
    const boot = initNewTabBoot(doc, win)!;
    boot.input.value = "hello world";
    boot.input.dispatchEvent(new win.Event("input"));
    boot.input.setSelectionRange(2, 7, "backward");

    const mock = makeMockTarget();
    const texts: string[] = [];
    let touched = 0;
    const submits: unknown[] = [];

    handOffNewTabBoot(
      mock.target,
      {
        onText: (v) => texts.push(v),
        onTouch: () => {
          touched += 1;
        },
        onSubmit: (p, v) => submits.push({ ...p, value: v }),
      },
      win,
    );

    expect(doc.getElementById("nt-boot")).toBeNull();
    expect(doc.documentElement.dataset.ntBootActive).toBeUndefined();
    expect(activeNewTabBoot(win)).toBeUndefined();
    expect(mock.calls[0]).toEqual({ value: "hello world", start: 2, end: 7, direction: "backward" });
    expect(mock.calls[mock.calls.length - 1]).toEqual({
      value: "hello world",
      start: 2,
      end: 7,
      direction: "backward",
    });
    expect(texts).toEqual(["hello world"]);
    expect(touched).toBe(1);
    expect(mock.focused).toBe(true);
    expect(submits).toEqual([]);
  });

  test("defers swap during IME composition until compositionend + microtask with zero dropped text", async () => {
    const { win, doc } = makeBootDom({ context: { template: "minimal" } });
    const boot = initNewTabBoot(doc, win)!;

    boot.input.dispatchEvent(new win.Event("compositionstart"));
    boot.input.value = "nihon";
    boot.input.dispatchEvent(new win.Event("compositionupdate"));
    expect(boot.composing).toBe(true);

    const mock = makeMockTarget();
    const texts: string[] = [];
    let touched = 0;

    handOffNewTabBoot(
      mock.target,
      {
        onText: (v) => texts.push(v),
        onTouch: () => {
          touched += 1;
        },
        onSubmit: () => {},
      },
      win,
    );

    // Must NOT unmount or steal focus mid-composition!
    expect(doc.getElementById("nt-boot")).not.toBeNull();
    expect(doc.documentElement.dataset.ntBootActive).toBe("1");
    expect(mock.calls).toEqual([]);
    expect(texts).toEqual([]);

    // Pressing Enter while composing (keyCode 229 / composing) must NOT queue submit.
    const imeEnter = new win.KeyboardEvent("keydown", { key: "Enter", cancelable: true });
    boot.input.dispatchEvent(imeEnter);
    expect(imeEnter.defaultPrevented).toBe(false);
    expect(boot.pendingSubmit).toBeNull();

    // IME commits composed text.
    boot.input.value = "日本";
    boot.input.setSelectionRange(2, 2);
    boot.input.dispatchEvent(new win.Event("compositionend"));

    await Promise.resolve();

    expect(doc.getElementById("nt-boot")).toBeNull();
    expect(doc.documentElement.dataset.ntBootActive).toBeUndefined();
    expect(mock.calls[0]).toEqual({ value: "日本", start: 2, end: 2, direction: "none" });
    expect(texts).toEqual(["日本"]);
    expect(touched).toBe(1);
  });

  test("queues Enter, Cmd+Enter, and Alt+Enter before hydration without inserting newline, and submits after swap", () => {
    for (const combo of [
      { init: {}, expected: { cmd: false, alt: false } },
      { init: { metaKey: true }, expected: { cmd: true, alt: false } },
      { init: { altKey: true }, expected: { cmd: false, alt: true } },
    ]) {
      const { win, doc } = makeBootDom({ context: { template: "minimal" } });
      const boot = initNewTabBoot(doc, win)!;
      boot.input.value = "ship it";
      boot.input.dispatchEvent(new win.Event("input"));

      // Shift+Enter must NOT queue submit.
      const shiftEnter = new win.KeyboardEvent("keydown", { key: "Enter", shiftKey: true, cancelable: true });
      boot.input.dispatchEvent(shiftEnter);
      expect(shiftEnter.defaultPrevented).toBe(false);
      expect(boot.pendingSubmit).toBeNull();

      const enter = new win.KeyboardEvent("keydown", { key: "Enter", cancelable: true, ...combo.init });
      boot.input.dispatchEvent(enter);
      expect(enter.defaultPrevented).toBe(true);
      expect(boot.pendingSubmit).toEqual(combo.expected);

      const mock = makeMockTarget();
      const submits: Array<{ cmd: boolean; alt: boolean; value: string }> = [];
      handOffNewTabBoot(
        mock.target,
        {
          onText: () => {},
          onTouch: () => {},
          onSubmit: (pending, value) => submits.push({ ...pending, value }),
        },
        win,
      );
      expect(submits).toEqual([{ ...combo.expected, value: "ship it" }]);
    }
  });

  test("all shipped and retired minimal templates activate #nt-boot while untouched ctx.location never marks user-edited", () => {
    for (const template of ["minimal", "cards", "default", "composer", "threads", "console", "terminal"]) {
      const { win, doc } = makeBootDom({ context: { template } });
      const boot = initNewTabBoot(doc, win);
      expect(boot).toBeDefined();
      boot?.consume();
    }

    // Untouched `ctx.location` (`Cmd+L`) must preserve selection via `setSelection` without calling
    // `writeText`, `onText`, or `onTouch`.
    const { win, doc } = makeBootDom({ context: { template: "minimal", location: "https://example.com" } });
    const boot = initNewTabBoot(doc, win)!;
    expect(boot.input.value).toBe("https://example.com");
    expect(boot.readState().touched).toBe(false);

    const selections: Array<{ start: number; end: number; direction: string | undefined }> = [];
    const writes: unknown[] = [];
    const texts: string[] = [];
    let touched = 0;
    let focusCount = 0;
    let swapPlan: { willFocus: boolean; willWrite: boolean } | undefined;

    handOffNewTabBoot(
      {
        writeText: (...args) => writes.push(args),
        setSelection: (start, end, direction) => selections.push({ start, end, direction }),
        focus: () => {
          focusCount += 1;
        },
        setCaret: () => {},
        focused: () => focusCount > 0,
      },
      {
        onBeforeSwap: (_state, plan) => {
          swapPlan = plan;
        },
        onText: (value) => texts.push(value),
        onTouch: () => {
          touched += 1;
        },
        onSubmit: () => {},
      },
      win,
    );

    expect(swapPlan).toEqual({ willFocus: true, willWrite: false });
    expect(writes).toEqual([]);
    expect(texts).toEqual([]);
    expect(touched).toBe(0);
    expect(focusCount).toBe(1);
    expect(selections).toEqual([{ start: 0, end: "https://example.com".length, direction: "none" }]);
  });

  test("dismissNewTabBoot removes #nt-boot and markDocumentBecameChat sets __cmuxBecameChat", () => {
    const { win, doc } = makeBootDom({ context: { template: "minimal" } });
    initNewTabBoot(doc, win);
    expect(doc.getElementById("nt-boot")?.hidden).toBe(false);
    dismissNewTabBoot(doc, win);
    expect(doc.getElementById("nt-boot")).toBeNull();
    expect(doc.documentElement.dataset.ntBootActive).toBeUndefined();

    markDocumentBecameChat(win);
    expect(win.sessionStorage.getItem("__cmuxBecameChat")).toBe("1");
    expect(win.sessionStorage.getItem("__cmuxInitNT")).toBeNull();
  });
});

describe("themed, already-known prerendered New Tab boot (no unthemed blank composer flash)", () => {
  test("criticalNewTabCss never clobbers pane.css .nt-box with high-specificity unthemed light-dark(#fafafa,#1f1f1f)", () => {
    const css = criticalNewTabCss();
    // Must not use high-specificity `#nt-boot .nt-box` with hardcoded unthemed `#fafafa`/`#1f1f1f` background.
    expect(css).not.toContain("#nt-boot .nt-box{");
    expect(css).toContain(":where(#nt-boot .nt-box)");
    // Fallback surface derives from WebTheme document-start tokens (`--cmux-surface-solid`, `--cmux-text`).
    expect(css).toContain("--cmux-surface-solid");
    expect(css).toContain("data-cmux-see-through");

    const composerStates = fs.readFileSync(
      path.resolve(import.meta.dir, "../src/agent-session/acpmux/composerStates.css"),
      "utf8",
    );
    expect(composerStates).toContain("#nt-boot");
  });

  test("boot ignores a retired harness catalog and falls back to the cached label", () => {
    const { win, doc } = makeBootDom({ context: { template: "minimal", lastAgent: "claude" } });
    win.localStorage.setItem(
      "cmux.acpmux.harnessCatalog.v1",
      JSON.stringify({ catalog: [{ id: "claude", name: "Retired label", models: [] }], at: Date.now() }),
    );
    win.localStorage.setItem(
      "cmux.acpmux.newTabBootChrome.v1",
      JSON.stringify({ harnessLabels: { claude: "Claude Code" } }),
    );

    initNewTabBoot(doc, win);
    const foot = doc.querySelector("#nt-boot .nt-foot");
    expect(foot?.textContent).toContain("Claude Code");
    expect(foot?.textContent).not.toContain("Retired label");
  });

  test("initNewTabBoot synchronously populates placeholder, folder/machine chips, + button, model chip, and send button from known context", () => {
    const { win, doc } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        home: "/Users/dev",
        host: "dev-mac",
        start: { cwd: "/Users/dev/Projects/cmux" },
        lastAgent: "claude",
        lastPicks: {
          global: { harness: "claude", model: "claude-opus-4-6" },
          folders: [],
        },
      },
    });
    win.localStorage.setItem(
      "cmux.acpmux.harnessCatalog.v2",
      JSON.stringify({
        catalog: [
          {
            id: "claude",
            name: "Claude Code",
            family: "claude",
            models: [{ id: "claude-opus-4-6", name: "Claude Opus 4.6", shortName: "Opus 4.6" }],
          },
        ],
        at: Date.now(),
      }),
    );

    win.localStorage.setItem(
      "cmux.acpmux.startModes.v1",
      JSON.stringify({ "claude\u0000/Users/dev/Projects/cmux": { modeId: "default", name: "Ask permissions" } }),
    );
    win.localStorage.setItem("cmux.acpmux.lastChips", JSON.stringify({ claude: { effort: "High" } }));

    const handle = initNewTabBoot(doc, win);
    expect(handle).toBeDefined();

    const input = doc.getElementById("nt-boot-input") as HTMLTextAreaElement;
    expect(input.placeholder.length).toBeGreaterThan(0);

    const strip = doc.querySelector("#nt-boot .nt-above .acpmux-composer-strip");
    expect(strip?.textContent).toContain("cmux");
    expect(strip?.textContent).toContain("dev-mac");

    const foot = doc.querySelector("#nt-boot .nt-foot");
    expect(foot?.textContent).toContain("Manual");
    expect(foot?.textContent).not.toContain("Ask permissions");
    expect(foot?.textContent).toContain("Opus 4.6");
    expect(foot?.textContent).toContain("High");

    const plus = doc.querySelector("#nt-boot [data-nt-boot-plus]");
    expect(plus).not.toBeNull();

    const sendBtn = doc.querySelector("#nt-boot [data-nt-boot-send]") as HTMLButtonElement | null;
    expect(sendBtn).not.toBeNull();
    expect(sendBtn!.classList.contains("acpmux-send-ready")).toBe(false);

    // Typing activates the send button and clicking it queues a pendingSubmit.
    input.value = "hello world";
    input.dispatchEvent(new win.Event("input", { bubbles: true }));
    expect(sendBtn!.classList.contains("acpmux-send-ready")).toBe(true);
    sendBtn!.click();
    expect(handle!.pendingSubmit).toEqual({ cmd: false, alt: false });
  });

  test("initNewTabBoot renders Cloud machine label and cloud:<harness> effort when ctx.startAs.place is cloud", () => {
    const { win, doc } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        host: "dev-mac",
        start: { noProject: true },
        startAs: { harness: "claude", model: "claude-opus-4-6", place: "cloud" },
      },
    });
    win.localStorage.setItem(
      "cmux.acpmux.harnessCatalog.v2",
      JSON.stringify({
        catalog: [
          {
            id: "claude",
            name: "Claude Code",
            family: "claude",
            models: [{ id: "claude-opus-4-6", name: "Claude Opus 4.6", shortName: "Opus 4.6" }],
          },
        ],
        at: Date.now(),
      }),
    );
    win.localStorage.setItem(
      "cmux.acpmux.lastChips",
      JSON.stringify({ claude: { effort: "Medium" }, "cloud:claude": { effort: "Max" } }),
    );
    win.localStorage.setItem(
      "cmux.acpmux.startModes.v1",
      JSON.stringify({ "claude\u0000": { modeId: "default", name: "Ask permissions" } }),
    );

    const handle = initNewTabBoot(doc, win);
    expect(handle).toBeDefined();

    const strip = doc.querySelector("#nt-boot .nt-above .acpmux-composer-strip");
    expect(strip?.textContent).toContain("No folder");
    expect(strip?.textContent).toContain("Cloud");
    expect(strip?.textContent).not.toContain("dev-mac");

    const foot = doc.querySelector("#nt-boot .nt-foot");
    expect(foot?.textContent).toContain("Opus 4.6");
    expect(foot?.textContent).toContain("Max");
    expect(foot?.textContent).not.toContain("Medium");
    expect(foot?.textContent).not.toContain("Ask permissions");
  });
});

describe("synchronous frame-0 permissions & reasoning effort hydration (zero layout shift)", () => {
  test("Codex boot normalizes raw Agent (full access) to Full access with shield-alert + chevron and hydrates High from catalog.start.effort even with empty lastChips", () => {
    const { win, doc } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        home: "/Users/dev",
        host: "dev-mac",
        start: { cwd: "/Users/dev/Projects" },
        lastAgent: "codex",
        lastPicks: {
          global: { harness: "codex", model: "gpt-6.3-astra" },
          folders: [],
        },
      },
    });
    win.localStorage.setItem(
      "cmux.acpmux.harnessCatalog.v2",
      JSON.stringify({
        catalog: [
          {
            id: "codex",
            name: "Codex",
            family: "codex",
            reportsModes: true,
            start: { model: "gpt-6.3-astra", effort: "high" },
            models: [
              {
                id: "gpt-6.3-astra",
                name: "GPT-6.3-Astra",
                shortName: "GPT-6.3-Astra",
                defaultEffort: "medium",
                efforts: ["low", "medium", "high"],
              },
            ],
          },
        ],
        at: Date.now(),
      }),
    );
    // Raw daemon startModes entry carries "Agent (full access)", while ComposerPickers normalizes it to "Full access".
    win.localStorage.setItem(
      "cmux.acpmux.startModes.v1",
      JSON.stringify({
        "codex\u0000/Users/dev/Projects": { modeId: "agent-full-access", name: "Agent (full access)" },
      }),
    );
    // Deliberately omit cmux.acpmux.lastChips (the exact condition from the recorded New Tab boot).

    const t0 = performance.now();
    const handle = initNewTabBoot(doc, win);
    const elapsedMs = performance.now() - t0;
    expect(handle).toBeDefined();
    expect(elapsedMs).toBeLessThan(25);

    const accessTrigger = doc.querySelector("#nt-boot .acpmux-access-trigger");
    expect(accessTrigger?.textContent).toBe("Full access");
    expect(accessTrigger?.textContent).not.toContain("Agent (full access)");
    const icons = accessTrigger?.querySelectorAll(":scope > svg.acpmux-icon");
    expect(icons?.length).toBe(2);
    expect(icons?.[0]?.getAttribute("data-mode-icon")).toBe("shield-alert");
    expect(icons?.[0]?.getAttribute("data-shield")).toBe("alert");
    expect(icons?.[0]?.querySelector("circle")).not.toBeNull();

    const modelDetail = doc.querySelector("#nt-boot .acpmux-model .acpmux-model-detail");
    expect(modelDetail?.textContent).toBe("High");
  });

  test("cold New Tab with empty localStorage hydrates permission mode and reasoning effort synchronously from Swift startDefaults and newChatModes", () => {
    const { win, doc } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        home: "/Users/dev",
        start: { cwd: "/Users/dev/Projects" },
        lastAgent: "codex",
        lastPicks: {
          global: { harness: "codex", model: "gpt-6.3-astra" },
          folders: [],
        },
        startDefaults: {
          permissionMode: "ask",
          efforts: { codex: "xhigh" },
        },
      },
    });

    const handle = initNewTabBoot(doc, win);
    expect(handle).toBeDefined();

    const accessTrigger = doc.querySelector("#nt-boot .acpmux-access-trigger");
    expect(accessTrigger?.textContent).toBe("Ask for approval");
    expect(accessTrigger?.querySelector('svg[data-mode-icon="hand"]')).not.toBeNull();

    const modelDetail = doc.querySelector("#nt-boot .acpmux-model .acpmux-model-detail");
    expect(modelDetail?.textContent).toBe("Extra High");
  });

  test("allowsFullAccess=false blocks remembered full-access newChatMode and falls back to asking mode on frame 0", () => {
    const { win, doc } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        home: "/Users/dev",
        start: { cwd: "/Users/dev/Projects" },
        lastAgent: "claude",
        lastPicks: {
          global: { harness: "claude", model: "claude-opus-4-6" },
          folders: [],
          newChatModes: { local: { claude: "bypassPermissions" } },
        },
        startDefaults: {
          permissionMode: "fullAccess",
          allowsFullAccess: false,
          efforts: { claude: "high" },
        },
      },
    });

    initNewTabBoot(doc, win);

    const accessTrigger = doc.querySelector("#nt-boot .acpmux-access-trigger");
    expect(accessTrigger?.textContent).toBe("Manual");
    expect(accessTrigger?.querySelector('svg[data-shield="check"]')).not.toBeNull();
    expect(doc.querySelector("#nt-boot .acpmux-model .acpmux-model-detail")?.textContent).toBe("High");
  });

  test("newChatMode.v1 overrides startModes.v1, borrowed startModes.v1 covers new folders, and modeless harnesses omit the access chip", () => {
    const { win, doc } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        home: "/Users/dev",
        start: { cwd: "/Users/dev/Projects/brand-new-repo" },
        lastAgent: "codex",
        lastPicks: { global: { harness: "codex", model: "gpt-6.3-astra" }, folders: [] },
      },
    });
    win.localStorage.setItem(
      "cmux.acpmux.startModes.v1",
      JSON.stringify({
        "codex\u0000/Users/dev/Projects/old-repo": { modeId: "agent-full-access", name: "Agent (full access)" },
      }),
    );
    win.localStorage.setItem("cmux.acpmux.newChatMode.v1", JSON.stringify({ local: { codex: "auto-review" } }));
    initNewTabBoot(doc, win);
    expect(doc.querySelector("#nt-boot .acpmux-access-trigger")?.textContent).toBe("Approve for me");
    expect(doc.querySelector('#nt-boot svg[data-mode-icon="terminal-shield"]')).not.toBeNull();

    // Borrowed startModes entry when no newChatMode is set:
    const { win: winBorrowed, doc: docBorrowed } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        home: "/Users/dev",
        start: { cwd: "/Users/dev/Projects/another-repo" },
        lastAgent: "codex",
        lastPicks: { global: { harness: "codex", model: "gpt-6.3-astra" }, folders: [] },
      },
    });
    winBorrowed.localStorage.setItem(
      "cmux.acpmux.startModes.v1",
      JSON.stringify({
        "codex\u0000/Users/dev/Projects/old-repo": { modeId: "agent-full-access", name: "Agent (full access)" },
      }),
    );
    initNewTabBoot(docBorrowed, winBorrowed);
    expect(docBorrowed.querySelector("#nt-boot .acpmux-access-trigger")?.textContent).toBe("Full access");

    // Modeless harness (e.g. Pi) renders no access chip at all:
    const { win: winModeless, doc: docModeless } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        home: "/Users/dev",
        start: { cwd: "/Users/dev/Projects" },
        lastAgent: "pi",
        lastPicks: { global: { harness: "pi", model: "pi-model" }, folders: [] },
      },
    });
    winModeless.localStorage.setItem(
      "cmux.acpmux.harnessCatalog.v2",
      JSON.stringify({
        catalog: [{ id: "pi", name: "Pi", modeless: true, models: [{ id: "pi-model", name: "Pi Model" }] }],
        at: Date.now(),
      }),
    );
    initNewTabBoot(docModeless, winModeless);
    expect(docModeless.querySelector("#nt-boot .acpmux-access-trigger")).toBeNull();
  });

  test("split startAs.effort and catalog.start.newTab.effort and model.defaultEffort hydrate synchronously on frame 0", () => {
    const { win: winSplit, doc: docSplit } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        startAs: { harness: "claude", model: "claude-opus-4-6", effort: "max" },
      },
    });
    initNewTabBoot(docSplit, winSplit);
    expect(docSplit.querySelector("#nt-boot .acpmux-model .acpmux-model-detail")?.textContent).toBe("Max");

    const { win: winTabStart, doc: docTabStart } = makeBootDom({
      bridge: "cmuxPage",
      context: {
        template: "minimal",
        lastAgent: "codex",
        lastPicks: { global: { harness: "codex", model: "gpt-6.3-astra" }, folders: [] },
      },
    });
    winTabStart.localStorage.setItem(
      "cmux.acpmux.harnessCatalog.v2",
      JSON.stringify({
        catalog: [
          {
            id: "codex",
            name: "Codex",
            family: "codex",
            start: {
              model: "gpt-5.4",
              effort: "medium",
              newTab: { model: "gpt-6.3-astra", effort: "high" },
            },
            models: [
              { id: "gpt-6.3-astra", name: "GPT-6.3-Astra", defaultEffort: "low", efforts: ["low", "medium", "high"] },
            ],
          },
        ],
        at: Date.now(),
      }),
    );
    initNewTabBoot(docTabStart, winTabStart);
    expect(docTabStart.querySelector("#nt-boot .acpmux-model .acpmux-model-detail")?.textContent).toBe("High");
  });
});
