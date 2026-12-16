// Regression tests for queued follow-up attachment rendering and end-to-end preservation (#76879):
// pasted/dropped local image files, inline base64 images, stand-in attaching images, oversized
// original links, Strip vs Inline attachment modes, non-image file attachments, and edit/restore.
import { afterEach, expect, test } from "bun:test";
import { act, createRef, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ComposerQueue, type ComposerQueueHandle } from "./ComposerQueue";
import { shownText } from "./composerQueueModel";
import { queuedInlineParts } from "./direct/queue";
import { queuedPromptRestore } from "./conversation/queuedMessages";
import { setChipHost } from "./chips/host";
import { inlineToken, type ComposerAttachment } from "./attachments";
import { startingQueueEntry } from "./startingSends";
import { heldQueueRows } from "./trustHeld";
import type { QueueEdit, QueuedPrompt } from "./model";
import { settleReact } from "../../../test/support/domTeardown";
import { actTurn, until } from "../../../test/support/until";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

const PNG_DATA = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const PNG_URL = `data:image/png;base64,${PNG_DATA}`;

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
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
  setChipHost(undefined);
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  root = undefined;
  await new Promise((resolve) => setTimeout(resolve, 0));
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const t = (key: string) => key;

async function renderQueue(
  entries: readonly QueuedPrompt[],
  extra: Partial<Parameters<typeof ComposerQueue>[0]> = {},
): Promise<HTMLElement> {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <ComposerQueue
        queue={[...entries]}
        chat="chat-1"
        t={t}
        onChange={async () => true}
        onRemove={async () => true}
        {...extra}
      />,
    );
  });
  return container;
}

test("image-only queued follow-up with a pasted local linked image loads and renders its thumbnail instead of a blank strip", async () => {
  const loaded: string[] = [];
  setChipHost(async (method, params) => {
    if (method === "image.load" && typeof params.src === "string") {
      loaded.push(params.src);
      return { src: PNG_URL };
    }
    return undefined;
  });

  const entry: QueuedPrompt = {
    id: "q-linked-img",
    prompt: "",
    inlineParts: [
      {
        kind: "file",
        attachmentId: "att-1",
        name: "Screenshot 2026-12-07.png",
        mimeType: "image/png",
        size: 1024,
        uri: "file:///Users/austin/Desktop/Screenshot%202026-12-07.png",
        placed: true,
      },
    ],
  };

  const container = await renderQueue([entry]);
  await until(() => container.querySelector<HTMLImageElement>(".acpmux-queued-image img")?.src === PNG_URL);

  const row = container.querySelector<HTMLElement>('.acpmux-queued[data-prompt-id="q-linked-img"]')!;
  expect(row.hasAttribute("data-media-only")).toBe(true);
  expect(loaded).toEqual(["/Users/austin/Desktop/Screenshot 2026-12-07.png"]);
  const img = row.querySelector<HTMLImageElement>(".acpmux-queued-image img");
  expect(img?.src).toBe(PNG_URL);
});

test("linked image in a Cloud/remote chat or missing file falls back to a visible image chip instead of a blank tile", async () => {
  setChipHost(async () => undefined);

  const entry: QueuedPrompt = {
    id: "q-remote-img",
    prompt: "",
    inlineParts: [
      {
        kind: "file",
        attachmentId: "att-remote",
        name: "remote-capture.png",
        mimeType: "image/png",
        size: 2048,
        uri: "file:///workspace/remote-capture.png",
        placed: true,
      },
    ],
  };

  const container = await renderQueue([entry]);
  await until(() => container.querySelector(".acpmux-queued-file") !== null);

  const chip = container.querySelector<HTMLElement>(".acpmux-queued-file")!;
  expect(chip.dataset.attachmentKind).toBe("image");
  expect(chip.textContent).toContain("remote-capture.png");
});

