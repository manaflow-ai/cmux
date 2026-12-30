// A queued prompt's row shows ChatGPT's and Codex's actions, in their order (Leo, 2026-10-21: "I
// thought we had a trash can"): Steer (its text beside its glyph), a trash can that deletes it, and
// a ⋯ menu with Edit message and Turn off queueing. Steer sends the prompt now through
// `_acpmux/queue_edit` steer (a stop for an agent that cannot steer); Delete withdraws it. Steer is a click only: no key sends it.
import { afterEach, expect, test } from "bun:test";
import { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ComposerQueue, type ComposerQueueHandle } from "./ComposerQueue";
import { PendingSteer } from "./conversation/PendingSteer";
import { publishSentNow, sentNowState } from "./conversation/pendingSteerModel";
import { shownText } from "./composerQueueModel";
import { queuedRowsState } from "./queuedRowsState";
import type { QueueEdit } from "./model";
import { queueingOn, setQueueing } from "./queueing";
import { settleReact } from "../../../test/support/domTeardown";
import { actTurn, until } from "../../../test/support/until";

const initialSends = sentNowState;
let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  // The ⋯ menu (ui/Menu, Base UI) places its popup on the next frame.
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
    "getComputedStyle",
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
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame,
    cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  root = undefined;
  publishSentNow(initialSends);
  await new Promise((resolve) => setTimeout(resolve, 0));
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  setQueueing(true);
});

const t = (key: string) => key;
const queue = [
  { id: "p-1", prompt: "first" },
  { id: "p-2", prompt: "second" },
];

async function render(
  onChange: (id: string, edit: QueueEdit) => Promise<boolean>,
  onRemove: (id: string) => Promise<boolean>,
  entries: Parameters<typeof ComposerQueue>[0]["queue"] = queue,
) {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(<ComposerQueue queue={entries} chat="c" t={t} onChange={onChange} onRemove={onRemove} />);
  });
  return container;
}

function actions(container: HTMLElement, id: string) {
  const row = container.querySelector(`[data-prompt-id="${id}"]`)!;
  return [...row.querySelectorAll<HTMLButtonElement>(".acpmux-queued-action")];
}

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

/// Moves the pointer onto `element`, waits out ui/Tooltip's open delay on the real clock, and reads the
/// tooltip's label and wrapping explanation (undefined when none opened).
async function tooltipOn(element: HTMLElement): Promise<{ label: string | null; detail: string | null } | undefined> {
  const view = dom!.window;
  await act(async () => {
    for (const type of ["pointerover", "pointerenter", "pointermove"])
      element.dispatchEvent(new view.PointerEvent(type, { bubbles: true, pointerType: "mouse" }));
    for (const type of ["mouseover", "mouseenter", "mousemove"])
      element.dispatchEvent(new view.MouseEvent(type, { bubbles: true }));
    // timeout: a test's wait for the tooltip; past it the test's own assertion fails.
    const deadline = Date.now() + 5000;
    while (!view.document.querySelector('[role="tooltip"]') && Date.now() < deadline)
      await new Promise((resolve) => setTimeout(resolve, 0));
  });
  const tip = view.document.querySelector('[role="tooltip"]');
  // The shared glass hover card keeps its label and explanation separate.
  if (tip) expect(tip.className).toContain("ui-tooltip ui-glass");
  return tip
    ? {
        label: tip.querySelector(".ui-tooltip-text")?.textContent ?? null,
        detail: tip.querySelector(".ui-tooltip-detail")?.textContent ?? null,
      }
    : undefined;
}

/** A menu item's label, without the key it names (Edit message's ↩). */
const itemLabel = (item: Element) =>
  [...item.childNodes]
    .filter((node) => !(node instanceof dom!.window.Element && node.classList.contains("ui-menu-shortcut")))
    .map((node) => node.textContent)
    .join("")
    .trim();

/** Opens a row's right-click menu, as a right-click on its text lands; resolves with its items' labels. */
async function openMenu(container: HTMLElement, id: string) {
  const target = container.querySelector<HTMLElement>(`[data-prompt-id="${id}"] .acpmux-queued-menu`)!;
  await act(async () => {
    target.dispatchEvent(
      new dom!.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 60 }),
    );
  });
  await settle();
  return [...dom!.window.document.querySelectorAll<HTMLElement>('[role="menuitem"]')].map(itemLabel);
}

function menuItem(label: string) {
  return [...dom!.window.document.querySelectorAll<HTMLElement>('[role="menuitem"]')].find(
    (item) => itemLabel(item) === label,
  )!;
}

/** A row's right-click menu: the ⋯ menu's items (side chat, queueing) sit after Edit message. */
const MENU_P1 = (queueing: string) => [
  "composer.queueSteer",
  "composer.queueEditMessage",
  queueing,
  "composer.queueMoveUp",
  "composer.queueMoveDown",
  "composer.queueDelete",
];
const MENU_P2_SIDE = [
  "composer.queueSteer",
  "composer.queueEditMessage",
  "composer.queueSideChat",
  "composer.queueingOff",
  "composer.queueMoveUp",
  "composer.queueMoveDown",
  "composer.queueDelete",
];

/** Return on a row edits it in place, as the right-click menu's Edit message does. */
async function startEdit(container: HTMLElement, id: string) {
  const row = container.querySelector<HTMLElement>(`[data-prompt-id="${id}"]`)!;
  row.focus();
  await act(async () => {
    row.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  });
}

test("every queued row shows Steer and Delete, in that order, each named, and no ⋯ menu", async () => {
  const container = await render(
    async () => true,
    async () => true,
  );
  for (const entry of queue) {
    const buttons = actions(container, entry.id);
    expect(buttons.map((b) => b.dataset.action ?? b.dataset.menu)).toEqual(["steer", "delete"]);
    expect(buttons.map((b) => b.getAttribute("aria-label"))).toEqual(["composer.queueSteer", "composer.queueDelete"]);
    // Steer is a text button: its word shows beside its glyph. Delete is the trash can.
    expect(buttons[0]!.textContent?.trim()).toBe("composer.queueSteer");
    expect(buttons[1]!.querySelector("svg")?.dataset.icon).toBe("action.delete");
    expect(buttons[1]!.title).toBe("composer.queueDelete");
  }
});

test("Steer sends the prompt now through the queue's steer path; Delete withdraws it", async () => {
  const edits: [string, QueueEdit][] = [];
  const removed: string[] = [];
  const container = await render(
    async (id, edit) => {
      edits.push([id, edit]);
      return true;
    },
    async (id) => {
      removed.push(id);
      return true;
    },
  );
  const [steer] = actions(container, "p-2");
  await act(async () => steer!.click());
  const [, remove] = actions(container, "p-1");
  await act(async () => remove!.click());
  // `steer`: acpmux stops a turn its agent cannot steer, so a Steer never only waits for the turn to
  // end (Lucas, 2026-11-28: Antigravity ran it 85 s later). An agent that steers takes the steer.
  expect(edits).toEqual([["p-2", { op: "steer" }]]);
  expect(removed).toEqual(["p-1"]);
  expect(container.querySelector('[data-prompt-id="p-1"]')).toBeNull();
});

test("Steer falls back to send_now when acpmux refuses the steer op (an older acpmux)", async () => {
  const edits: QueueEdit[] = [];
  const container = await render(
    async (_id, edit) => {
      edits.push(edit);
      if (edit.op === "steer") throw Object.assign(new Error("op must be ..."), { code: "rpc.invalid_params" });
      return true;
    },
    async () => true,
  );
  const [steer] = actions(container, "p-2");
  await act(async () => steer!.click());
  await settle();
  expect(edits).toEqual([{ op: "steer" }, { op: "send_now" }]);
});

test("a Steer whose answer was lost is not sent again as send_now", async () => {
  const edits: QueueEdit[] = [];
  const container = await render(
    async (_id, edit) => {
      edits.push(edit);
      throw Object.assign(new Error("timed out"), { code: "native.timed_out" });
    },
    async () => true,
  );
  const [steer] = actions(container, "p-2");
  await act(async () => steer!.click());
  await settle();
  expect(edits).toEqual([{ op: "steer" }]);
});

test("a successful Steer hides its action before the next queue snapshot", async () => {
  let resolve: ((ok: boolean) => void) | undefined;
  const container = await render(
    () => new Promise<boolean>((done) => (resolve = done)),
    async () => true,
  );
  expect(actions(container, "p-2").map((button) => button.dataset.action ?? button.dataset.menu)).toEqual([
    "steer",
    "delete",
  ]);
  await act(async () => {
    actions(container, "p-2")[0]!.click();
  });
  expect(actions(container, "p-2").map((button) => button.dataset.action ?? button.dataset.menu)).toEqual([
    "steer",
    "delete",
  ]);
  await act(async () => {
    resolve!(true);
    await Promise.resolve();
  });
  expect(actions(container, "p-2").map((button) => button.dataset.action ?? button.dataset.menu)).toEqual(["delete"]);
});

test("the right-click menu holds Edit message and Turn off queueing; Edit message opens the text in its row", async () => {
  const container = await render(
    async () => true,
    async () => true,
  );
  expect(await openMenu(container, "p-1")).toEqual(MENU_P1("composer.queueingOff"));
  await act(async () => menuItem("composer.queueEditMessage").click());
  await settle();
  const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea');
  expect(field?.value).toBe("first");
});

test("Turn off queueing turns queueing off, and the menu then offers to turn it back on", async () => {
  const container = await render(
    async () => true,
    async () => true,
  );
  expect(queueingOn()).toBe(true);
  await openMenu(container, "p-1");
  await act(async () => menuItem("composer.queueingOff").click());
  await settle();
  expect(queueingOn()).toBe(false);
  expect(await openMenu(container, "p-1")).toEqual(MENU_P1("composer.queueingOn"));
});

