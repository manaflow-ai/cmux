import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "../model";
import type { ComposerAttachment } from "../attachments";
import { translate } from "../i18n";
import { PresentationContext } from "./presentationContextModel";
import { TurnActionsContext, type TurnActions } from "./turnActions";
import { UserBubble } from "./UserBubble";
import { PromptActions } from "./MessageActions";
import { attachmentRetry } from "../../../pages/shared/attachmentRetry";
import { settleReact } from "../../../../test/support/domTeardown";
import { resendsAttachments, restoreInline } from "../inlinePrompt";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
  });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "localStorage",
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
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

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
});

// Exercise the Messages host as well as the transcript: resend is menu-only in both.
async function render(
  row: AcpmuxRow,
  actions: TurnActions = {},
  presentation: "messages" | "transcript" = "messages",
): Promise<HTMLElement> {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <PresentationContext.Provider value={presentation}>
        <TurnActionsContext.Provider value={actions}>
          <UserBubble row={row} text={row.text ?? ""} />
        </TurnActionsContext.Provider>
      </PresentationContext.Provider>,
    );
  });
  return container;
}

const image = { id: "image-1", mimeType: "image/png", name: "screenshot.png" };
const baseRow = (): AcpmuxRow => ({
  id: "user-1",
  version: 1,
  kind: "user",
  at: Date.now() - 10_000,
  images: [image],
});

test("an image-only prompt keeps slow delivery feedback without an empty bubble", async () => {
  const row: AcpmuxRow = {
    ...baseRow(),
    delivery: {
      state: "sending",
      slow: true,
      promptId: "prompt-1",
      sessionId: "session-1",
      sentAt: Date.now() - 10_000,
    },
  };
  const container = await render(row);

  expect(container.querySelector(".cv-user__bubble")).toBeNull();
  // Its one pending state sits in the footer's time slot, not on an empty line of its own.
  expect(container.querySelector(".cv-user__bubble-wrap.is-empty")).toBeNull();
  expect(container.querySelectorAll(".cv-user__pending-state").length).toBe(1);
  expect(container.querySelector(".cv-user__pending-state")?.getAttribute("aria-label")).toBe(
    translate("prompt.delivery.sending"),
  );
  expect(container.querySelector(".cv-user__actions")).not.toBeNull();
  expect(container.querySelector(`button[aria-label="${translate("turn.retry")}"]`)).toBeNull();
});

test("a delivered image-only prompt keeps copy and fork actions with resend in the menu", async () => {
  const row = baseRow();
  const actions: TurnActions = {
    retry: () => {},
    fork: () => {},
    forkSeq: 7,
    promptTurns: new Map([[row.id, 7]]),
  };
  const container = await render(row, actions);

  expect(container.querySelector(".cv-user__bubble")).toBeNull();
  expect(container.querySelector(".cv-user__actions")).not.toBeNull();
  for (const label of ["turn.copy", "turn.fork"] as const)
    expect(container.querySelector(`button[aria-label="${translate(label)}"]`)).not.toBeNull();
  expect(container.querySelector(".cv-user__versions")).toBeNull();
  expect(container.querySelector(".cv-message-retry")).toBeNull();
  expect(resendsAttachments(row)).toBe(true);
});

test("an inline attachment-only prompt keeps its media strip and footer", async () => {
  const row: AcpmuxRow = {
    ...baseRow(),
    images: undefined,
    inlineParts: [{ kind: "file", name: "notes.txt", mimeType: "text/plain", size: 12 }],
  };
  const container = await render(row, { retry: () => {} });

  expect(container.querySelector(".cv-user__inline-strip")).not.toBeNull();
  expect(container.querySelector(".cv-user__inline-file")).not.toBeNull();
  expect(container.querySelector(".cv-user__actions")).not.toBeNull();
});

