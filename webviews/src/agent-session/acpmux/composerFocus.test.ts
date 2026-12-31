import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import React from "react";
import {
  ACTIVATION_SETTLE_MS,
  shouldBlurComposerOnPress,
  useComposerKeyboard,
  routesToComposer,
  tabsToComposer,
} from "./composerFocus";
import { settleReact } from "../../../test/support/domTeardown";
import { CARET_STILL_CLASS, caretStill } from "./idleCaret";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function fixture() {
  dom = new JSDOM(
    '<!doctype html><html><body><main class="transcript"><div class="acpmux-composer-box"><div contenteditable="true"><span>draft</span></div></div><button class="transcript-action">Open</button></main></body></html>',
  );
  const document = dom.window.document;
  return {
    composer: document.querySelector(".acpmux-composer-box")!,
    editor: document.querySelector("[contenteditable]")!,
    outside: document.querySelector(".transcript")!,
    button: document.querySelector(".transcript-action")!,
  };
}

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  const requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  const cancelAnimationFrame = (handle: number) => clearTimeout(handle);
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "requestAnimationFrame",
    "cancelAnimationFrame",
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
    requestAnimationFrame,
    cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

function ComposerFocusHarness() {
  useComposerKeyboard(() => true);
  return React.createElement(
    "main",
    null,
    React.createElement(
      "div",
      { className: "acpmux-composer-box" },
      React.createElement("div", { contentEditable: true, tabIndex: 0 }),
    ),
    React.createElement("div", { className: "transcript" }, "reply"),
  );
}