test("where the chat opens side chats, the right-click menu's Open in side chat asks the prompt there and withdraws it", async () => {
  const container = installDom();
  const asked: [string, string][] = [];
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={queue}
        chat="c"
        t={t}
        onChange={async () => true}
        onRemove={async () => true}
        onSideChat={async (id, prompt) => {
          asked.push([id, prompt]);
          return true;
        }}
      />,
    );
  });
  expect(await openMenu(container, "p-2")).toEqual(MENU_P2_SIDE);
  await act(async () => menuItem("composer.queueSideChat").click());
  await settle();
  expect(asked).toEqual([["p-2", "second"]]);
  expect(container.querySelector('[data-prompt-id="p-2"]')).toBeNull();
});

// The app's right-click menu is a native one (ui/nativeMenu.ts): it keeps the actions it opened
// with. Open in side chat asks the row as it is at the pick, so an edit made meanwhile goes too.
test("Open in side chat picked from a native menu after the prompt changed asks its new text", async () => {
  const { installNativeMenu } = await import("../../ui/nativeMenu");
  const container = installDom();
  const asked: [string, string][] = [];
  let answer: (reply: unknown) => void = () => {};
  installNativeMenu(() => new Promise((resolve) => (answer = resolve)));
  const draw = (rows: typeof queue) =>
    root!.render(
      <ComposerQueue
        queue={rows}
        chat="c"
        t={t}
        onChange={async () => true}
        onRemove={async () => true}
        onSideChat={async (id, prompt) => {
          asked.push([id, prompt]);
          return true;
        }}
      />,
    );
  try {
    await act(async () => {
      root = createRoot(container);
      draw(queue);
    });
    await openMenu(container, "p-2");
    await act(async () => draw([queue[0]!, { ...queue[1]!, prompt: "second, edited" }]));
    await act(async () => answer({ picked: "side-chat" }));
    await settle();
    expect(asked).toEqual([["p-2", "second, edited"]]);
  } finally {
    installNativeMenu(null);
  }
});

// With no ⋯ button, the right-click menu is the only home of Open in side chat and Turn off
// queueing: a row reached by the arrows opens it from the keyboard too.
test("Shift-F10 on a focused row opens its menu", async () => {
  const container = await render(
    async () => true,
    async () => true,
  );
  const row = container.querySelector<HTMLElement>('[data-prompt-id="p-1"]')!;
  row.focus();
  await act(async () => {
    row.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "F10", shiftKey: true, bubbles: true }));
  });
  await settle();
  expect([...dom!.window.document.querySelectorAll<HTMLElement>('[role="menuitem"]')].map(itemLabel)).toEqual(
    MENU_P1("composer.queueingOff"),
  );
});

test("⌘↩ on a row, held or not, sends nothing and keeps focus on it", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = await render(
    async (id, edit) => {
      edits.push([id, edit]);
      return true;
    },
    async () => true,
  );
  const row = container.querySelector<HTMLElement>('[data-prompt-id="p-1"]')!;
  row.focus();
  const press = (repeat: boolean) =>
    row.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, repeat, bubbles: true }));
  await act(async () => {
    press(false);
    press(true);
    press(true);
  });
  expect(edits).toEqual([]);
  expect(dom!.window.document.activeElement).toBe(row);
});

// A queued prompt keeps and shows its images (Leo, 2026-10-21: "do queued messages have pics?"):
// small thumbnails under its text, each opening the image viewer; while it is edited, each has a
// remove control, and saving keeps only the images left.
const SHOT_A = "a".repeat(64);
const SHOT_B = "b".repeat(64);
const pictured = [
  {
    id: "p-1",
    prompt: "why does this overlap?",
    images: [
      { id: SHOT_A, mimeType: "image/png", name: "sidebar.png", src: "data:image/png;base64,QQ==" },
      { id: SHOT_B, mimeType: "image/png", name: "toolbar.png", src: "data:image/png;base64,Qg==" },
    ],
  },
];

async function renderPictured(onChange: (id: string, edit: QueueEdit) => Promise<boolean>, opened: string[][]) {
  const container = installDom();
  const { ImageViewerContext } = await import("./conversation/imageViewerContext");
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ImageViewerContext.Provider value={(src, alt) => opened.push([src, alt])}>
        <ComposerQueue queue={pictured} chat="c" t={t} onChange={onChange} onRemove={async () => true} />
      </ImageViewerContext.Provider>,
    );
  });
  return container;
}

test("cancel and edit withdraws a queued prompt and restores its text and images", async () => {
  const restored: [string, string, { id: string; data?: string }[]][] = [];
  const cancelQueue = [
    {
      ...pictured[0]!,
      images: [pictured[0]!.images![0]!, { ...pictured[0]!.images![1]!, src: undefined }],
    },
  ];
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={cancelQueue}
        chat="c"
        t={t}
        onCancelEdit={async (id, text, attachments) => {
          restored.push([id, text, attachments.map(({ id: imageId, data }) => ({ id: imageId, data }))]);
          return true;
        }}
        readImage={async (id) => (id === SHOT_B ? "data:image/png;base64,Qg==" : undefined)}
      />,
    );
  });
  const cancel = container.querySelector<HTMLButtonElement>('[data-prompt-id="p-1"] [data-action="cancel-edit"]');
  // A pencil: the prompt goes back into the composer to be edited.
  expect(cancel?.querySelector("svg")?.dataset.icon).toBe("action.edit");
  await act(async () => cancel!.click());
  await settle();
  expect(restored).toEqual([
    [
      "p-1",
      "why does this overlap?",
      [
        { id: SHOT_A, data: "QQ==" },
        { id: SHOT_B, data: "Qg==" },
      ],
    ],
  ]);
  expect(container.querySelector('[data-prompt-id="p-1"]')).toBeNull();
});

test("cancel and edit leaves a prompt queued when one of its images cannot be read back", async () => {
  const restored: string[] = [];
  const unreadable = [
    {
      ...pictured[0]!,
      images: [pictured[0]!.images![0]!, { ...pictured[0]!.images![1]!, src: undefined }],
    },
  ];
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={unreadable}
        chat="c"
        t={t}
        onCancelEdit={async (id) => {
          restored.push(id);
          return true;
        }}
        readImage={async () => undefined}
      />,
    );
  });
  const cancel = container.querySelector<HTMLButtonElement>('[data-prompt-id="p-1"] [data-action="cancel-edit"]');
  await act(async () => cancel!.click());
  await settle();
  expect(restored).toEqual([]);
  expect(container.querySelector('[data-prompt-id="p-1"]')).not.toBeNull();
});

const thumbnails = (container: HTMLElement) => [
  ...container.querySelectorAll<HTMLButtonElement>('[data-prompt-id="p-1"] .acpmux-queued-image'),
];

test("a queued prompt with two images shows two thumbnails under its text; a click opens one", async () => {
  const opened: string[][] = [];
  const container = await renderPictured(async () => true, opened);
  const shown = thumbnails(container);
  expect(shown.length).toBe(2);
  expect(shown.map((button) => button.querySelector("img")?.getAttribute("src"))).toEqual([
    "data:image/png;base64,QQ==",
    "data:image/png;base64,Qg==",
  ]);
  // Under the text: the thumbnails come after it in the row.
  const text = container.querySelector('[data-prompt-id="p-1"] .acpmux-queued-text')!;
  expect(text.compareDocumentPosition(shown[0]!) & dom!.window.Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  await act(async () => shown[1]!.click());
  expect(opened).toEqual([["data:image/png;base64,Qg==", "toolbar.png"]]);
});

test("editing a queued prompt removes one of its images and saves the rest", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = await renderPictured(async (id, edit) => {
    edits.push([id, edit]);
    return true;
  }, []);
  await startEdit(container, "p-1");
  const removes = [
    ...container.querySelectorAll<HTMLButtonElement>('[data-prompt-id="p-1"] .acpmux-queued-image-remove'),
  ];
  expect(removes.length).toBe(2);
  await act(async () => removes[0]!.click());
  expect(thumbnails(container).length).toBe(1);
  const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  });
  expect(edits).toEqual([["p-1", { op: "update", text: "why does this overlap?", images: [SHOT_B] }]]);
});

test("focus moving from the edit's field to an image's remove control keeps the edit open", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = await renderPictured(async (id, edit) => {
    edits.push([id, edit]);
    return true;
  }, []);
  await startEdit(container, "p-1");
  const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
  const [remove] = container.querySelectorAll<HTMLButtonElement>('[data-prompt-id="p-1"] .acpmux-queued-image-remove');
  // Focus moves from the field to the first image's remove control (Tab, in a browser): the
  // edit stays open.
  await act(async () => remove!.focus());
  expect(edits).toEqual([]);
  expect(field.isConnected).toBe(true);
  // Return on it removes the image and hands focus back to the field, where Return saves.
  await act(async () => remove!.click());
  expect(thumbnails(container).length).toBe(1);
  expect(dom!.window.document.activeElement).toBe(field);
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  });
  expect(edits).toEqual([["p-1", { op: "update", text: "why does this overlap?", images: [SHOT_B] }]]);
});

test("focus leaving an image's remove control for outside the row saves the edit", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = await renderPictured(async (id, edit) => {
    edits.push([id, edit]);
    return true;
  }, []);
  await startEdit(container, "p-1");
  const [first, second] = container.querySelectorAll<HTMLButtonElement>(
    '[data-prompt-id="p-1"] .acpmux-queued-image-remove',
  );
  await act(async () => first!.focus());
  // To the next image's control: still editing.
  await act(async () => second!.focus());
  expect(edits).toEqual([]);
  await act(async () => second!.click());
  const outside = dom!.window.document.createElement("button");
  dom!.window.document.body.append(outside);
  await act(async () => first!.focus());
  await act(async () => outside.focus());
  expect(edits).toEqual([["p-1", { op: "update", text: "why does this overlap?", images: [SHOT_A] }]]);
});