// Send and replay record an attachment-only prompt in both shapes: its `images` (or retained
// files) and its `inlineParts`. Each attachment draws once, by one path.
const drawnImages = (container: HTMLElement) =>
  container.querySelectorAll(".cv-user__image, .cv-user__image-placeholder, .cv-user__image-failed").length;
const drawnFiles = (container: HTMLElement) => container.querySelectorAll(".acpmux-file-chip").length;

test("an image-only prompt recorded with images and inline parts draws its image once", async () => {
  const sent = { ...image, src: "data:image/png;base64,iVBORw0KGgo=" };
  const row: AcpmuxRow = {
    ...baseRow(),
    images: [sent],
    inlineParts: [{ kind: "image", ...sent }],
  };
  const container = await render(row);

  expect(drawnImages(container)).toBe(1);
  expect(drawnFiles(container)).toBe(0);
});

test("a file-only prompt recorded with retained files and inline parts draws its file once", async () => {
  const file = { name: "notes.pdf", mimeType: "application/pdf", size: 12 };
  const row: AcpmuxRow = {
    ...baseRow(),
    images: undefined,
    retryAttachments: [{ id: "file-1", kind: "link", ...file }],
    inlineParts: [{ kind: "file", ...file }],
  };
  const container = await render(row);

  expect(drawnFiles(container)).toBe(1);
  expect(drawnImages(container)).toBe(0);
});

test("an attachment-only prompt draws a legacy image its inline parts do not record", async () => {
  const sent = { ...image, src: "data:image/png;base64,iVBORw0KGgo=" };
  const row: AcpmuxRow = {
    ...baseRow(),
    images: [sent],
    inlineParts: [{ kind: "file", name: "notes.pdf", mimeType: "application/pdf", size: 12 }],
  };
  const container = await render(row);

  expect(drawnImages(container)).toBe(1);
  expect(drawnFiles(container)).toBe(1);
});

test("the Messages view's prompt actions keep attachment resend out of the inline rail", async () => {
  const row: AcpmuxRow = {
    ...baseRow(),
    images: undefined,
    retryAttachments: [{ id: "attachment", kind: "image", name: "a.png", mimeType: "image/png", size: 1 }],
  };
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <PresentationContext.Provider value="messages">
        <TurnActionsContext.Provider value={{ retry: () => {} }}>
          <PromptActions row={row} text="" />
        </TurnActionsContext.Provider>
      </PresentationContext.Provider>,
    );
  });
  expect(container.querySelector(`button[aria-label="${translate("turn.retry")}"]`)).toBeNull();
  expect(container.querySelector(`button[aria-label="${translate("turn.copy")}"]`)).not.toBeNull();
  expect(resendsAttachments(row)).toBe(true);
});

test("an image-only prompt still hides retry while its send is pending", async () => {
  const row: AcpmuxRow = {
    ...baseRow(),
    pending: true,
    delivery: {
      state: "sending",
      promptId: "prompt-1",
      sessionId: "session-1",
      sentAt: Date.now() - 10_000,
    },
  };
  const container = await render(row, { retry: () => {} });

  expect(container.querySelector(".cv-user__pending-state")).not.toBeNull();
  expect(container.querySelector(`button[aria-label="${translate("turn.retry")}"]`)).toBeNull();
});

// Leo, 2026-11-24: "yeah we prev had it for both my sent messages and the agent". A sent prompt's
// footer keeps its time, shown on hover, its full date in its title.
test("a sent prompt's footer keeps its hover time with the full date in its title", async () => {
  const at = Date.UTC(2026, 10, 24, 6, 15);
  const container = await render({ ...baseRow(), images: undefined, text: "ship it", at }, {}, "transcript");
  const time = container.querySelector<HTMLTimeElement>(".cv-user__actions time.cv-user__time");
  expect(time).not.toBeNull();
  expect(time!.dateTime).toBe(new Date(at).toISOString());
  expect(time!.title).toContain("2026");
  expect(time!.title).toMatch(/Nov 24, 2026/);
});