test("stand-in attaching image (relative path while uploading) renders a visible image chip immediately", async () => {
  const entry: QueuedPrompt = {
    id: "q-standin",
    prompt: "",
    sending: true,
    inlineParts: [
      {
        kind: "file",
        attachmentId: "standin-1",
        name: "image.png",
        mimeType: "image/png",
        uri: "file://image.png",
        placed: true,
      },
    ],
  };

  const container = await renderQueue([entry]);
  const chip = container.querySelector<HTMLElement>(".acpmux-queued-file");
  expect(chip?.dataset.attachmentKind).toBe("image");
  expect(chip?.textContent).toContain("image.png");
  expect(container.querySelector(".acpmux-queued")?.hasAttribute("data-media-only")).toBe(true);
});

test("Strip-mode linked image hides the agent file note and shows the image thumbnail", async () => {
  setChipHost(async (method) => (method === "image.load" ? { src: PNG_URL } : undefined));

  const stripLink: ComposerAttachment = {
    id: "link:/tmp/pasted.png",
    kind: "link",
    name: "pasted.png",
    mimeType: "image/png",
    size: 512,
    path: "/tmp/pasted.png",
  };
  const inlineParts = queuedInlineParts([stripLink]);
  expect(inlineParts).toEqual([
    expect.objectContaining({
      kind: "file",
      name: "pasted.png",
      mimeType: "image/png",
      uri: "file:///tmp/pasted.png",
    }),
  ]);

  const entry: QueuedPrompt = {
    id: "q-strip-img",
    prompt: "Attached file: pasted.png (image/png, 512 bytes). Read the linked file with your tools.",
    inlineParts,
  };
  expect(shownText(entry, t)).toBe("");

  const container = await renderQueue([entry]);
  await until(() => container.querySelector<HTMLImageElement>(".acpmux-queued-image img")?.src === PNG_URL);
  const row = container.querySelector<HTMLElement>('.acpmux-queued[data-prompt-id="q-strip-img"]')!;
  expect(row.hasAttribute("data-media-only")).toBe(true);
  expect(row.querySelector(".acpmux-queued-clamp")?.textContent?.trim()).toBe("");
});

test("non-image file, PDF, and audio attachments render compact chips in queued follow-ups", async () => {
  const entry: QueuedPrompt = {
    id: "q-files",
    prompt: "Check these",
    inlineParts: [
      { kind: "text", text: "Check these" },
      { kind: "file", name: "spec.pdf", mimeType: "application/pdf", uri: "file:///tmp/spec.pdf", placed: true },
      { kind: "document", name: "report.pdf", mimeType: "application/pdf", size: 4096 },
      { kind: "audio", name: "voice.m4a", mimeType: "audio/mp4", size: 8192 },
    ],
  };

  const container = await renderQueue([entry]);
  const row = container.querySelector<HTMLElement>('.acpmux-queued[data-prompt-id="q-files"]')!;
  expect(row.hasAttribute("data-media-only")).toBe(false);
  const chips = [...row.querySelectorAll<HTMLElement>(".acpmux-queued-file")];
  expect(chips.map((chip) => chip.textContent)).toEqual(["spec.pdf", "report.pdf", "voice.m4a"]);
});

test("cancel-edit and pull-all preserve both inline base64 images and linked images / file attachments", async () => {
  const restoredCalls: Array<{ id: string; text: string; attachments: ComposerAttachment[] }> = [];
  const entry: QueuedPrompt = {
    id: "q-mixed",
    prompt: "Compare  and ",
    images: [{ id: "sha-inline", mimeType: "image/png", name: "clipboard.png", src: PNG_URL }],
    inlineParts: [
      { kind: "text", text: "Compare " },
      {
        kind: "image",
        id: "sha-inline",
        attachmentId: "img-1",
        mimeType: "image/png",
        name: "clipboard.png",
        placed: true,
      },
      { kind: "text", text: " and " },
      {
        kind: "file",
        attachmentId: "link-1",
        name: "disk.png",
        mimeType: "image/png",
        size: 900,
        uri: "file:///Users/austin/Desktop/disk.png",
        placed: true,
      },
    ],
  };

  const restored = await queuedPromptRestore(entry);
  expect(restored.text).toBe(`Compare ${inlineToken("img-1")} and ${inlineToken("link-1")}`);
  expect(restored.attachments).toEqual([
    expect.objectContaining({ id: "img-1", kind: "image", inline: true, name: "clipboard.png", data: PNG_DATA }),
    expect.objectContaining({
      id: "link-1",
      kind: "link",
      inline: true,
      name: "disk.png",
      path: "/Users/austin/Desktop/disk.png",
    }),
  ]);

  const handle = createRef<ComposerQueueHandle>();
  await renderQueue([entry], {
    handle,
    onPullAll: async (items) => {
      restoredCalls.push(...items);
      return items.map(() => true);
    },
  });

  await act(async () => {
    expect(handle.current?.pullAllToComposer()).toBe(true);
    await actTurn();
  });
  expect(restoredCalls).toHaveLength(1);
  expect(restoredCalls[0]!.attachments).toHaveLength(2);
  expect(restoredCalls[0]!.attachments[1]).toMatchObject({
    kind: "link",
    path: "/Users/austin/Desktop/disk.png",
  });
});