test("focus moving from an image's remove control to its row saves the edit", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = await renderPictured(async (id, edit) => {
    edits.push([id, edit]);
    return true;
  }, []);
  await startEdit(container, "p-1");
  const row = container.querySelector<HTMLElement>('[data-prompt-id="p-1"]')!;
  const [remove, second] = container.querySelectorAll<HTMLButtonElement>(
    '[data-prompt-id="p-1"] .acpmux-queued-image-remove',
  );
  // The second image goes (a click, so the field keeps focus); then focus is on the first's control.
  await act(async () => second!.click());
  await act(async () => remove!.focus());
  expect(edits).toEqual([]);
  await act(async () => row.focus());
  expect(edits).toEqual([["p-1", { op: "update", text: "why does this overlap?", images: [SHOT_A] }]]);
  expect(container.querySelector('[data-prompt-id="p-1"] textarea')).toBeNull();
});

test("Esc on an image's remove control cancels the edit and keeps every image", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = await renderPictured(async (id, edit) => {
    edits.push([id, edit]);
    return true;
  }, []);
  await startEdit(container, "p-1");
  const [remove, second] = container.querySelectorAll<HTMLButtonElement>(
    '[data-prompt-id="p-1"] .acpmux-queued-image-remove',
  );
  await act(async () => second!.click());
  expect(thumbnails(container).length).toBe(1);
  await act(async () => remove!.focus());
  await act(async () => {
    remove!.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  expect(edits).toEqual([]);
  expect(container.querySelector('[data-prompt-id="p-1"] textarea')).toBeNull();
  expect(thumbnails(container).length).toBe(2);
  expect(dom!.window.document.activeElement).toBe(container.querySelector('[data-prompt-id="p-1"]'));
});

test("editing only a queued prompt's text sends no image list, so it keeps them all", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = await renderPictured(async (id, edit) => {
    edits.push([id, edit]);
    return true;
  }, []);
  await startEdit(container, "p-1");
  const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
  await act(async () => {
    field.value = "why does the sidebar overlap?";
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  });
  expect(edits).toEqual([["p-1", { op: "update", text: "why does the sidebar overlap?" }]]);
});

test("chat_state reads each queued row's text, its image ids and how far each thumbnail got", async () => {
  const container = await renderPictured(async () => true, []);
  const [first, second] = thumbnails(container).map((button) => button.querySelector("img")!);
  expect(queuedRowsState(container)).toEqual([
    {
      promptId: "p-1",
      text: "why does this overlap?",
      editing: false,
      images: [
        { id: SHOT_A, label: "sidebar.png", thumbnail: "loading" },
        { id: SHOT_B, label: "toolbar.png", thumbnail: "loading" },
      ],
    },
  ]);
  // One draws, the other's bytes do not.
  await act(async () => {
    first!.dispatchEvent(new dom!.window.Event("load"));
    second!.dispatchEvent(new dom!.window.Event("error"));
  });
  expect(queuedRowsState(container)[0]!.images.map((image) => image.thumbnail)).toEqual(["loaded", "failed"]);
  // In edit mode the row reads the field's text.
  await startEdit(container, "p-1");
  const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
  field.value = "why does the toolbar overlap?";
  expect(queuedRowsState(container)[0]).toMatchObject({ editing: true, text: "why does the toolbar overlap?" });
});

test("a queued image acpmux has no bytes for reads as missing, one being read as reading", async () => {
  const container = installDom();
  let finish: (url: string | undefined) => void = () => undefined;
  const queue = [{ id: "p-2", prompt: "see", images: [{ id: SHOT_A, mimeType: "image/png", name: "shot.png" }] }];
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={queue}
        chat="c"
        t={t}
        readImage={() => new Promise<string | undefined>((resolve) => (finish = resolve))}
      />,
    );
  });
  expect(queuedRowsState(container)[0]!.images).toEqual([{ id: SHOT_A, label: "shot.png", thumbnail: "reading" }]);
  await act(async () => finish(undefined));
  expect(queuedRowsState(container)[0]!.images).toEqual([{ id: SHOT_A, label: "shot.png", thumbnail: "missing" }]);
});

// A shared chat: a teammate's queued prompt names them, and only they may change it (acpmux
// refuses another author's edit with `queue.not_author`), so its row has no actions and no keys.
test("a teammate's queued prompt shows their name and offers no action", async () => {
  const edits: [string, QueueEdit][] = [];
  const removed: string[] = [];
  const container = installDom();
  const ana = { id: "tailnet:ana@example.com", name: "Ana" };
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={[{ id: "p-ana", prompt: "from ana", author: ana }, ...queue]}
        chat="c"
        t={t}
        onChange={async (id, edit) => {
          edits.push([id, edit]);
          return true;
        }}
        onRemove={async (id) => {
          removed.push(id);
          return true;
        }}
      />,
    );
  });
  const row = container.querySelector<HTMLElement>('[data-prompt-id="p-ana"]')!;
  expect(row.querySelector(".cv-author--inline .cv-author__name")?.textContent).toBe("Ana");
  expect(actions(container, "p-ana")).toEqual([]);
  expect(row.getAttribute("aria-keyshortcuts")).toBeNull();
  row.focus();
  for (const init of [{ key: "Enter" }, { key: "Backspace" }, { key: "ArrowDown", altKey: true }])
    await act(async () => {
      row.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { ...init, bubbles: true }));
    });
  expect(container.querySelector('[data-prompt-id="p-ana"] textarea')).toBeNull();
  expect(edits).toEqual([]);
  expect(removed).toEqual([]);
  // The person's own rows keep their actions.
  expect(actions(container, "p-1").map((b) => b.dataset.action ?? b.dataset.menu)).toEqual(["steer", "delete"]);
});

// Every other path to a queue change stays shut on a teammate's row: its right-click opens no menu
// (so no Steer, Edit, move, side chat or Delete), it has no cancel-and-edit, and a neighbour's move
// never passes it (each row a move passes shifts one place).
test("a teammate's queued prompt has no menu and no neighbour moves it", async () => {
  const edits: [string, QueueEdit][] = [];
  const touched: string[] = [];
  const container = installDom();
  const ana = { id: "tailnet:ana@example.com", name: "Ana" };
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={[queue[0]!, { id: "p-ana", prompt: "from ana", author: ana }, queue[1]!]}
        chat="c"
        t={t}
        onChange={async (id, edit) => {
          edits.push([id, edit]);
          return true;
        }}
        onRemove={async (id) => {
          touched.push(`remove ${id}`);
          return true;
        }}
        onSideChat={async (id) => {
          touched.push(`side ${id}`);
          return true;
        }}
        onCancelEdit={async (id) => {
          touched.push(`cancel ${id}`);
          return true;
        }}
      />,
    );
  });
  const row = (id: string) => container.querySelector<HTMLElement>(`[data-prompt-id="${id}"]`)!;
  const menuItems = () => [...dom!.window.document.querySelectorAll<HTMLElement>('[role="menuitem"]')];
  // On the row's menu host, as a right-click on its text lands.
  const rightClick = async (row: HTMLElement) => {
    const target = row.querySelector<HTMLElement>(".acpmux-queued-menu")!;
    let opened = false;
    await act(async () => {
      opened = !target.dispatchEvent(
        new dom!.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 60 }),
      );
    });
    await settle();
    return opened;
  };
  expect(await rightClick(row("p-ana"))).toBe(false);
  expect(menuItems()).toEqual([]);
  expect(row("p-ana").querySelector('[data-action="cancel-edit"]')).toBeNull();
  expect(actions(container, "p-1").some((b) => b.dataset.action === "cancel-edit")).toBe(true);
  // Alt+↓ on the row above Ana's, and Alt+↑ on the row below it, change nothing.
  for (const [id, key] of [
    ["p-1", "ArrowDown"],
    ["p-2", "ArrowUp"],
  ] as const) {
    row(id).focus();
    await act(async () => {
      row(id).dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, altKey: true, bubbles: true }));
    });
  }
  expect(edits).toEqual([]);
  // The own row's menu offers the move only where it passes no teammate.
  expect(await rightClick(row("p-1"))).toBe(true);
  const down = menuItems().find((item) => itemLabel(item) === "composer.queueMoveDown");
  expect(down?.hasAttribute("disabled") || down?.getAttribute("aria-disabled") === "true").toBe(true);
  await act(async () => down!.click());
  await settle();
  expect(edits).toEqual([]);
  expect(touched).toEqual([]);
});