describe("composer click-away focus", () => {
  test("a transcript press blurs a focused composer", () => {
    const { editor, outside } = fixture();
    expect(shouldBlurComposerOnPress(outside, editor)).toBe(true);
  });

  test("a press inside the composer keeps its editor focus", () => {
    const { composer, editor } = fixture();
    expect(shouldBlurComposerOnPress(composer, editor)).toBe(false);
    expect(shouldBlurComposerOnPress(editor.firstChild, editor)).toBe(false);
  });

  test("a chip in the composer's strip or quiet row keeps its editor focus", () => {
    const { editor } = fixture();
    const document = editor.ownerDocument;
    for (const row of ["acpmux-composer-strip", "acpmux-composer-foot"]) {
      const chip = document.createElement("button");
      const host = document.createElement("div");
      host.className = row;
      host.append(chip);
      document.querySelector("main")!.append(host);
      expect({ row, blurs: shouldBlurComposerOnPress(chip, editor) }).toEqual({ row, blurs: false });
    }
  });

  test("a row of a composer menu drawn out of the box (the + menu) keeps its editor focus", () => {
    const { editor } = fixture();
    const document = editor.ownerDocument;
    const layer = document.createElement("div");
    layer.className = "ui-positioner";
    const popup = document.createElement("div");
    popup.className = "ui-popup acpmux-menu acpmux-composer-plus";
    const row = document.createElement("div");
    row.className = "ui-menu-item";
    popup.append(row);
    layer.append(popup);
    document.body.append(layer);
    expect(shouldBlurComposerOnPress(row, editor)).toBe(false);
  });

  test("a control outside the composer also releases focus", () => {
    const { button, editor } = fixture();
    expect(shouldBlurComposerOnPress(button, editor)).toBe(true);
  });

  test("a non-composer focus does not trigger a second blur", () => {
    const { button } = fixture();
    expect(shouldBlurComposerOnPress(button, button)).toBe(false);
  });

  test("the capture listener blurs the editor when a transcript row is pressed", async () => {
    const container = installDom();
    await act(async () => {
      root = createRoot(container);
      root.render(React.createElement(ComposerFocusHarness));
    });
    const editor = container.querySelector<HTMLElement>("[contenteditable]")!;
    const transcript = container.querySelector<HTMLElement>(".transcript")!;
    editor.focus();
    expect(dom!.window.document.activeElement).toBe(editor);
    await act(async () => {
      transcript.dispatchEvent(new dom!.window.Event("pointerdown", { bubbles: true }));
    });
    expect(dom!.window.document.activeElement).not.toBe(editor);
  });

  test("window focus loss also releases the composer editor", async () => {
    const container = installDom();
    await act(async () => {
      root = createRoot(container);
      root.render(React.createElement(ComposerFocusHarness));
    });
    const editor = container.querySelector<HTMLElement>("[contenteditable]")!;
    editor.focus();
    await act(async () => {
      dom!.window.dispatchEvent(new dom!.window.Event("blur"));
    });
    expect(dom!.window.document.activeElement).not.toBe(editor);
  });

  // https://github.com/manaflow-ai/cmux/issues/38193: a header tool clicked before the person left
  // the workspace kept the page's focus, so on every return the browser handed focus back to it and
  // its focus ring drew around the pane's top-right tools. Leaving the pane releases it, and the
  // return lands the keyboard in the composer.
  function HeaderToolHarness() {
    useComposerKeyboard(() => {
      document.querySelector<HTMLElement>(".acpmux-composer-box [contenteditable]")?.focus();
      return true;
    });
    return React.createElement(
      "main",
      null,
      React.createElement(
        "div",
        { className: "acpmux-header-tools" },
        React.createElement("button", { className: "acpmux-header-tool", id: "tool" }, "list"),
        React.createElement(
          "button",
          { className: "acpmux-header-tool", id: "open-tool", "aria-expanded": "true" },
          "menu",
        ),
      ),
      React.createElement("input", { id: "field" }),
      React.createElement("button", { id: "content-button" }, "all chats"),
      React.createElement(
        "div",
        { role: "menu" },
        React.createElement("button", { id: "menu-row", role: "menuitem" }, "row"),
      ),
      React.createElement(
        "div",
        { className: "acpmux-composer-box" },
        React.createElement("div", { contentEditable: true, tabIndex: 0 }),
      ),
    );
  }

  test("leaving the pane releases a focused header tool, and the return lands in the composer", async () => {
    const container = installDom();
    await act(async () => {
      root = createRoot(container);
      root.render(React.createElement(HeaderToolHarness));
    });
    const document = dom!.window.document;
    const tool = document.getElementById("tool")!;
    tool.focus();
    expect(document.activeElement).toBe(tool);
    await act(async () => {
      dom!.window.dispatchEvent(new dom!.window.Event("blur"));
    });
    expect(document.activeElement).not.toBe(tool);
    await act(async () => {
      dom!.window.dispatchEvent(new dom!.window.Event("focus"));
      // fixed-wait: the activation claim fires after its settle (120 ms), the behavior under test.
      await new Promise((resolve) => setTimeout(resolve, ACTIVATION_SETTLE_MS + 30));
    });
    expect(document.activeElement).toBe(container.querySelector("[contenteditable]"));
  });

  const keptNames: Record<string, string> = {
    field: "a field",
    "open-tool": "a tool whose popup is open",
    "content-button": "a button in the page's content",
  };
  for (const id of Object.keys(keptNames))
    test(`leaving the pane keeps focus on ${keptNames[id]}`, async () => {
      const container = installDom();
      await act(async () => {
        root = createRoot(container);
        root.render(React.createElement(HeaderToolHarness));
      });
      const document = dom!.window.document;
      const kept = document.getElementById(id)!;
      kept.focus();
      await act(async () => {
        dom!.window.dispatchEvent(new dom!.window.Event("blur"));
      });
      expect(document.activeElement).toBe(kept);
    });

  // A menu the pane left open closes after the window's blur and focuses its trigger again while
  // the page lacks the keyboard; the trigger lets go, or it rings on the return.
  test("a header tool that takes focus while the pane is away lets go of it", async () => {
    const container = installDom();
    await act(async () => {
      root = createRoot(container);
      root.render(React.createElement(HeaderToolHarness));
    });
    const document = dom!.window.document;
    const row = document.getElementById("menu-row")!;
    row.focus();
    await act(async () => {
      dom!.window.dispatchEvent(new dom!.window.Event("blur"));
    });
    expect(document.activeElement).toBe(row);
    document.hasFocus = () => false;
    const tool = document.getElementById("tool")!;
    await act(async () => {
      tool.focus();
    });
    expect(document.activeElement).not.toBe(tool);
  });

  // Two chats side by side (agent-pane.subagent-split-pair): each pane's activation claim fired
  // after the other pane had taken the keyboard, took it back, and the other's did the same, every
  // 120 ms for as long as both were open.
  test("an activation claim is dropped when the pane loses the keyboard before it settles", async () => {
    const container = installDom();
    let claims = 0;
    function Counting() {
      useComposerKeyboard(() => {
        claims += 1;
        return true;
      });
      return React.createElement("div", { className: "acpmux-composer-box" });
    }
    await act(async () => {
      root = createRoot(container);
      root.render(React.createElement(Counting));
    });
    // fixed-wait: proving a dropped claim never fires means outwaiting its settle (120 ms); no event marks its absence.
    const settle = () => new Promise((resolve) => setTimeout(resolve, ACTIVATION_SETTLE_MS + 30));
    // Past the first-paint claim, so only the activations below count.
    // fixed-wait: the first-paint claim has no event of its own to wait for.
    await act(settle);
    claims = 0;
    await act(async () => {
      dom!.window.dispatchEvent(new dom!.window.Event("focus"));
      dom!.window.dispatchEvent(new dom!.window.Event("blur"));
      // fixed-wait: a dropped claim never fires; only outwaiting its settle shows that.
      await settle();
    });
    expect(claims).toBe(0);
    // Activation that holds still claims an idle keyboard.
    await act(async () => {
      dom!.window.dispatchEvent(new dom!.window.Event("focus"));
      // fixed-wait: the claim fires after its settle (120 ms), the behavior under test.
      await settle();
    });
    expect(claims).toBe(1);
  });
});