test("startingQueueEntry and heldQueueRows carry inlineParts for linked images and strip raw inline tokens", () => {
  const link: ComposerAttachment = {
    id: "att-local-1",
    kind: "link",
    inline: true,
    name: "shot.png",
    mimeType: "image/png",
    size: 400,
    path: "/Users/austin/Desktop/shot.png",
  };
  const starting = startingQueueEntry({
    id: "s-1",
    text: inlineToken(link.id),
    attachments: [link],
  });
  expect(starting.prompt).toBe("");
  expect(starting.inlineParts).toEqual([
    expect.objectContaining({ kind: "file", name: "shot.png", uri: "file:///Users/austin/Desktop/shot.png" }),
  ]);

  const [held] = heldQueueRows(
    [
      {
        id: "h-1",
        chat: "chat-1",
        cwd: "/tmp",
        text: inlineToken(link.id),
        attachments: [link],
        ticket: Promise.resolve(undefined),
      },
    ],
    "chat-1",
    "/tmp",
  );
  expect(held?.prompt).toBe("");
  expect(held?.inlineParts).toEqual([
    expect.objectContaining({ kind: "file", name: "shot.png", uri: "file:///Users/austin/Desktop/shot.png" }),
  ]);
});

test("inline edit on an image-only queued prompt allows removing one of two images with empty text", async () => {
  const edits: Array<{ id: string; edit: QueueEdit }> = [];
  const entry: QueuedPrompt = {
    id: "q-two-imgs",
    prompt: "",
    images: [
      { id: "img-a", mimeType: "image/png", name: "a.png", src: PNG_URL },
      { id: "img-b", mimeType: "image/png", name: "b.png", src: PNG_URL },
    ],
  };

  const container = await renderQueue([entry], {
    onChange: async (id, edit) => {
      edits.push({ id, edit });
      return true;
    },
  });

  const row = container.querySelector<HTMLElement>('.acpmux-queued[data-prompt-id="q-two-imgs"]')!;
  await act(async () => {
    row.focus();
    row.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  });
  const removes = [...container.querySelectorAll<HTMLButtonElement>(".acpmux-queued-image-remove")];
  expect(removes).toHaveLength(2);
  await act(async () => {
    removes[0]!.click();
  });
  const textarea = container.querySelector<HTMLTextAreaElement>(".acpmux-queued-edit")!;
  await act(async () => {
    textarea.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  });
  expect(edits).toEqual([{ id: "q-two-imgs", edit: { op: "update", text: "", images: ["img-b"] } }]);
});

test("a strip-mode text file cannot replace the question when a queued prompt is restored", async () => {
  const file: ComposerAttachment = {
    id: "file-1",
    kind: "text",
    name: "sample.txt",
    mimeType: "text/plain",
    size: 5,
    text: "hello",
  };
  const inlineParts = queuedInlineParts([file]);
  const body = inlineParts?.[0];
  if (body?.kind !== "file" || !body.text) throw new Error("expected text file metadata");
  const prompt = `What does this mean?\n\n${body.text}`;
  const restored = await queuedPromptRestore({ id: "q-text-file", prompt, inlineParts });
  expect(restored.text).toBe(prompt);
});