// An edit opened while the row named no author, then the authored record comes in (an attach page
// replayed, a teammate's own edit): the editor closes, nothing is saved to the teammate's prompt,
// and what the person typed goes back to the composer.
test("an open edit closes, unsaved, when the row turns out to be a teammate's", async () => {
  const edits: [string, QueueEdit][] = [];
  const lost: [string, string][] = [];
  const container = installDom();
  const ana = { id: "tailnet:ana@example.com", name: "Ana" };
  const draw = (rows: Array<{ id: string; prompt: string; author?: typeof ana }>) =>
    root!.render(
      <ComposerQueue
        queue={rows}
        chat="c"
        t={t}
        onChange={async (id, edit) => {
          edits.push([id, edit]);
          return true;
        }}
        onRemove={async () => true}
        onLost={(text, id) => lost.push([id, text])}
      />,
    );
  await act(async () => {
    root = createRoot(container);
    draw(queue);
  });
  await startEdit(container, "p-1");
  const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
  await act(async () => {
    field.value = "first, reworded";
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => draw([{ ...queue[0]!, author: ana }, queue[1]!]));
  await settle();
  expect(container.querySelector('[data-prompt-id="p-1"] textarea')).toBeNull();
  expect(lost).toEqual([["p-1", "first, reworded"]]);
  expect(edits).toEqual([]);
  expect(actions(container, "p-1")).toEqual([]);
});

// A Save whose bridge call fails. Before acpmux could have it (not connected, a typed refusal) the row is
// still queued, so the typed text goes back into that row's editor, never to the composer (the prompt would
// show twice). After a timeout or a closed socket the edit may already be applied: nothing is restored and
// the next snapshot shows the truth. Either way nothing is left unhandled.
async function failedSave(error: Record<string, unknown> | "answered-no") {
  const lost: [string, string][] = [];
  const unhandled: unknown[] = [];
  const onUnhandled = (reason: unknown) => unhandled.push(reason);
  process.on("unhandledRejection", onUnhandled);
  const container = installDom();
  const draw = (rows: typeof queue) =>
    root!.render(
      <ComposerQueue
        queue={rows}
        chat="c"
        t={t}
        onChange={() =>
          error === "answered-no" ? Promise.resolve(false) : Promise.reject(Object.assign(new Error("failed"), error))
        }
        onRemove={async () => true}
        onLost={(text, id) => lost.push([id, text])}
      />,
    );
  await act(async () => {
    root = createRoot(container);
    draw(queue);
  });
  await startEdit(container, "p-1");
  const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
  await act(async () => {
    field.value = "first, reworded";
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  // Two macrotask turns: the rejection settles, then Node reports any one nobody handled.
  await settle();
  await settle();
  process.off("unhandledRejection", onUnhandled);
  const editor = () => container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea');
  return { lost, unhandled, editor, redraw: (rows: typeof queue) => act(async () => draw(rows)) };
}

for (const [name, error] of [
  ["not connected", { code: "native.not_connected" }],
  ["refused by the host", { code: "chat.queue.refused" }],
] as const) {
  test(`a save that fails before acpmux has it (${name}) reopens the row's editor with the typed text`, async () => {
    const run = await failedSave(error);
    expect(run.lost).toEqual([]);
    expect(run.editor()?.value).toBe("first, reworded");
    expect(run.unhandled).toEqual([]);
  });
}

test("a reopened editor hands its text back to the composer if the row is gone when the queue next draws", async () => {
  const run = await failedSave({ code: "native.not_connected" });
  expect(run.editor()?.value).toBe("first, reworded");
  await run.redraw([queue[1]!]);
  await settle();
  expect(run.lost).toEqual([["p-1", "first, reworded"]]);
  expect(run.editor()).toBeNull();
});

// Overlapping saves of one row: A is pending, the row is reopened and B is saved, then A fails and B
// succeeds. A's failure is stale (B superseded it), so it must not reopen A's text: the stale editor would
// autosave A over B when clicked away.
test("an older save that fails after a newer save of the same row began does not reopen its text", async () => {
  const calls: { resolve(ok: boolean): void; reject(error: Error): void }[] = [];
  const lost: [string, string][] = [];
  const unhandled: unknown[] = [];
  const onUnhandled = (reason: unknown) => unhandled.push(reason);
  process.on("unhandledRejection", onUnhandled);
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={queue}
        chat="c"
        t={t}
        onChange={() => new Promise<boolean>((resolve, reject) => calls.push({ resolve, reject }))}
        onRemove={async () => true}
        onLost={(text, id) => lost.push([id, text])}
      />,
    );
  });
  const saveAs = async (text: string) => {
    await startEdit(container, "p-1");
    const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
    await act(async () => {
      field.value = text;
      field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    await act(async () => {
      field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
  };
  await saveAs("text A");
  await saveAs("text B");
  expect(calls).toHaveLength(2);
  const editor = () => container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea');
  expect(editor()).toBeNull();
  await act(async () => calls[0]!.reject(Object.assign(new Error("not connected"), { code: "native.not_connected" })));
  await settle();
  await act(async () => calls[1]!.resolve(true));
  await settle();
  await settle();
  process.off("unhandledRejection", onUnhandled);
  expect(editor()).toBeNull();
  expect(lost).toEqual([]);
  expect(unhandled).toEqual([]);
});

// Two rows saved, then both calls fail in one batch (one bridge reconnect): the first reopens its editor
// with its text; the second waits, keeps its text, and reopens when the first editor closes. Neither
// overwrites the other's recovery, and a waiting row that has gone hands its text to the composer.
async function twoFailedSaves() {
  const calls: { reject(error: Error): void }[] = [];
  const lost: [string, string][] = [];
  const unhandled: unknown[] = [];
  const onUnhandled = (reason: unknown) => unhandled.push(reason);
  process.on("unhandledRejection", onUnhandled);
  const container = installDom();
  const draw = (rows: typeof queue) =>
    root!.render(
      <ComposerQueue
        queue={rows}
        chat="c"
        t={t}
        onChange={() => new Promise<boolean>((_, reject) => calls.push({ reject }))}
        onRemove={async () => true}
        onLost={(text, id) => lost.push([id, text])}
      />,
    );
  await act(async () => {
    root = createRoot(container);
    draw(queue);
  });
  const saveAs = async (id: string, text: string) => {
    await startEdit(container, id);
    const field = container.querySelector<HTMLTextAreaElement>(`[data-prompt-id="${id}"] textarea`)!;
    await act(async () => {
      field.value = text;
      field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    await act(async () => {
      field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
  };
  await saveAs("p-1", "one edited");
  await saveAs("p-2", "two edited");
  const notConnected = () => Object.assign(new Error("not connected"), { code: "native.not_connected" });
  await act(async () => {
    calls[0]!.reject(notConnected());
    calls[1]!.reject(notConnected());
  });
  await settle();
  await settle();
  process.off("unhandledRejection", onUnhandled);
  const editor = (id: string) => container.querySelector<HTMLTextAreaElement>(`[data-prompt-id="${id}"] textarea`);
  const escape = (id: string) =>
    act(async () => {
      editor(id)!.dispatchEvent(
        new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
      );
    });
  return { lost, unhandled, editor, escape, redraw: (rows: typeof queue) => act(async () => draw(rows)) };
}

test("two saves that fail in one batch each keep their text: the second reopens when the first editor closes", async () => {
  const run = await twoFailedSaves();
  expect(run.editor("p-1")?.value).toBe("one edited");
  expect(run.editor("p-2")).toBeNull();
  expect(run.lost).toEqual([]);
  await run.escape("p-1");
  await settle();
  expect(run.editor("p-1")).toBeNull();
  expect(run.editor("p-2")?.value).toBe("two edited");
  expect(run.lost).toEqual([]);
  expect(run.unhandled).toEqual([]);
});

test("a waiting recovery whose row is gone when the editor frees hands its text to the composer", async () => {
  const run = await twoFailedSaves();
  await run.redraw([queue[0]!]);
  await run.escape("p-1");
  await settle();
  expect(run.lost).toEqual([["p-2", "two edited"]]);
  expect(run.editor("p-2")).toBeNull();
});

// A Save answered "no" after a newer Save of the same row began is stale: it must not hand its
// superseded text to the composer (the newer save's text is the one that counts).
test("an older save answered no after a newer save began does not hand its text to the composer", async () => {
  const calls: { resolve(ok: boolean): void }[] = [];
  const lost: [string, string][] = [];
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={queue}
        chat="c"
        t={t}
        onChange={() => new Promise<boolean>((resolve) => calls.push({ resolve }))}
        onRemove={async () => true}
        onLost={(text, id) => lost.push([id, text])}
      />,
    );
  });
  const saveAs = async (text: string) => {
    await startEdit(container, "p-1");
    const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
    await act(async () => {
      field.value = text;
      field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    await act(async () => {
      field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
  };
  await saveAs("text A");
  await saveAs("text B");
  await act(async () => calls[0]!.resolve(false));
  await settle();
  expect(lost).toEqual([]);
  await act(async () => calls[1]!.resolve(false));
  await settle();
  expect(lost).toEqual([["p-1", "text B"]]);
});

// p-1's Save fails while its removal is pending (Delete hid it at once) and p-2's editor holds the
// editor, so p-1's text waits. The row is not gone until acpmux says so: when p-2's editor closes the text
// stays waiting (nothing goes to the composer); a refused removal brings the row back and the text
// reopens in its editor, an accepted one hands it to the composer.
async function failedSaveBehindPendingDelete() {
  const saves = new Map<string, { reject(error: Error): void }>();
  const removals: { resolve(ok: boolean): void }[] = [];
  const lost: [string, string][] = [];
  const container = installDom();
  const draw = (rows: typeof queue) =>
    root!.render(
      <ComposerQueue
        queue={rows}
        chat="c"
        t={t}
        onChange={(id) => new Promise<boolean>((_, reject) => saves.set(id, { reject }))}
        onRemove={() => new Promise<boolean>((resolve) => removals.push({ resolve }))}
        onLost={(text, id) => lost.push([id, text])}
      />,
    );
  await act(async () => {
    root = createRoot(container);
    draw(queue);
  });
  const saveAs = async (id: string, text: string) => {
    await startEdit(container, id);
    const field = container.querySelector<HTMLTextAreaElement>(`[data-prompt-id="${id}"] textarea`)!;
    await act(async () => {
      field.value = text;
      field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    await act(async () => {
      field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
  };
  await saveAs("p-1", "one edited");
  await saveAs("p-2", "two edited");
  // Delete p-1 while its Save is pending: hidden at once, its removal awaits acpmux.
  await act(async () => actions(container, "p-1")[1]!.click());
  await settle();
  expect(container.querySelector('[data-prompt-id="p-1"]')).toBeNull();
  const notConnected = () => Object.assign(new Error("not connected"), { code: "native.not_connected" });
  await act(async () => saves.get("p-2")!.reject(notConnected()));
  await settle();
  await act(async () => saves.get("p-1")!.reject(notConnected()));
  await settle();
  const editor = (id: string) => container.querySelector<HTMLTextAreaElement>(`[data-prompt-id="${id}"] textarea`);
  expect(editor("p-2")?.value).toBe("two edited");
  await act(async () => {
    editor("p-2")!.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
    );
  });
  await settle();
  return { lost, removals, editor, redraw: (rows: typeof queue) => act(async () => draw(rows)) };
}

test("a failed save behind a pending delete waits for acpmux's answer; a refused delete reopens its editor", async () => {
  const run = await failedSaveBehindPendingDelete();
  expect(run.lost).toEqual([]);
  expect(run.editor("p-1")).toBeNull();
  await act(async () => run.removals[0]!.resolve(false));
  await settle();
  await settle();
  expect(run.editor("p-1")?.value).toBe("one edited");
  expect(run.lost).toEqual([]);
});

test("a failed save behind a pending delete hands its text to the composer once the delete took", async () => {
  const run = await failedSaveBehindPendingDelete();
  expect(run.lost).toEqual([]);
  await act(async () => run.removals[0]!.resolve(true));
  await run.redraw([queue[1]!]);
  await settle();
  await settle();
  expect(run.lost).toEqual([["p-1", "one edited"]]);
  expect(run.editor("p-1")).toBeNull();
});

for (const [name, error] of [
  ["timed out", { code: "native.timed_out" }],
  ["closed", { code: "transport.closed" }],
  ["failed (a reply lost or malformed after the edit applied)", { code: "native.failed" }],
] as const) {
  test(`a save that ${name} may already be applied: nothing is restored or reopened`, async () => {
    const run = await failedSave(error);
    expect(run.lost).toEqual([]);
    expect(run.editor()).toBeNull();
    expect(run.unhandled).toEqual([]);
  });
}

test("a save acpmux answers no to (the prompt already started) hands its text back to the composer", async () => {
  const run = await failedSave("answered-no");
  expect(run.lost).toEqual([["p-1", "first, reworded"]]);
  expect(run.editor()).toBeNull();
});

// The app's right-click menu is a native one (ui/nativeMenu.ts): it keeps the actions it opened
// with. Picked after the row turned out to be a teammate's, none runs.
test("a row menu opened before the row turned out to be a teammate's changes nothing", async () => {
  const { installNativeMenu } = await import("../../ui/nativeMenu");
  const touched: string[] = [];
  const container = installDom();
  const ana = { id: "tailnet:ana@example.com", name: "Ana" };
  let answer: (reply: unknown) => void = () => {};
  const offered: string[] = [];
  installNativeMenu(
    (request) =>
      new Promise((resolve) => {
        offered.push(...request.items.map((row) => row.id));
        answer = resolve;
      }),
  );
  const draw = (rows: Array<{ id: string; prompt: string; author?: typeof ana }>) =>
    root!.render(
      <ComposerQueue
        queue={rows}
        chat="c"
        t={t}
        onChange={async (id) => {
          touched.push(`change ${id}`);
          return true;
        }}
        onRemove={async (id) => {
          touched.push(`remove ${id}`);
          return true;
        }}
      />,
    );
  try {
    await act(async () => {
      root = createRoot(container);
      draw(queue);
    });
    const target = container.querySelector<HTMLElement>('[data-prompt-id="p-1"] .acpmux-queued-menu')!;
    await act(async () => {
      target.dispatchEvent(
        new dom!.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 60 }),
      );
    });
    await settle();
    const remove = offered.find((id) => id === "delete");
    expect(remove).toBeDefined();
    // Ana's authored record lands while the menu is up; then the person picks Delete.
    await act(async () => draw([{ ...queue[0]!, author: ana }, queue[1]!]));
    await act(async () => answer({ picked: remove }));
    await settle();
    expect(touched).toEqual([]);
  } finally {
    installNativeMenu(null);
  }
});

test("an edit pulled back while its images load, from a row that turned out a teammate's, takes nothing", async () => {
  const container = installDom();
  const ana = { id: "tailnet:ana@example.com", name: "Ana" };
  const touched: string[] = [];
  // Every read (the thumbnail's and the pull-back's) waits until the test lets them all finish.
  const reads: Array<(url: string | undefined) => void> = [];
  const rows = [{ id: "p-2", prompt: "see", images: [{ id: SHOT_A, mimeType: "image/png", name: "shot.png" }] }];
  const draw = (queue: Array<(typeof rows)[number] & { author?: typeof ana }>) =>
    root!.render(
      <ComposerQueue
        queue={queue}
        chat="c"
        t={t}
        readImage={() => new Promise<string | undefined>((resolve) => reads.push(resolve))}
        onCancelEdit={async (id) => {
          touched.push(`cancel ${id}`);
          return true;
        }}
      />,
    );
  await act(async () => {
    root = createRoot(container);
    draw(rows);
  });
  const pullBack = actions(container, "p-2").find((b) => b.dataset.action === "cancel-edit")!;
  await act(async () => pullBack.click());
  // Ana's authored record lands while the image is read; then the read finishes.
  await act(async () => draw([{ ...rows[0]!, author: ana }]));
  await act(async () => reads.splice(0).forEach((read) => read("data:image/png;base64,QQ==")));
  await settle();
  expect(touched).toEqual([]);
});

test("messages held by the account's rate limit say when they go in, in the person's own clock", async () => {
  // Leo, 2026-11-27: "oh it prob steered bc error? idk if we should do that tho": what was sent while
  // the chat was held says exactly that, never "Steering".
  const seen: [string, unknown][] = [];
  const say = ((key: string, values?: unknown) => (seen.push([key, values]), key)) as typeof t;
  const until = Date.now() + 29 * 60_000;
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={queue}
        chat="c"
        t={say}
        heldUntil={until}
        onChange={async () => true}
        onRemove={async () => true}
      />,
    );
  });
  const note = container.querySelector('[data-held-for="rate-limit"]');
  expect(note?.textContent).toBe("composer.queueHeldUntil");
  const time = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" }).format(new Date(until));
  expect(
    seen.some(([key, values]) => key === "composer.queueHeldUntil" && (values as { time: string }).time.length > 0),
  ).toBe(true);
  expect(seen.find(([key]) => key === "composer.queueHeldUntil")![1]).toEqual({ time });
  expect(container.textContent).not.toContain("composer.steering");
  // A reset already past says nothing.
  await act(async () => {
    root!.render(
      <ComposerQueue
        queue={queue}
        chat="c"
        t={say}
        heldUntil={Date.now() - 1000}
        onChange={async () => true}
        onRemove={async () => true}
      />,
    );
  });
  expect(container.querySelector('[data-held-for="rate-limit"]')).toBeNull();
});

test("a prompt sent now that acpmux has not taken yet is an ordinary queued row: no Steering label, no Steer button", async () => {
  // Leo, 2026-11-27: "this just shouldnt exist tho i think i just said that like it should just be
  // steered if steered".
  const container = await render(
    async () => true,
    async () => true,
    [
      { id: "n-1", prompt: "fix the space thing first", next: true },
      { id: "n-2", prompt: "then the other one" },
    ],
  );
  expect(container.querySelector(".acpmux-queued-kind")).toBeNull();
  expect(container.textContent).not.toContain("composer.steering");
  expect(container.querySelector('[data-prompt-id="n-1"] .acpmux-queued-text')?.textContent).toBe(
    "fix the space thing first",
  );
  expect(actions(container, "n-1").some((b) => b.dataset.action === "steer")).toBe(false);
  expect(actions(container, "n-2").some((b) => b.dataset.action === "steer")).toBe(true);
});

test("acpmux's ask to resume a subagent never draws in the composer's queue", async () => {
  // Leo, 2026-11-24: "why would a user steer or whatever on these? they should be separated out from
  // the user visible steer ui area." It lists in Session Info's Background tasks (agentSide.ts).
  const raw =
    'Your subagent "Cap context cost" (agent id af0cbece62b15d0e1) failed on a transient upstream error (529). Resume it';
  const container = await render(
    async () => true,
    async () => true,
    [
      { id: "r-1", prompt: raw, retry: { name: "Cap context cost", agentId: "af0cbece62b15d0e1", error: "529" } },
      { id: "p-1", prompt: "mine" },
    ],
  );
  expect(container.querySelector('[data-prompt-id="r-1"]')).toBeNull();
  expect(container.querySelector('[data-prompt-id="p-1"]')).not.toBeNull();
  expect(container.textContent).not.toContain("agent id");
});

test("shownText is the prompt for the person's rows, and the resume's label, name and error for acpmux's", () => {
  expect(shownText({ id: "p", prompt: "hello there" }, t)).toBe("hello there");
  expect(shownText({ id: "r", prompt: "Your subagent … (agent id x1)", retry: { agentId: "x1" } }, t)).toBe(
    "composer.queuedSubagentRetry x1",
  );
});

// Cancel and edit takes the row back with the text it shows. A Save of the row still out would
// change that text, and one failing after the row left would restore its own beside it, so cancel and
// edit waits for the Save's answer: nothing is taken back, and nothing typed is lost or shown twice.
async function cancelAndEditWhileSaving(slowImages = false) {
  const saves: { resolve(ok: boolean): void; reject(error: Error): void }[] = [];
  const reads: ((url: string | undefined) => void)[] = [];
  const taken: [string, string][] = [];
  const lost: [string, string][] = [];
  const first = {
    ...queue[0]!,
    ...(slowImages ? { images: [{ id: SHOT_A, mimeType: "image/png", name: "shot.png" }] } : {}),
  };
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={[first, queue[1]!]}
        chat="c"
        t={t}
        readImage={slowImages ? () => new Promise<string | undefined>((resolve) => reads.push(resolve)) : undefined}
        onChange={() => new Promise<boolean>((resolve, reject) => saves.push({ resolve, reject }))}
        onRemove={async () => true}
        onCancelEdit={async (id, text) => {
          taken.push([id, text]);
          return true;
        }}
        onLost={(text, id) => lost.push([id, text])}
      />,
    );
  });
  const cancel = () =>
    container.querySelector<HTMLButtonElement>('[data-prompt-id="p-1"] [data-action="cancel-edit"]')!;
  const save = async () => {
    await startEdit(container, "p-1");
    const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')!;
    await act(async () => {
      field.value = "first, reworded";
      field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    await act(async () => {
      field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
  };
  const editor = () => container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-1"] textarea')?.value ?? null;
  return { saves, reads, taken, lost, cancel, save, editor };
}

test("cancel and edit does nothing while a Save of the row is out, and the failed Save's text is not lost", async () => {
  const run = await cancelAndEditWhileSaving();
  await run.save();
  await act(async () => run.cancel().click());
  await settle();
  expect(run.taken).toEqual([]);
  await act(async () => run.saves[0]!.reject(Object.assign(new Error("failed"), { code: "native.not_connected" })));
  await settle();
  expect(run.editor()).toBe("first, reworded");
  expect(run.lost).toEqual([]);
});

test("cancel and edit works again once the Save is answered", async () => {
  const run = await cancelAndEditWhileSaving();
  await run.save();
  await act(async () => run.saves[0]!.resolve(true));
  await settle();
  await act(async () => run.cancel().click());
  await settle();
  expect(run.taken).toEqual([["p-1", "first"]]);
});

test("a Save begun while cancel and edit reads the row's images keeps the row queued", async () => {
  const run = await cancelAndEditWhileSaving(true);
  await act(async () => run.cancel().click());
  await run.save();
  await act(async () => run.reads.forEach((finish) => finish("data:image/png;base64,QQ==")));
  await settle();
  expect(run.taken).toEqual([]);
  await act(async () => run.saves[0]!.reject(Object.assign(new Error("failed"), { code: "native.not_connected" })));
  await settle();
  expect(run.editor()).toBe("first, reworded");
  expect(run.lost).toEqual([]);
});

test("a Save begun and answered while cancel and edit reads the row's images keeps the row queued", async () => {
  const run = await cancelAndEditWhileSaving(true);
  await act(async () => run.cancel().click());
  await run.save();
  await act(async () => run.saves[0]!.reject(Object.assign(new Error("failed"), { code: "native.not_connected" })));
  await settle();
  await act(async () => run.reads.forEach((finish) => finish("data:image/png;base64,QQ==")));
  await settle();
  expect(run.taken).toEqual([]);
  expect(run.editor()).toBe("first, reworded");
  expect(run.lost).toEqual([]);
});

// A press in the list gives its row focus without scrolling it in whole; the next keyboard focus
// does scroll it in. A press released where the page never hears it (over another window) ends on the
// next move with no button down, so keyboard focus scrolls rows in again.
for (const release of ["none", "a move with no button down"] as const)
  test(`a row's focus after a press ${release === "none" ? "still held does not scroll the list" : `ended by ${release} scrolls it in whole`}`, async () => {
    const container = await render(
      async () => true,
      async () => true,
    );
    // An AbortSignal the page's own window takes (listeners may be added with one).
    saved.set("AbortController", scope.AbortController);
    scope.AbortController = dom!.window.AbortController;
    const list = container.querySelector<HTMLElement>(".acpmux-composer-queue")!;
    const row = container.querySelector<HTMLElement>('[data-prompt-id="p-2"]')!;
    // A list 40px tall, the second row 60px down it: below the fold.
    let scrollTop = 0;
    Object.defineProperty(list, "clientHeight", { configurable: true, get: () => 40 });
    Object.defineProperty(list, "scrollTop", {
      configurable: true,
      get: () => scrollTop,
      set: (to) => (scrollTop = to),
    });
    const box = { top: 60, bottom: 100, left: 0, right: 100, width: 100, height: 40, x: 0, y: 60 };
    row.getBoundingClientRect = () => ({ ...box, toJSON: () => box }) as DOMRect;
    await act(async () => {
      row.dispatchEvent(new dom!.window.MouseEvent("pointerdown", { bubbles: true, button: 0, buttons: 1 }));
      if (release !== "none")
        dom!.window.document.body.dispatchEvent(
          new dom!.window.MouseEvent("pointermove", { bubbles: true, buttons: 0 }),
        );
      row.dispatchEvent(new dom!.window.FocusEvent("focusin", { bubbles: true }));
    });
    expect(scrollTop).toBe(release === "none" ? 0 : 60);
  });

test("a prompt listed twice draws one row, and the list carries no summary tooltip", async () => {
  const container = await render(
    async () => true,
    async () => true,
    [
      { id: "p-1", prompt: "first" },
      { id: "p-2", prompt: "second" },
      { id: "p-1", prompt: "first" },
    ],
  );
  expect(container.querySelectorAll('[data-prompt-id="p-1"]').length).toBe(1);
  expect(container.querySelectorAll(".acpmux-queued").length).toBe(2);
  expect(container.querySelector("ol")?.hasAttribute("title")).toBe(false);
});

test("a thumbnail whose first read failed is read again, not left blank", async () => {
  let reads = 0;
  const container = installDom();
  const first = { ...pictured[0]!, images: [{ ...pictured[0]!.images![0]!, src: undefined }] };
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={[first]}
        chat="c"
        t={t}
        readImage={async () => {
          reads += 1;
          // The first read misses (acpmux paused or slow); the next one answers.
          return reads === 1 ? undefined : "data:image/png;base64,QQ==";
        }}
      />,
    );
  });
  await settle();
  const slot = () => container.querySelector(".acpmux-queued-image-slot");
  expect(slot()?.getAttribute("data-thumbnail")).toBe("missing");
  // The retry's backoff is a real timer: turn the event loop until the second read has answered.
  await until(() => reads === 2 && !!slot()?.querySelector("img"), actTurn);
  expect(reads).toBe(2);
  expect(slot()?.querySelector("img")?.getAttribute("src")).toBe("data:image/png;base64,QQ==");
});

test("when the harness cannot steer mid-turn, the row action says Stop & send while running and Send now while idle", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = installDom();
  const draw = (opts: { running: boolean; canSteer: boolean; hasRunningSubagents: boolean }) =>
    act(async () => {
      root = root ?? createRoot(container);
      root.render(
        <ComposerQueue
          queue={queue}
          chat="c"
          running={opts.running}
          canSteer={opts.canSteer}
          hasRunningSubagents={opts.hasRunningSubagents}
          t={t}
          onChange={async (id, edit) => {
            edits.push([id, edit]);
            return true;
          }}
          onRemove={async () => true}
        />,
      );
    });

  await draw({ running: true, canSteer: false, hasRunningSubagents: false });
  const [btn] = actions(container, "p-1");
  expect(btn!.dataset.action).toBe("steer");
  expect(btn!.dataset.interrupt).toBe("true");
  expect(btn!.getAttribute("aria-label")).toBe("composer.queueStopAndSend");
  expect(btn!.getAttribute("aria-keyshortcuts")).toBe("Meta+Enter");
  expect(btn!.querySelector("span")?.textContent?.trim()).toBe("composer.queueStopAndSend");
  expect(btn!.querySelector('svg[data-icon="composer.steer"]')).toBeNull();
  expect(btn!.querySelector("kbd.ui-key-hint")).toBeNull();
  expect(btn!.textContent?.trim()).toBe("composer.queueStopAndSend");
  // The action and what it stops are separate parts of the wrapping hover card.
  expect(btn!.hasAttribute("title")).toBe(false);
  expect(await tooltipOn(btn!)).toEqual({
    label: "composer.queueStopAndSend",
    detail: "composer.queueStopAndSendTooltip",
  });

  // The pointer still on it: running subagents are named too.
  await draw({ running: true, canSteer: false, hasRunningSubagents: true });
  const [btnWithSubagents] = actions(container, "p-1");
  expect(btnWithSubagents).toBe(btn);
  expect(btnWithSubagents!.hasAttribute("title")).toBe(false);
  expect(await tooltipOn(btnWithSubagents!)).toEqual({
    label: "composer.queueStopAndSend",
    detail: "composer.queueStopAndSendSubagentsTooltip",
  });
  const menuItems = await openMenu(container, "p-1");
  expect(menuItems[0]).toBe("composer.queueStopAndSend");
  const stopMenuShortcut = dom!.window.document.querySelector('[role="menuitem"] .ui-menu-shortcut kbd.ui-key-hint');
  expect(stopMenuShortcut?.textContent).toBe("⌘return");

  // While idle (e.g. queue paused after an error or stop), no turn is running to stop or steer: its
  // tooltip goes at once, and the button stays the same element.
  await draw({ running: false, canSteer: false, hasRunningSubagents: true });
  const [idleNonSteerBtn] = actions(container, "p-1");
  expect(idleNonSteerBtn).toBe(btn);
  expect(dom!.window.document.querySelector('[role="tooltip"]')).toBeNull();
  expect(idleNonSteerBtn!.dataset.interrupt).toBeUndefined();
  expect(idleNonSteerBtn!.getAttribute("aria-keyshortcuts")).toBeNull();
  expect(idleNonSteerBtn!.querySelector("kbd.ui-key-hint")).toBeNull();
  expect(idleNonSteerBtn!.getAttribute("aria-label")).toBe("steer.sendNow");
  expect(idleNonSteerBtn!.textContent?.trim()).toBe("steer.sendNow");
  expect(idleNonSteerBtn!.hasAttribute("title")).toBe(false);
  const idleMenuItems = await openMenu(container, "p-1");
  expect(idleMenuItems[0]).toBe("steer.sendNow");

  await draw({ running: false, canSteer: true, hasRunningSubagents: false });
  const [idleSteerBtn] = actions(container, "p-1");
  expect(idleSteerBtn!.dataset.interrupt).toBeUndefined();
  expect(idleSteerBtn!.querySelector("kbd.ui-key-hint")).toBeNull();
  expect(idleSteerBtn!.getAttribute("aria-label")).toBe("steer.sendNow");
  expect(idleSteerBtn!.hasAttribute("title")).toBe(false);
  // Its own look, as before: the row's action classes on a native button.
  expect(idleSteerBtn!.tagName).toBe("BUTTON");
  expect(idleSteerBtn!.type).toBe("button");
  expect(idleSteerBtn!.className).toBe("acpmux-queued-action acpmux-queued-steer");

  await act(async () => idleSteerBtn!.click());
  expect(edits).toEqual([["p-1", { op: "steer" }]]);
});

test("⌘↩ triggers Stop & send on a focused row and outside editors when non-steering", async () => {
  const edits: [string, QueueEdit][] = [];
  const container = installDom();
  const draw = (opts: { running: boolean; canSteer: boolean }) =>
    act(async () => {
      root = root ?? createRoot(container);
      root.render(
        <ComposerQueue
          queue={queue}
          chat="c"
          running={opts.running}
          canSteer={opts.canSteer}
          t={t}
          onChange={async (id, edit) => {
            edits.push([id, edit]);
            return true;
          }}
          onRemove={async () => true}
        />,
      );
    });

  await draw({ running: true, canSteer: false });
  const row2 = container.querySelector<HTMLElement>('[data-prompt-id="p-2"]')!;
  row2.focus();
  // Repeated key does nothing.
  await act(async () => {
    row2.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", {
        key: "Enter",
        metaKey: true,
        repeat: true,
        bubbles: true,
        cancelable: true,
      }),
    );
  });
  expect(edits).toEqual([]);

  // Single ⌘↩ on focused row sends that row.
  await act(async () => {
    row2.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true, cancelable: true }),
    );
  });
  await settle();
  expect(edits).toEqual([["p-2", { op: "steer" }]]);

  // ⌘↩ outside editors (e.g. body) sends the first sendable row (p-1).
  dom!.window.document.body.focus();
  await act(async () => {
    dom!.window.document.body.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true, cancelable: true }),
    );
  });
  await settle();
  expect(edits).toEqual([
    ["p-2", { op: "steer" }],
    ["p-1", { op: "steer" }],
  ]);
});