function LocationStripHarness() {
  useComposerKeyboard(() => {
    document.querySelector<HTMLElement>(".acpmux-composer-box [contenteditable]")?.focus();
    return true;
  });
  return React.createElement(
    "main",
    null,
    React.createElement(
      "div",
      { className: "acpmux-composer-strip" },
      React.createElement("button", { className: "folder" }, "folder"),
      React.createElement("button", { className: "machine" }, "machine"),
    ),
    React.createElement(
      "div",
      { className: "acpmux-composer-box" },
      React.createElement("div", { contentEditable: true, tabIndex: 0 }),
    ),
  );
}

// Leo 2026-10-20: "clicking tab, it first goes through the two machines or like the folders and then
// the machines, and then it somehow lands into focus into the composer".
describe("Tab with nothing focused", () => {
  const press = (init: KeyboardEventInit) => {
    const event = new dom!.window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init });
    dom!.window.document.body.dispatchEvent(event);
    return event;
  };

  test("Tab goes to the prompt, not the location strip's chips above it", async () => {
    const container = installDom();
    await act(async () => {
      root = createRoot(container);
      root.render(React.createElement(LocationStripHarness));
    });
    (dom!.window.document.activeElement as HTMLElement | null)?.blur();
    expect(dom!.window.document.activeElement).toBe(dom!.window.document.body);
    const event = press({ key: "Tab" });
    expect(event.defaultPrevented).toBe(true);
    expect(dom!.window.document.activeElement).toBe(container.querySelector("[contenteditable]"));
  });

  test("Shift-Tab and Tab from a focused chip keep the browser's order", async () => {
    const container = installDom();
    await act(async () => {
      root = createRoot(container);
      root.render(React.createElement(LocationStripHarness));
    });
    (dom!.window.document.activeElement as HTMLElement | null)?.blur();
    expect(press({ key: "Tab", shiftKey: true }).defaultPrevented).toBe(false);
    const chip = container.querySelector<HTMLElement>(".folder")!;
    chip.focus();
    const event = new dom!.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true });
    chip.dispatchEvent(event);
    expect(event.defaultPrevented).toBe(false);
    expect(dom!.window.document.activeElement).toBe(chip);
  });
});

/// Resolves once `html` takes the still-caret class: the caret's own timer decides when, so the
/// test waits for that change, not for a fixed time.
function goesStill(html: HTMLElement): Promise<void> {
  if (html.classList.contains(CARET_STILL_CLASS)) return Promise.resolve();
  return new Promise((resolve) => {
    const seen = new window.MutationObserver(() => {
      if (!html.classList.contains(CARET_STILL_CLASS)) return;
      seen.disconnect();
      resolve();
    });
    seen.observe(html, { attributes: true, attributeFilter: ["class"] });
  });
}

describe("an idle composer's caret", () => {
  /// A blinking caret on a shown, idle pane kept the GPU process waking 62.8 times a second
  /// (idleCaret.ts). After a quiet spell the caret stops blinking; a key starts it again.
  test("stops blinking when nobody types and blinks again at the next key", async () => {
    const was = caretStill.ms;
    caretStill.ms = 40;
    try {
      const host = installDom();
      root = createRoot(host);
      await act(async () => root!.render(React.createElement(ComposerFocusHarness)));
      const html = document.documentElement;
      expect(html.classList.contains(CARET_STILL_CLASS)).toBe(false);
      await act(async () => goesStill(html));
      expect(html.classList.contains(CARET_STILL_CLASS)).toBe(true);
      document.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Shift" }));
      expect(html.classList.contains(CARET_STILL_CLASS)).toBe(false);
      await act(async () => goesStill(html));
      expect(html.classList.contains(CARET_STILL_CLASS)).toBe(true);
      await act(async () => root!.unmount());
      root = undefined;
      expect(html.classList.contains(CARET_STILL_CLASS)).toBe(false);
    } finally {
      caretStill.ms = was;
    }
  });
});

describe("composerFocus IME keyCode 229 and alertdialog guards", () => {
  test("ignores WebKit IME keyCode 229 in routesToComposer and tabsToComposer, and respects alertdialog", () => {
    const host = installDom();
    const base = {
      key: "a",
      metaKey: false,
      ctrlKey: false,
      altKey: false,
      isComposing: false,
      defaultPrevented: false,
    };
    expect(routesToComposer({ ...base, keyCode: 229 }, null)).toBe(false);
    expect(routesToComposer(base, null)).toBe(true);

    const alertDialog = document.createElement("div");
    alertDialog.setAttribute("role", "alertdialog");
    const inside = document.createElement("span");
    alertDialog.append(inside);
    host.append(alertDialog);
    expect(routesToComposer(base, inside)).toBe(false);

    const tabBase = { ...base, key: "Tab", shiftKey: false };
    expect(tabsToComposer({ ...tabBase, keyCode: 229 }, document)).toBe(false);
    expect(tabsToComposer(tabBase, document)).toBe(true);
  });
});