test("pull-all leaves unrecoverable document and audio rows queued while restoring complete rows", async () => {
  const entries: QueuedPrompt[] = [
    {
      id: "q-pdf",
      prompt: "Read this",
      inlineParts: [{ kind: "document", name: "report.pdf", mimeType: "application/pdf", size: 4096 }],
    },
    { id: "q-text", prompt: "Keep these words" },
    {
      id: "q-audio",
      prompt: "Listen",
      inlineParts: [{ kind: "audio", name: "voice.m4a", mimeType: "audio/mp4", size: 8192 }],
    },
  ];
  const handle = createRef<ComposerQueueHandle>();
  const pulled: string[] = [];
  const edited: string[] = [];
  const container = await renderQueue(entries, {
    handle,
    onCancelEdit: async (id) => {
      edited.push(id);
      return true;
    },
    onPullAll: async (items) => {
      pulled.push(...items.map((item) => item.id));
      return items.map(() => true);
    },
  });
  await act(async () => {
    container.querySelector<HTMLButtonElement>('[data-prompt-id="q-pdf"] [data-action="cancel-edit"]')!.click();
    await actTurn();
  });
  expect(edited).toEqual([]);
  await act(async () => {
    expect(handle.current?.pullAllToComposer()).toBe(true);
    await actTurn();
  });
  expect(pulled).toEqual(["q-text"]);
  expect(container.querySelector('[data-prompt-id="q-pdf"]')).not.toBeNull();
  expect(container.querySelector('[data-prompt-id="q-audio"]')).not.toBeNull();
});

test("a pane-held document restores from its original draft instead of its byte-free summary", async () => {
  const attachment: ComposerAttachment = {
    id: "doc",
    kind: "document",
    name: "report.pdf",
    mimeType: "application/pdf",
    size: 4,
    data: "JVBERg==",
  };
  const entry: QueuedPrompt = {
    id: "q-local",
    prompt: "Read this",
    inlineParts: queuedInlineParts([attachment]),
  };
  const handle = createRef<ComposerQueueHandle>();
  const pulled: ComposerAttachment[][] = [];
  await renderQueue([entry], {
    handle,
    readLocalDraft: (id) => (id === entry.id ? { text: entry.prompt, attachments: [attachment] } : undefined),
    onPullAll: async (items) => {
      pulled.push(...items.map((item) => item.attachments));
      return items.map(() => true);
    },
  });
  await act(async () => {
    expect(handle.current?.pullAllToComposer()).toBe(true);
    await actTurn();
  });
  expect(pulled).toEqual([[attachment]]);
});