test("in-transcript queued prompts render as normal UserBubbles with inline attachments, annotations, and no Queued header", async () => {
  const { withAnnotations } = await import("./annotations/annotationModel");
  const target = installDom();
  const host = dom!.window.document.createElement("div");
  dom!.window.document.body.appendChild(host);
  const edits: Array<[string, unknown]> = [];
  const annOnly = withAnnotations("", [
    {
      id: "ann-1",
      text: "quoted reply",
      annotation: "check this case",
      source: { messageId: "m-1", startOffset: 0, endOffset: 12 },
    },
  ]);
  const sampleImage =
    "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
  const inlineQueue = [
    {
      id: "q-img",
      prompt: "this message should look like a normal message",
      images: [{ id: "img-1", mimeType: "image/png", name: "shot.png", src: sampleImage }],
      inlineParts: [
        {
          kind: "image" as const,
          id: "img-1",
          mimeType: "image/png",
          name: "shot.png",
          src: sampleImage,
          placed: true as const,
        },
        { kind: "text" as const, text: " this message should look like a normal message" },
      ],
    },
    { id: "q-ann", prompt: annOnly },
  ];
  await act(async () => {
    root = createRoot(host);
    root.render(
      <ComposerQueue
        queue={inlineQueue}
        chat="c"
        running
        canSteer={false}
        transcriptTarget={target}
        t={t}
        onChange={async (id, edit) => {
          edits.push([id, edit]);
          return true;
        }}
        onCancelEdit={async () => true}
        onRemove={async () => true}
      />,
    );
  });
  // No visible "Queued" header or separate QueuedImages thumbnail strip in transcript mode.
  expect(target.querySelector(".acpmux-queued-status")).toBeNull();
  expect(target.querySelector(".acpmux-queued-images")).toBeNull();
  // Inline image renders inside the normal .cv-user__bubble alongside the text.
  const imgRow = target.querySelector<HTMLElement>('[data-prompt-id="q-img"]')!;
  expect(imgRow.querySelector(".cv-user .cv-user__bubble")).not.toBeNull();
  expect(imgRow.querySelector(".cv-user__bubble .cv-user__inline-image img")).not.toBeNull();
  expect(imgRow.querySelector(".cv-user__bubble")?.textContent).toContain(
    "this message should look like a normal message",
  );
  // Stop & send updates the footer in place. The message and attachment must not remount.
  const image = imgRow.querySelector(".cv-user__inline-image img");
  await act(async () => imgRow.querySelector<HTMLButtonElement>('[data-action="steer"]')!.click());
  expect(target.querySelectorAll('[data-prompt-id="q-img"]')).toHaveLength(1);
  expect(target.querySelector(".cv-user__inline-image img") === image).toBe(true);
  // Annotation-only queued prompt shows its AnnotationChip and keeps its pending footer.
  const annRow = target.querySelector<HTMLElement>('[data-prompt-id="q-ann"]')!;
  expect(annRow.querySelector(".cv-user .cv-annotation-chip")).not.toBeNull();
  expect(annRow.querySelector(".cv-user__pending")).not.toBeNull();
  const stopBtn = annRow.querySelector<HTMLButtonElement>('[data-action="steer"]')!;
  expect(stopBtn.getAttribute("aria-label")).toBe("composer.queueStopAndSend");
  await act(async () => stopBtn.click());
  await settle();
  expect(edits).toEqual([
    ["q-img", { op: "steer" }],
    ["q-ann", { op: "steer" }],
  ]);
});