for (const kind of ["image", "document", "audio", "text", "pasted", "link"] as const) {
  test(`a retained ${kind} attachment keeps its footer and remains resendable without inline Retry`, async () => {
    const attachment: ComposerAttachment = {
      id: "attachment",
      kind,
      name: "attachment",
      mimeType: "text/plain",
      size: 1,
    };
    const row: AcpmuxRow = { ...baseRow(), images: undefined, retryAttachments: [attachment] };
    const container = await render(row, { retry: () => {} });
    expect(container.querySelector(".cv-user__actions")).not.toBeNull();
    expect(container.querySelector(`button[aria-label="${translate("turn.copy")}"]`)).not.toBeNull();
    expect(container.querySelector(".cv-message-retry")).toBeNull();
    expect(resendsAttachments(row)).toBe(true);
  });
}

// After a reload or reconnect the attachments this page kept are gone: Retry rebuilds them from the
// row's recorded parts, and one it cannot rebuild hides Retry rather than send the prompt without it.
for (const kind of ["document", "audio"] as const) {
  test(`a recorded ${kind}-only prompt with nothing kept to resend offers no retry`, async () => {
    const row: AcpmuxRow = {
      ...baseRow(),
      images: undefined,
      inlineParts: [{ kind, name: `attachment.${kind === "audio" ? "mp3" : "pdf"}`, mimeType: "application/pdf" }],
    };
    const container = await render(row, { retry: () => {} });
    expect(container.querySelector(".cv-user__actions")).not.toBeNull();
    expect(container.querySelector(`button[aria-label="${translate("turn.copy")}"]`)).not.toBeNull();
    expect(container.querySelector(`button[aria-label="${translate("turn.retry")}"]`)).toBeNull();
    expect(resendsAttachments(row)).toBe(false);
  });
}

test("a recorded file-only prompt with no path or text offers no retry", async () => {
  const row: AcpmuxRow = {
    ...baseRow(),
    images: undefined,
    inlineParts: [{ kind: "file", name: "notes.txt", mimeType: "text/plain", size: 12 }],
  };
  const container = await render(row, { retry: () => {} });
  expect(container.querySelector(`button[aria-label="${translate("turn.retry")}"]`)).toBeNull();
});

for (const [label, part] of [
  ["linked file", { kind: "file", name: "notes.pdf", mimeType: "application/pdf", uri: "file:///tmp/notes.pdf" }],
  ["inline text file", { kind: "file", name: "notes.txt", mimeType: "text/plain", text: "hello" }],
  ["paste", { kind: "pasted", name: "Pasted text", text: "hello" }],
  ["image", { kind: "image", ...image }],
] as const) {
  test(`a recorded ${label}-only prompt restores its content while resend stays in the menu`, async () => {
    const row: AcpmuxRow = { ...baseRow(), text: "", images: undefined, inlineParts: [part] };
    const container = await render(row, { retry: () => {} });
    expect(container.querySelector(".cv-message-retry")).toBeNull();
    expect(resendsAttachments(row)).toBe(true);
    const restored = await restoreInline(row, "", async () => ({ mimeType: "image/png", data: "YQ==" }));
    if (part.kind === "file" && "text" in part) {
      expect(restored.input).toBe(part.text);
      expect(restored.attachments).toEqual([]);
    } else {
      expect(restored.attachments).toHaveLength(1);
      expect(restored.attachments[0]?.name).toBe(part.name);
    }
  });
}

// Leo, 2026-11-06: "why does it not retry this? The screenshots, or whatever, or any sort of
// attachment when it fails, like you can't simply just do nothing about it."
const PNG =
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
/// Yields macrotasks (the tries again wait 0 ms here) until `check` holds, or fails after 200.
const until = async (check: () => boolean) => {
  for (let turn = 0; turn < 200 && !check(); turn++)
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  expect(check()).toBe(true);
};