test("a listing can neither open an editor nor replace a queued prompt on pull", async () => {
  const handle = createRef<ComposerQueueHandle>();
  const edited: string[] = [];
  const pulled: string[] = [];
  const container = await renderQueue(
    [
      { id: "q-cut", prompt: "a".repeat(200) + "…", previewOnly: true },
      { id: "q-flat", prompt: "first second", previewOnly: true },
      { id: "q-ready", prompt: "first\n  second" },
    ],
    {
      handle,
      onCancelEdit: async (id) => {
        edited.push(id);
        return true;
      },
      onPullAll: async (items) => {
        pulled.push(...items.map((item) => item.text));
        return items.map(() => true);
      },
    },
  );
  const row = container.querySelector<HTMLElement>('[data-prompt-id="q-cut"]')!;
  const button = row.querySelector<HTMLButtonElement>('[data-action="cancel-edit"]')!;
  expect(button.disabled).toBe(true);
  await act(async () => {
    button.click();
    row.dispatchEvent(new row.ownerDocument.defaultView!.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    await actTurn();
  });
  expect(edited).toEqual([]);
  expect(row.querySelector("textarea")).toBeNull();
  await act(async () => {
    expect(handle.current?.pullAllToComposer()).toBe(true);
    await actTurn();
  });
  expect(pulled).toEqual(["first\n  second"]);
  expect(container.querySelector('[data-prompt-id="q-flat"]')).not.toBeNull();
});

test("restarting effects keeps complete prompts editable and eligible for Arrow Up", async () => {
  const container = installDom();
  const handle = createRef<ComposerQueueHandle>();
  const actions: string[] = [];
  await act(async () => {
    root = createRoot(container);
    root.render(
      <StrictMode>
        <ComposerQueue
          handle={handle}
          chat="chat-1"
          queue={[{ id: "q-1", prompt: "full text" }]}
          t={t}
          onCancelEdit={async () => {
            actions.push("edit");
            return false;
          }}
          onPullAll={async () => {
            actions.push("pull");
            return [false];
          }}
        />
      </StrictMode>,
    );
  });
  await act(async () => {
    container.querySelector<HTMLButtonElement>('[data-action="cancel-edit"]')!.click();
    await actTurn();
  });
  await act(async () => {
    handle.current?.pullAllToComposer();
    await actTurn();
  });
  expect(actions).toEqual(["edit", "pull"]);
});

for (const previewOnly of [true, false]) {
  test(`a refreshed row preserves an edit already in progress (preview=${previewOnly})`, async () => {
    const container = installDom();
    const updates: QueueEdit[] = [];
    const lost: string[] = [];
    const draw = async (entry: QueuedPrompt) => {
      await act(async () => {
        root ??= createRoot(container);
        root.render(
          <ComposerQueue
            chat="chat-1"
            queue={[entry]}
            t={t}
            onChange={async (_, edit) => {
              updates.push(edit);
              return true;
            }}
            onLost={(text) => lost.push(text)}
          />,
        );
      });
    };
    const view = container.ownerDocument.defaultView!;
    const enter = (node: Element) =>
      node.dispatchEvent(new view.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    await draw({ id: "same", prompt: "before" });
    await act(async () => {
      enter(container.querySelector('[data-prompt-id="same"]')!);
    });
    const editor = container.querySelector("textarea")!;
    await act(async () => {
      editor.value = "my changes";
      editor.dispatchEvent(new view.InputEvent("input", { bubbles: true }));
    });
    await draw({ id: "same", prompt: "newer text", ...(previewOnly ? { previewOnly: true as const } : {}) });
    await act(async () => {
      enter(editor);
      await actTurn();
    });
    expect(updates).toEqual([]);
    expect(lost).toEqual(["my changes"]);
  });
}

for (const action of ["edit", "pull"]) {
  for (const change of ["replace image", "change file", "same content"]) {
    test(`${action} rechecks attachments after reading a queued image: ${change}`, async () => {
      const container = installDom();
      const handle = createRef<ComposerQueueHandle>();
      const returned: string[] = [];
      let release!: (src: string) => void;
      const pending = new Promise<string>((resolve) => {
        release = resolve;
      });
      const image = { id: "img-a", mimeType: "image/png", name: "a.png" };
      const other = { id: "other", prompt: "Unaffected" };
      const draw = async (refresh: boolean) => {
        const entry: QueuedPrompt = {
          id: "waiting",
          prompt: "Read this",
          images: [{ ...image, id: refresh && change === "replace image" ? "img-b" : image.id }],
          inlineParts: [
            {
              kind: "file",
              name: "report.txt",
              uri: refresh && change === "change file" ? "file:///new/report.txt" : "file:///old/report.txt",
              mimeType: "text/plain",
              size: 8,
            },
          ],
        };
        await act(async () => {
          root ??= createRoot(container);
          root.render(
            <ComposerQueue
              handle={handle}
              chat="chat-1"
              queue={[entry, other]}
              t={t}
              readImage={() => pending}
              onCancelEdit={async (id) => {
                returned.push(id);
                return false;
              }}
              onPullAll={async (items) => {
                returned.push(...items.map((item) => item.id));
                return items.map(() => false);
              }}
            />,
          );
        });
      };
      await draw(false);
      await act(async () => {
        if (action === "edit") {
          container.querySelector<HTMLButtonElement>('[data-prompt-id="waiting"] [data-action="cancel-edit"]')!.click();
        } else {
          expect(handle.current?.pullAllToComposer()).toBe(true);
        }
        await actTurn();
      });
      expect(returned).toEqual([]);
      await draw(true);
      await act(async () => {
        release(PNG_URL);
        await actTurn();
      });
      expect(returned).toEqual([
        ...(change === "same content" ? ["waiting"] : []),
        ...(action === "pull" ? ["other"] : []),
      ]);
    });
  }
}