test("standalone ComposerQueue shows a visible AnnotationChip (never blank) and shownText reads as the chip label", async () => {
  const { withAnnotations } = await import("./annotations/annotationModel");
  const annOnly = withAnnotations("", [
    {
      id: "a-1",
      text: "quoted text",
      annotation: "make this faster",
      source: { messageId: "m-1", startOffset: 0, endOffset: 11 },
    },
  ]);
  expect(shownText({ id: "q-1", prompt: annOnly }, t)).toBe("annotation.label");
  const container = await render(
    async () => true,
    async () => true,
    [{ id: "q-1", prompt: annOnly }],
  );
  const row1 = container.querySelector<HTMLElement>('[data-prompt-id="q-1"]')!;
  expect(row1.hasAttribute("data-annotation-only")).toBe(true);
  expect(row1.querySelector(".acpmux-queued-annotations .cv-annotation-chip")).not.toBeNull();
});

test("Stop & send disables immediately while in flight, prevents double-send, and re-enables on refusal", async () => {
  const host = installDom();
  const target = document.createElement("div");
  document.body.appendChild(target);
  let resolveEdit: ((ok: boolean) => void) | undefined;
  let calls = 0;
  await act(async () => {
    root = createRoot(host);
    root.render(
      <ComposerQueue
        queue={[{ id: "q-stop", prompt: "Stop and run this now" }]}
        chat="c"
        running
        canSteer={false}
        transcriptTarget={target}
        t={t}
        onChange={async () => {
          calls += 1;
          return await new Promise<boolean>((done) => (resolveEdit = done));
        }}
        onCancelEdit={async () => true}
        onRemove={async () => true}
      />,
    );
  });
  const row = target.querySelector<HTMLElement>('[data-prompt-id="q-stop"]')!;
  const stopBtn = () => row.querySelector<HTMLButtonElement>('[data-action="steer"]');
  const editBtn = () => row.querySelector<HTMLButtonElement>('[data-action="cancel-edit"]');
  const delBtn = () => row.querySelector<HTMLButtonElement>('[data-action="delete"]');
  expect(stopBtn()!.disabled).toBe(false);
  expect(stopBtn()!.dataset.pendingState).toBe("queued");

  await act(async () => stopBtn()!.click());
  expect(calls).toBe(1);
  expect(stopBtn()!.disabled).toBe(true);
  expect(stopBtn()!.dataset.pendingState).toBe("sending");
  expect(stopBtn()!.textContent).toBe("steerQueue.state.sending");
  expect(stopBtn()!.getAttribute("aria-busy")).toBe("true");
  expect(editBtn()!.disabled).toBe(true);
  expect(delBtn()!.disabled).toBe(true);

  // Clicking again while in flight does not double-send.
  await act(async () => stopBtn()!.click());
  expect(calls).toBe(1);

  // Refusal re-enables immediately so the user can retry.
  await act(async () => {
    resolveEdit!(false);
    await Promise.resolve();
  });
  expect(calls).toBe(1);
  expect(stopBtn()!.disabled).toBe(false);
  expect(stopBtn()!.dataset.pendingState).toBe("queued");
  expect(editBtn()!.disabled).toBe(false);

  // Acceptance hides Stop & send immediately.
  await act(async () => stopBtn()!.click());
  expect(calls).toBe(2);
  await act(async () => {
    resolveEdit!(true);
    await Promise.resolve();
  });
  expect(stopBtn()).toBeNull();
});

