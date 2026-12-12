// The mic's source selection and hand-off (dictationSources.ts, DictationMic.tsx):
// only real sources (cmux and macOS Dictation) are offered, and picking a source from the mic
// right-click menu switches the setting AND starts dictation immediately.
import { afterEach, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import {
  composerSettingsSnapshot,
  readComposerSettings,
  registerDictationSourceHost,
  setComposerSettings,
  type DictationSource,
} from "./composerSettings";
import { DictationMic } from "./DictationMic";
import { deliverHandoffFailure, useDictation, type Dictation, type DictationField } from "./dictation";
import { dictationSourceName, handoffFailure } from "./dictationSources";
import { translate } from "./i18n";
import { NativeError } from "./nativeError";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  registerDictationSourceHost(undefined);
  setComposerSettings({ dictationSource: "cmux", showDictation: true });
});

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "MouseEvent",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    MouseEvent: dom.window.MouseEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

async function mount(call: (method: string) => Promise<unknown>): Promise<{ current: Dictation | null }> {
  const container = installDom();
  const out: { current: Dictation | null } = { current: null };
  function Probe() {
    const field = useRef<DictationField | null>(null);
    out.current = useDictation(field, call);
    return null;
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<Probe />);
  });
  return out;
}

test("with macOS Dictation picked, the mic asks the host to hand off, not to start cmux's dictation", async () => {
  setComposerSettings({ dictationSource: "macos" });
  const calls: string[] = [];
  const dictation = await mount(async (method) => calls.push(method));
  await act(async () => dictation.current!.toggle());
  expect(calls.filter((method) => method.startsWith("dictation.") && method !== "dictation.audio")).toEqual([
    "dictation.handoff",
  ]);
});

test("cmux's own source still toggles cmux's dictation", async () => {
  const calls: string[] = [];
  const dictation = await mount(async (method) => calls.push(method));
  await act(async () => dictation.current!.toggle());
  expect(calls).toContain("dictation.toggle");
  expect(calls).not.toContain("dictation.handoff");
});

test("start() starts dictation with the requested source immediately", async () => {
  const calls: string[] = [];
  const dictation = await mount(async (method) => calls.push(method));
  await act(async () => dictation.current!.start("macos"));
  await act(async () => dictation.current!.start("cmux"));
  expect(calls.filter((method) => method.startsWith("dictation.") && method !== "dictation.audio")).toEqual([
    "dictation.handoff",
    "dictation.start",
  ]);
});

test("right-clicking the mic offers only cmux and macOS Dictation, and clicking a source switches AND starts dictation", async () => {
  const container = installDom();
  const persisted: DictationSource[] = [];
  registerDictationSourceHost((source) => persisted.push(source));
  const calls: string[] = [];
  function MicProbe() {
    const field = useRef<DictationField | null>(null);
    const dictation = useDictation(field, async (method) => calls.push(method));
    return <DictationMic dictation={dictation} />;
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<MicProbe />);
  });

  const button = container.querySelector("button.acpmux-mic")!;
  await act(async () => {
    button.dispatchEvent(
      new dom!.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 10, clientY: 10 }),
    );
  });

  const items = Array.from(dom!.window.document.querySelectorAll('[role="menuitem"], [role="menuitemcheckbox"]'));
  expect(items.map((el) => el.textContent)).toEqual([
    "Dictate with cmux",
    `Dictate with ${translate("dictation.source.macos")}`,
    "Hide Dictation Button",
  ]);

  const macosItem = items[1] as HTMLElement;
  await act(async () => macosItem.click());
  expect(composerSettingsSnapshot().dictationSource).toBe("macos");
  expect(persisted).toEqual(["macos"]);
  expect(calls.filter((method) => method.startsWith("dictation.") && method !== "dictation.audio")).toEqual([
    "dictation.handoff",
  ]);

  // Re-open menu and click "Dictate with cmux": switches back AND starts cmux dictation.
  await act(async () => {
    button.dispatchEvent(
      new dom!.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 10, clientY: 10 }),
    );
  });
  const cmuxItem = Array.from(dom!.window.document.querySelectorAll('[role="menuitemcheckbox"]'))[0] as HTMLElement;
  await act(async () => cmuxItem.click());
  expect(composerSettingsSnapshot().dictationSource).toBe("cmux");
  expect(persisted).toEqual(["macos", "cmux"]);
  expect(calls.filter((method) => method.startsWith("dictation.") && method !== "dictation.audio")).toEqual([
    "dictation.handoff",
    "dictation.start",
  ]);
});

test("legacy third-party dictationSource values cleanly fall back to cmux", () => {
  for (const legacy of ["chatgpt", "claude", "gemini", "wisprFlow", "superwhisper", "unknown"]) {
    expect(readComposerSettings({ dictationSource: legacy }).dictationSource).toBe("cmux");
  }
  expect(readComposerSettings({ dictationSource: "macos" }).dictationSource).toBe("macos");
});

test("a refused hand-off shows the unavailable notice", async () => {
  setComposerSettings({ dictationSource: "macos" });
  const dictation = await mount(async (method) => {
    if (method === "dictation.handoff") throw new NativeError({ code: "dictation.person_only" });
    return undefined;
  });
  await act(async () => dictation.current!.toggle());
  expect(dictation.current!.notice?.state).toBe("failed");
  expect(dictation.current!.notice?.message).toBe(handoffFailure("dictation.person_only", "macos", translate));
  expect(dictation.current!.notice?.message).toBe(translate("dictation.unavailable"));
});

test("each source has a name", () => {
  expect(dictationSourceName("cmux", translate)).toBe("cmux");
  expect(dictationSourceName("macos", translate).length).toBeGreaterThan(0);
});

test("a hand-off the shortcut asked for and the host refused shows the same notice", async () => {
  setComposerSettings({ dictationSource: "macos" });
  const dictation = await mount(async () => undefined);
  await act(async () => deliverHandoffFailure({ code: "dictation.person_only" }));
  expect(dictation.current!.notice?.message).toBe(handoffFailure("dictation.person_only", "macos", translate));
});

// Audit 2026-11-12: a refused start printed the host's error message ("Request failed", a Swift
// description) on the notice. It says "Dictation is not available." and logs the rest.
test("a refused dictation start says it plainly, never the host's error text", async () => {
  const warn = console.warn;
  console.warn = () => undefined;
  try {
    const dictation = await mount(async (method) => {
      if (method === "dictation.toggle") throw new Error("AVAudioEngine error -10868");
    });
    await act(async () => dictation.current!.toggle());
    await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
    expect(dictation.current!.notice?.message).toBe(translate("dictation.unavailable"));
  } finally {
    console.warn = warn;
  }
});