test("a sent screenshot whose read fails for a moment is read again on its own and draws", async () => {
  attachmentRetry.delaysMs = [0, 0, 0];
  let reads = 0;
  const promptImage = async () => {
    reads += 1;
    if (reads < 3) throw new Error("socket closed");
    return PNG;
  };
  const container = await render({ ...baseRow(), images: [{ ...image, id: "retry-moment" }] }, { promptImage });
  await until(() => container.querySelector("img.cv-user__image") !== null);
  expect(reads).toBe(3);
  expect(container.querySelector("img.cv-user__image")?.getAttribute("src")).toBe(PNG);
});

test("a sent screenshot that still fails says so with Retry, and Retry draws it", async () => {
  attachmentRetry.delaysMs = [0, 0, 0];
  let failing = true;
  let reads = 0;
  const promptImage = async () => {
    reads += 1;
    if (failing) throw new Error("socket closed");
    return PNG;
  };
  const container = await render({ ...baseRow(), images: [{ ...image, id: "retry-button" }] }, { promptImage });
  await until(() => container.querySelector(".cv-user__image-failed") !== null);
  expect(reads).toBe(4);
  // Never nothing: the slot says it failed and offers Retry.
  expect(container.querySelector(".cv-user__image-failed")).not.toBeNull();
  const retry = container.querySelector<HTMLButtonElement>(
    `.cv-user__image-failed button[aria-label="${translate("composer.retryAttachment")}"]`,
  );
  expect(retry).not.toBeNull();
  failing = false;
  await act(async () => retry!.click());
  await until(() => container.querySelector("img.cv-user__image") !== null);
  expect(container.querySelector("img.cv-user__image")?.getAttribute("src")).toBe(PNG);
  expect(container.querySelector(".cv-user__image-failed")).toBeNull();
});

for (const presentation of ["messages", "transcript"] as const)
  test(`${presentation}: ordinary prompt actions have no inline resend or model picker`, async () => {
    const row = { ...baseRow(), images: undefined, text: "Review the changes" };
    const container = await render(
      row,
      {
        retry: () => {},
        retryWith: {
          models: [
            { id: "one", name: "One" },
            { id: "two", name: "Two" },
          ],
          retry: () => {},
        },
      },
      presentation,
    );
    expect(container.querySelector(".cv-user__bubble")?.textContent).toContain(row.text);
    expect(container.querySelector(".cv-user__text")?.classList.contains("selectable")).toBe(true);
    expect(container.querySelector(".cv-user__typed")?.textContent).toContain(row.text);
    expect(container.querySelector(`button[aria-label="${translate("turn.copy")}"]`)).not.toBeNull();
    expect(container.querySelector(`button[aria-label="${translate("turn.retry")}"]`)).toBeNull();
    expect(container.querySelector(".cv-message-retry")).toBeNull();
    expect(container.querySelector('[aria-haspopup="menu"]')).toBeNull();
  });

// Prompt version switcher (< n/m > pill and spinner) was removed: prompts never render
// .cv-user__versions or pin the footer permanently visible via .cv-user__actions--versions.
test("a prompt does not render a version switcher pill, spinner, or pinned footer", async () => {
  const row: AcpmuxRow = { ...baseRow(), text: "Now cover it with two tests", images: undefined };
  const actions: TurnActions = Object.assign({} as TurnActions, {
    branches: {
      of: new Map([[row.id, { index: 1, sessions: ["parent", "fork-1", "fork-2"] }]]),
      running: new Set(["fork-1"]),
      open: () => {},
    },
  });
  const container = await render(row, actions);
  expect({
    switchers: container.querySelectorAll(".cv-user__versions").length,
    counts: container.querySelectorAll(".cv-user__version-count").length,
    pinnedFooters: container.querySelectorAll(".cv-user__actions--versions").length,
  }).toEqual({ switchers: 0, counts: 0, pinnedFooters: 0 });
});