test("Stop & send stays pending across the queue-to-transcript handoff before the reply", async () => {
  const host = installDom();
  const id = "q-handoff";
  const prompt = "Check this too";
  const edits: QueueEdit[] = [];
  let finish!: (ok: boolean) => void;
  const send = (_id: string, edit: QueueEdit) => {
    edits.push(edit);
    return new Promise<boolean>((resolve) => (finish = resolve));
  };
  await act(async () => {
    root = createRoot(host);
    root.render(<ComposerQueue queue={[{ id, prompt }]} chat="c" running canSteer={false} t={t} onChange={send} />);
  });
  const [button] = actions(host, id);
  await act(async () => button!.click());
  expect(button!.textContent).toBe("steerQueue.state.sending");
  expect(host.querySelector("[data-prompt-id]")!.hasAttribute("aria-keyshortcuts")).toBe(false);
  expect(await openMenu(host, id)).toEqual([]);
  // The daemon publishes the waiting steer while the original queue edit is still in flight.
  await act(async () => {
    root!.render(
      <PendingSteer
        row={{ id: "user", kind: "user", at: 1, version: 1, text: prompt, steer: "waiting", steerPromptId: id }}
        send={send}
      />,
    );
  });
  const action = host.querySelector<HTMLButtonElement>(".cv-user__send-now")!;
  expect(action.disabled).toBe(true);
  expect(action.dataset.pendingState).toBe("sending");
  await act(async () => action.click());
  expect(edits).toEqual([{ op: "steer" }]);
  await act(async () => finish(true));
  expect(host.querySelector(".cv-user__send-now")).toBeNull();
});

