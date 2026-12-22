// l10n-allow-file: test fixtures.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { Window } from "happy-dom";
import type { AcpmuxRow } from "./model";
import { onboardingPrompt, onboardingPromptText } from "./onboardingPrompt";
import { startOnboardingReplay } from "./onboardingReplay";
import type { SeedSnapshotFields } from "./waitingSteersFixture";

let happyWindow: Window | undefined;
const GLOBAL_KEYS = [
  "window",
  "document",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const savedGlobals = new Map<string, unknown>();

let rafQueue: FrameRequestCallback[] = [];

beforeEach(() => {
  const globals = globalThis as Record<string, unknown>;
  savedGlobals.clear();
  for (const key of GLOBAL_KEYS) savedGlobals.set(key, globals[key]);
  happyWindow = new Window();
  globals.window = happyWindow;
  globals.document = happyWindow.document;
  globals.getComputedStyle = happyWindow.getComputedStyle.bind(happyWindow);
  rafQueue = [];
  globals.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    rafQueue.push(cb);
    return rafQueue.length;
  }) as typeof requestAnimationFrame;
  globals.cancelAnimationFrame = (() => undefined) as typeof cancelAnimationFrame;
});

afterEach(() => {
  startOnboardingReplay(() => undefined, "webapp-blank");
  happyWindow?.close();
  happyWindow = undefined;
  const globals = globalThis as Record<string, unknown>;
  for (const [key, value] of savedGlobals) {
    if (value === undefined) delete globals[key];
    else globals[key] = value;
  }
});

function flushRafs() {
  const pending = rafQueue.splice(0);
  for (const cb of pending) cb(0);
}

test("onboarding replay CSS never transforms or scales TanStack Virtual row articles", () => {
  startOnboardingReplay(() => undefined, "webapp-ready");
  const styleText = document.getElementById("cmux-onboarding-demo-style")?.textContent ?? "";

  expect(styleText).not.toContain("onbRowFadeUp");
  expect(styleText).not.toContain("#acpmux-row-thinking-live");
  expect(styleText).not.toContain(".acpmux-thinking");
  expect(styleText).not.toContain(".cv-worked");
  expect(styleText).not.toContain("#acpmux-row-onb-web-act");
  expect(styleText).toContain("#acpmux-row-onb-web-user .cv-user__bubble");
});

test("onboarding replay places transcript through TanStack instead of fighting scrollTop", () => {
  const scroller = document.createElement("div");
  scroller.className = "acpmux-scroll";
  Object.defineProperty(scroller, "scrollHeight", { value: 1200, configurable: true });
  let rawScrollWrites = 0;
  let scrollTopValue = 0;
  Object.defineProperty(scroller, "scrollTop", {
    get: () => scrollTopValue,
    set: (v: number) => {
      rawScrollWrites += 1;
      scrollTopValue = v;
    },
    configurable: true,
  });
  document.body.appendChild(scroller);

  const placements: (string | null)[] = [];
  const snapshots: { rows: AcpmuxRow[]; fields?: SeedSnapshotFields }[] = [];

  startOnboardingReplay(
    (rows, fields) => {
      snapshots.push({ rows, fields });
    },
    "webapp-ready",
    (rowId) => {
      placements.push(rowId);
      return true;
    },
  );
  flushRafs();

  expect(placements).toEqual([null]);
  expect(rawScrollWrites).toBe(0);
  expect(snapshots).toHaveLength(1);

  placements.length = 0;
  startOnboardingReplay(
    () => undefined,
    "webapp-splash",
    (rowId) => {
      placements.push(rowId);
      return true;
    },
  );
  flushRafs();
  expect(placements).toEqual(["onb-splash-user-1"]);
  expect(rawScrollWrites).toBe(0);
});

test("onboarding replay keeps unchanged row references and versions stable across turns", () => {
  const snapshots: { rows: AcpmuxRow[]; fields?: SeedSnapshotFields }[] = [];
  startOnboardingReplay(
    (rows, fields) => {
      snapshots.push({ rows, fields });
    },
    "webapp-cu-prepare",
    () => true,
  );
  flushRafs();

  const initialRows = snapshots[0]!.rows;
  const win = window as unknown as { __cmuxOnbComposerSend?: () => boolean };
  expect(win.__cmuxOnbComposerSend?.()).toBe(true);

  const afterSendRows = snapshots[1]!.rows;
  expect(afterSendRows.length).toBe(initialRows.length + 1);
  for (let i = 0; i < initialRows.length; i += 1) {
    expect(afterSendRows[i]).toBe(initialRows[i]);
    expect(afterSendRows[i]!.version).toBe(initialRows[i]!.version);
  }
});

function mountNewTabField() {
  const field = document.createElement("div");
  field.className = "nt-field acpmux-md-field";
  field.style.visibility = "visible";
  Object.defineProperties(field, { offsetWidth: { value: 330 }, offsetHeight: { value: 44 } });
  document.body.appendChild(field);
  return field;
}

test("tour lays out only the typed prefix and replaces the placeholder with the first letter", () => {
  const field = mountNewTabField();
  const editor = document.createElement("div");
  field.appendChild(editor);
  expect(onboardingPrompt.prepare()).toBe(true);
  const layer = field.querySelector<HTMLElement>(".cmux-onb-prompt")!;
  expect(layer.textContent).toBe("");
  expect(layer.hasAttribute("data-remaining")).toBe(false);
  expect(onboardingPrompt.start()).toBe(true);
  expect(layer.textContent).toBe("A");
  expect(layer.hasAttribute("data-remaining")).toBe(false);
  expect(onboardingPrompt.typedLength()).toBe(-1);
  rafQueue.shift()!(performance.now() + 5000);
  expect(layer.textContent).toBe(onboardingPromptText);
  expect(onboardingPrompt.typedLength()).toBe(onboardingPromptText.length);
  expect(field.style.minHeight).toBe("");
  startOnboardingReplay(() => undefined, "webapp");
  expect(layer.isConnected).toBe(false);
  expect(editor.isConnected).toBe(true);
});

test("tour waits for a visible New Tab and restages if its field was replaced during the pause", () => {
  const hidden = mountNewTabField();
  hidden.style.visibility = "hidden";
  expect(onboardingPrompt.prepare()).toBe(false);
  const first = mountNewTabField();
  expect(onboardingPrompt.prepare()).toBe(true);
  first.remove();
  const replacement = mountNewTabField();
  expect(onboardingPrompt.start()).toBe(true);
  expect(hidden.children).toHaveLength(0);
  expect(replacement.textContent).toBe("A");
  startOnboardingReplay(() => undefined, "webapp-blank");
  flushRafs();
  expect(replacement.children).toHaveLength(0);
});

test("the tour also types in the Classic New Tab field with design A enabled", () => {
  const field = mountNewTabField();
  field.classList.replace("nt-field", "acpmux-newtab-field");
  expect(onboardingPrompt.prepare()).toBe(true);
  expect(onboardingPrompt.start()).toBe(true);
  expect(field.textContent).toBe("A");
  rafQueue.shift()!(performance.now() + 5000);
  expect(onboardingPrompt.typedLength()).toBe(onboardingPromptText.length);
});