test("transcript-rendered Stop & send omits the clashing steer arrow and uses unified KeyHint text beside copy/edit/delete", async () => {
  const container = installDom();
  const target = dom!.window.document.createElement("div");
  dom!.window.document.body.appendChild(target);
  try {
    await act(async () => {
      root = createRoot(container);
      root.render(
        <ComposerQueue
          queue={[{ id: "p-tx", prompt: "follow up" }]}
          chat="c"
          running={true}
          canSteer={false}
          transcriptTarget={target}
          t={t}
          onChange={async () => true}
          onCancelEdit={async () => true}
          onRemove={async () => true}
        />,
      );
    });
    const stopBtn = target.querySelector<HTMLButtonElement>(".cv-user__stop-send")!;
    expect(stopBtn).not.toBeNull();
    expect(stopBtn.querySelector('svg[data-icon="composer.steer"]')).toBeNull();
    expect(stopBtn.querySelector("kbd.ui-key-hint")).toBeNull();
    expect(stopBtn.textContent?.trim()).toBe("composer.queueStopAndSend");
    const hoverIcons = [...target.querySelectorAll<SVGSVGElement>(".cv-user__queued-hover svg[data-icon]")].map(
      (svg) => [svg.dataset.icon, svg.getAttribute("width")],
    );
    expect(hoverIcons).toEqual([
      ["action.copy", "16"],
      ["action.edit", "16"],
      ["action.delete", "16"],
    ]);
  } finally {
    target.remove();
  }
});

test("failed saves reopen clean display text without duplicating annotations, while refused saves preserve annotations and skill identity for Composer.restore", async () => {
  const { withAnnotations, parseAnnotatedPrompt } = await import("./annotations/annotationModel");
  // Include both a slash command and a Codex skill sharing the name `commit` so skill identity matters.
  const commands = [
    { name: "commit", description: "Slash command" },
    { name: "$commit", description: "Commit changes" },
  ];
  const annotations = [
    {
      id: "ann-1",
      text: "the retry path",
      annotation: "keep display text clean",
      source: { messageId: "m-1", startOffset: 0, endOffset: 14 },
    },
  ];
  const wirePrompt = withAnnotations("/$commit fix the queue", annotations);
  const annotatedQueue = [
    { id: "p-ann", prompt: wirePrompt, preview: "fix the queue" },
    { id: "p-other", prompt: "second prompt", preview: "second prompt" },
  ];

  // 1. Failed save (`native.not_connected`): editor reopens with clean display text (no raw JSON / `/$`),
  //    and retrying Save sends a single annotations block (never duplicated) with `/$commit` restored.
  const calls: { edit: QueueEdit; resolve(ok: boolean): void; reject(error: Error): void }[] = [];
  const lost: [string, string][] = [];
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={annotatedQueue}
        chat="c"
        t={t}
        commands={commands}
        onChange={(_id, edit) => new Promise<boolean>((resolve, reject) => calls.push({ edit, resolve, reject }))}
        onRemove={async () => true}
        onLost={(text, id) => lost.push([id, text])}
      />,
    );
  });

  await startEdit(container, "p-ann");
  const field = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-ann"] textarea')!;
  expect(field.value).toBe("/commit fix the queue");
  expect(field.value).not.toContain("<response-annotations>");
  expect(field.value).not.toContain("/$commit");

  await act(async () => {
    field.value = "/commit fix the queue cleanly";
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(calls).toHaveLength(1);
  expect(calls[0]!.edit).toEqual({
    op: "update",
    text: withAnnotations("/$commit fix the queue cleanly", annotations),
  });

  // Fail before reaching acpmux -> editor reopens with clean text (NOT raw JSON or `/$commit`).
  await act(async () => {
    calls[0]!.reject(Object.assign(new Error("not connected"), { code: "native.not_connected" }));
  });
  await settle();
  const reopened = container.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-ann"] textarea')!;
  expect(reopened).not.toBeNull();
  expect(reopened.value).toBe("/commit fix the queue cleanly");
  expect(reopened.value).not.toContain("<response-annotations>");
  expect(reopened.value).not.toContain("/$commit");

  // Retry Save -> wire text has exactly ONE annotations block and matches the first save verbatim.
  await act(async () => {
    reopened.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(calls).toHaveLength(2);
  const retriedText = (calls[1]!.edit as { text: string }).text;
  expect(retriedText).toBe(withAnnotations("/$commit fix the queue cleanly", annotations));
  expect(retriedText.match(/<response-annotations>/g)?.length).toBe(1);
  expect(parseAnnotatedPrompt(retriedText)?.request).toBe("/$commit fix the queue cleanly");

  // 2. Refused save (`resolve(false)`, already started) hands the wire prompt to `onLost` so
  //    `Composer.restore` rebuilds the annotation chip and preserves the `/$commit` skill choice
  //    (instead of dropping annotations or turning the skill into the `/commit` command).
  await act(async () => {
    calls[1]!.resolve(false);
  });
  await settle();
  expect(lost).toHaveLength(1);
  expect(lost[0]![0]).toBe("p-ann");
  expect(lost[0]![1]).toBe(retriedText);
  expect(parseAnnotatedPrompt(lost[0]![1])?.request).toBe("/$commit fix the queue cleanly");
  expect(parseAnnotatedPrompt(lost[0]![1])?.annotations).toHaveLength(1);
});

test("an in-progress queued edit keeps its typed text when transcriptTarget unmounts and remounts", async () => {
  const container = installDom();
  const target = dom!.window.document.createElement("div");
  container.append(target);
  root = createRoot(container);
  const entry = { id: "p-scroll", prompt: "original text", next: false };
  const saved: Array<{ id: string; edit: QueueEdit }> = [];

  await act(async () => {
    root!.render(
      <ComposerQueue
        queue={[entry]}
        chat="chat-scroll-edit"
        t={t}
        transcriptTarget={target}
        onChange={async (id, edit) => {
          saved.push({ id, edit });
          return true;
        }}
      />,
    );
  });

  await startEdit(target, "p-scroll");
  const field = target.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-scroll"] textarea')!;
  expect(field.value).toBe("original text");

  await act(async () => {
    field.value = "edited before scrolling away";
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });

  // Scroll away: transcriptTarget becomes null and unmounts the portal & QueuedEdit.
  await act(async () => {
    root!.render(
      <ComposerQueue
        queue={[entry]}
        chat="chat-scroll-edit"
        t={t}
        transcriptTarget={null}
        onChange={async (id, edit) => {
          saved.push({ id, edit });
          return true;
        }}
      />,
    );
  });
  expect(target.querySelector("textarea")).toBeNull();

  // Scroll back: transcriptTarget returns and remounts QueuedEdit with the latest typed draft.
  await act(async () => {
    root!.render(
      <ComposerQueue
        queue={[entry]}
        chat="chat-scroll-edit"
        t={t}
        transcriptTarget={target}
        onChange={async (id, edit) => {
          saved.push({ id, edit });
          return true;
        }}
      />,
    );
  });
  const remounted = target.querySelector<HTMLTextAreaElement>('[data-prompt-id="p-scroll"] textarea')!;
  expect(remounted).not.toBeNull();
  expect(remounted.value).toBe("edited before scrolling away");

  await act(async () => {
    remounted.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }),
    );
  });
  expect(saved).toEqual([{ id: "p-scroll", edit: { op: "update", text: "edited before scrolling away" } }]);
});

test("offscreen transcript queue (transcriptTarget = null) keeps pullAllToComposer and stopAndSend shortcuts working", async () => {
  const container = installDom();
  root = createRoot(container);
  const handle = createRef<ComposerQueueHandle>();
  const entry = { id: "p-offscreen", prompt: "offscreen follow-up", next: false };
  const changes: Array<{ id: string; edit: QueueEdit }> = [];
  const pulled: Array<readonly { id: string; text: string }[]> = [];

  await act(async () => {
    root!.render(
      <ComposerQueue
        queue={[entry]}
        chat="chat-offscreen"
        running
        canSteer={false}
        t={t}
        transcriptTarget={null}
        handle={handle}
        onChange={async (id, edit) => {
          changes.push({ id, edit });
          return true;
        }}
        onPullAll={async (items) => {
          pulled.push(items.map(({ id, text }) => ({ id, text })));
          return items.map(() => true);
        }}
      />,
    );
  });

  expect(handle.current).not.toBeNull();
  let stopped = false;
  await act(async () => {
    stopped = handle.current!.stopAndSend();
  });
  expect(stopped).toBe(true);
  expect(changes).toEqual([{ id: "p-offscreen", edit: { op: "steer" } }]);

  let didPull = false;
  await act(async () => {
    didPull = handle.current!.pullAllToComposer();
  });
  await settle();
  expect(didPull).toBe(true);
  expect(pulled).toEqual([[{ id: "p-offscreen", text: "offscreen follow-up" }]]);
});
