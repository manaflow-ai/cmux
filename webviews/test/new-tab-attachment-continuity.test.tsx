// Sending an attachment from the New Tab page turns the page into the Agent GUI chat: the
// attachment must stay drawn continuously with no placeholder flash, no fade-in from opacity 0,
// no duplicate host image read, and no remount when acpmux echoes the prompt under its content hash.
import { afterAll, beforeEach, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import type { SwitchPort } from "../src/agent-session/acpmux/harnessSwitch";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  customElements: dom.window.customElements,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (
    /^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|PointerEvent|MouseEvent|FocusEvent)/.test(key) &&
    !(key in scope)
  )
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { AttachmentStrip } = await import("../src/agent-session/acpmux/composer/attachmentIntake");
const { VideoAttachmentTile } = await import("../src/agent-session/acpmux/composer/VideoAttachmentTile");
const { localImagePreview } = await import("../src/agent-session/acpmux/composer/imagePool");
const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
const { clearImageEntries, keepSentImage, primeSentImages, withSentShapes } =
  await import("../src/agent-session/acpmux/conversation/imageEntries");
const { UserBubble } = await import("../src/agent-session/acpmux/conversation/UserBubble");
const { TurnActionsContext } = await import("../src/agent-session/acpmux/conversation/turnActions");
const { ImageViewerContext } = await import("../src/agent-session/acpmux/conversation/imageViewerContext");
const { HarnessSwitch, applySwitch } = await import("../src/agent-session/acpmux/harnessSwitch");
const { inlineToken } = await import("../src/agent-session/acpmux/attachments");

const emptySnapshot = (): AcpmuxSnapshot => ({
  type: "snapshot",
  protocolVersion: 1,
  connection: "ready",
  sessions: [],
  rows: [],
  catalog: [],
  isWorking: false,
  queue: [],
  canLoadOlder: false,
  canFork: false,
  canHandoff: false,
  commands: [],
});
const { normalizePromptContentPart, recordedPromptParts } = await import("../src/agent-session/acpmux/inlinePrompt");

function pngBytes(width: number, height: number, salt = 0): Uint8Array {
  const bytes = new Uint8Array(40);
  bytes.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]);
  const view = new DataView(bytes.buffer);
  view.setUint32(16, width);
  view.setUint32(20, height);
  view.setUint32(36, salt);
  return bytes;
}

const b64 = (bytes: Uint8Array) => Buffer.from(bytes).toString("base64");
const dataUrl = (bytes: Uint8Array) => `data:image/png;base64,${b64(bytes)}`;

function pendingPort(): SwitchPort {
  return {
    turnRunning: () => false,
    shown: () => undefined,
    create: () => new Promise(() => {}),
    leave: () => undefined,
    open: () => new Promise(() => {}),
    send: () => new Promise(() => {}),
    setModel: async () => undefined,
    setMode: async () => undefined,
    setConfig: async () => undefined,
    discard: () => undefined,
    prewarm: () => undefined,
    prewarmSupported: () => false,
  };
}

function fireLoad(img: Element, width: number, height: number) {
  Object.defineProperty(img, "naturalWidth", { value: width, configurable: true });
  Object.defineProperty(img, "naturalHeight", { value: height, configurable: true });
  img.dispatchEvent(new dom.window.Event("load"));
}

const host = dom.window.document.getElementById("root")!;
const root = createRoot(host);

beforeEach(() => {
  clearImageEntries();
  setChipHost(undefined);
});

try {
  test("a dropped linked image sent from New Tab stays loaded on the first Agent GUI chat frame without reloading", async () => {
    const path = "/Users/you/Desktop/dropped-from-newtab.png";
    const thumb = { url: dataUrl(pngBytes(320, 200, 1)), width: 640, height: 400 };
    const attachment: ComposerAttachment = {
      id: "nt-drop-1",
      kind: "link",
      name: "dropped-from-newtab.png",
      mimeType: "image/png",
      size: 12345,
      path,
      [localImagePreview]: async () => thumb,
    };
    const hostLoads: string[] = [];
    setChipHost(async (method, params) => {
      if (method === "image.load") {
        hostLoads.push(String(params.src));
        return new Promise(() => {});
      }
      return undefined;
    });

    // 1. Staged on the New Tab page: preview loads and paints.
    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <AttachmentStrip attachments={[attachment]} onRemove={() => undefined} />
        </ImageViewerContext.Provider>,
      );
      for (let i = 0; i < 4; i++) await Promise.resolve();
    });
    const draftImg = host.querySelector<HTMLImageElement>(".acpmux-attachment img");
    expect(draftImg?.getAttribute("src")).toBe(thumb.url);
    await act(async () => fireLoad(draftImg!, 320, 200));

    // 2. Sent from New Tab: HarnessSwitch queues the prompt and New Tab swaps to Agent GUI chat.
    const sw = new HarnessSwitch();
    sw.connect(pendingPort());
    void sw.switchTo("claude", "/Users/you/project").catch(() => undefined);
    void sw.send(`${inlineToken(attachment.id)} look at this`, [attachment])?.catch(() => undefined);
    const row = applySwitch(emptySnapshot(), sw.view()).rows[0]!;

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={row} text={row.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    // Immediately on first commit: no placeholder, same preview src, no fade-from-0, sync decode, no IPC read.
    expect(host.querySelectorAll(".cv-user__image-placeholder").length).toBe(0);
    const sentImg = host.querySelector<HTMLImageElement>("img.cv-user__image");
    expect(sentImg?.getAttribute("src")).toBe(thumb.url);
    expect(sentImg?.classList.contains("cv-enter")).toBe(false);
    expect(sentImg?.getAttribute("decoding")).toBe("sync");
    expect(hostLoads).toEqual([]);
    sw.cancel();
  });

  test("a file-picker linked image sent from New Tab stays loaded on the first Agent GUI chat frame without a second host read", async () => {
    const path = "/Users/you/Desktop/picked-from-newtab.png";
    const src = dataUrl(pngBytes(400, 300, 2));
    const attachment: ComposerAttachment = {
      id: "nt-pick-1",
      kind: "link",
      name: "picked-from-newtab.png",
      mimeType: "image/png",
      size: 2048,
      path,
    };
    const hostLoads: string[] = [];
    setChipHost(async (method, params) => {
      if (method === "image.load") {
        hostLoads.push(String(params.src));
        return hostLoads.length === 1 ? { src } : new Promise(() => {});
      }
      return undefined;
    });

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <AttachmentStrip attachments={[attachment]} onRemove={() => undefined} />
        </ImageViewerContext.Provider>,
      );
      for (let i = 0; i < 4; i++) await Promise.resolve();
    });
    const draftImg = host.querySelector<HTMLImageElement>(".acpmux-attachment img");
    expect(draftImg?.getAttribute("src")).toBe(src);
    expect(hostLoads).toEqual([path]);
    await act(async () => fireLoad(draftImg!, 400, 300));

    const sw = new HarnessSwitch();
    sw.connect(pendingPort());
    void sw.switchTo("claude", "/Users/you/project").catch(() => undefined);
    void sw.send(`${inlineToken(attachment.id)} check this`, [attachment])?.catch(() => undefined);
    const row = applySwitch(emptySnapshot(), sw.view()).rows[0]!;

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={row} text={row.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    expect(host.querySelectorAll(".cv-user__image-placeholder").length).toBe(0);
    const sentImg = host.querySelector<HTMLImageElement>("img.cv-user__image");
    expect(sentImg?.getAttribute("src")).toBe(src);
    expect(sentImg?.classList.contains("cv-enter")).toBe(false);
    expect(sentImg?.getAttribute("decoding")).toBe("sync");
    expect(hostLoads).toEqual([path]);
    sw.cancel();
  });

  test("a dropped linked image sent before its worker thumbnail finishes reuses that worker job instead of calling image.load", async () => {
    const path = "/Users/you/Desktop/fast-send-newtab.png";
    const thumb = { url: dataUrl(pngBytes(320, 180, 3)), width: 640, height: 360 };
    const worker = Promise.withResolvers<typeof thumb>();
    const attachment: ComposerAttachment = {
      id: "nt-fast-1",
      kind: "link",
      name: "fast-send-newtab.png",
      mimeType: "image/png",
      size: 9999,
      path,
      [localImagePreview]: () => worker.promise,
    };
    const hostLoads: string[] = [];
    setChipHost(async (method, params) => {
      if (method === "image.load") {
        hostLoads.push(String(params.src));
        return undefined;
      }
      return undefined;
    });

    const sw = new HarnessSwitch();
    sw.connect(pendingPort());
    void sw.switchTo("claude", "/Users/you/project").catch(() => undefined);
    void sw.send(`${inlineToken(attachment.id)} fast`, [attachment])?.catch(() => undefined);
    const row = applySwitch(emptySnapshot(), sw.view()).rows[0]!;

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={row} text={row.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    await act(async () => {
      worker.resolve(thumb);
      for (let i = 0; i < 6; i++) await Promise.resolve();
    });

    const sentImg = host.querySelector<HTMLImageElement>("img.cv-user__image");
    expect(sentImg?.getAttribute("src")).toBe(thumb.url);
    expect(hostLoads).toEqual([]);
    sw.cancel();
  });

  test("a pasted embedded image sent from New Tab does not fade from opacity 0 and keeps the same <img> node across acpmux echo", async () => {
    const bytes = pngBytes(500, 300, 4);
    const data = b64(bytes);
    const src = dataUrl(bytes);
    const sha256 = createHash("sha256").update(bytes).digest("hex");
    const attachment: ComposerAttachment = {
      id: "composer-uuid-4",
      kind: "image",
      name: "Screenshot.png",
      mimeType: "image/png",
      size: bytes.length,
      data,
    };

    // 1. Drawn on New Tab page.
    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <AttachmentStrip attachments={[attachment]} onRemove={() => undefined} />
        </ImageViewerContext.Provider>,
      );
    });
    const draftImg = host.querySelector<HTMLImageElement>(".acpmux-attachment img");
    expect(draftImg).not.toBeNull();
    await act(async () => fireLoad(draftImg!, 500, 300));

    // 2. Sent from New Tab (inline placement) -> Agent GUI chat renders queuedSwitchRow.
    const sw = new HarnessSwitch();
    sw.connect(pendingPort());
    void sw.switchTo("claude", "/Users/you/project").catch(() => undefined);
    void sw.send(`${inlineToken(attachment.id)} explain this`, [attachment])?.catch(() => undefined);
    const queuedRow = applySwitch(emptySnapshot(), sw.view()).rows[0]!;

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={queuedRow} text={queuedRow.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    const firstImg = host.querySelector<HTMLImageElement>(".cv-user__inline-image img.cv-user__image");
    expect(firstImg?.getAttribute("src")).toBe(src);
    expect(firstImg?.classList.contains("cv-enter")).toBe(false);
    expect(firstImg?.getAttribute("decoding")).toBe("sync");

    // 3. acpmux echoes user_message naming the image by SHA-256 instead of the composer UUID.
    const echoedParts = recordedPromptParts(
      {
        inlineParts: [
          {
            kind: "image",
            id: sha256,
            mimeType: "image/png",
            name: "Screenshot.png",
            width: 500,
            height: 300,
            placed: true,
          },
          { kind: "text", text: " explain this" },
        ],
      },
      queuedRow.inlineParts,
    );
    const echoedRow = {
      ...queuedRow,
      version: queuedRow.version + 1,
      pending: false,
      queued: undefined,
      images: withSentShapes(
        [{ id: sha256, mimeType: "image/png", name: "Screenshot.png", width: 500, height: 300 }],
        queuedRow.images,
      ),
      inlineParts: echoedParts,
    };

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={echoedRow} text={echoedRow.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    const echoedImg = host.querySelector<HTMLImageElement>(".cv-user__inline-image img.cv-user__image");
    expect(echoedImg === firstImg).toBe(true);
    expect(echoedImg?.getAttribute("src")).toBe(src);
    expect(echoedImg?.classList.contains("cv-enter")).toBe(false);
    sw.cancel();
  });

  test("a video poster drawn on New Tab does not fade in again in the sent Agent GUI chat bubble", async () => {
    const poster = `data:image/jpeg;base64,${b64(pngBytes(320, 180, 5))}`;
    const video = { durationMs: 4200, width: 640, height: 360, poster, frames: [] };
    const attachment: ComposerAttachment = {
      id: "nt-video-1",
      kind: "link",
      name: "demo.mov",
      mimeType: "video/quicktime",
      size: 50000,
      path: "/Users/you/Desktop/demo.mov",
      video,
    };

    await act(async () => {
      root.render(
        <VideoAttachmentTile
          id={attachment.id}
          name={attachment.name}
          video={video}
          shape={640 / 360}
          remove={null}
          onPlay={() => undefined}
        />,
      );
    });
    const draftPoster = host.querySelector<HTMLImageElement>(".acpmux-attachment-video img");
    expect(draftPoster?.getAttribute("src")).toBe(poster);
    await act(async () => fireLoad(draftPoster!, 320, 180));

    const sw = new HarnessSwitch();
    sw.connect(pendingPort());
    void sw.switchTo("claude", "/Users/you/project").catch(() => undefined);
    void sw.send(`${inlineToken(attachment.id)} watch this`, [attachment])?.catch(() => undefined);
    const row = applySwitch(emptySnapshot(), sw.view()).rows[0]!;

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={row} text={row.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    const sentPoster = host.querySelector<HTMLImageElement>(".cv-user__video img.cv-user__image");
    expect(sentPoster?.getAttribute("src")).toBe(poster);
    expect(sentPoster?.classList.contains("cv-enter")).toBe(false);
    expect(sentPoster?.getAttribute("decoding")).toBe("sync");
    sw.cancel();
  });

  test("a pasted embedded image sent without inline placement keeps the same <img> node in SentImages across acpmux echo", async () => {
    const bytes = pngBytes(420, 260, 6);
    const data = b64(bytes);
    const src = dataUrl(bytes);
    const sha256 = createHash("sha256").update(bytes).digest("hex");
    const attachment: ComposerAttachment = {
      id: "composer-uuid-6",
      kind: "image",
      name: "image.png",
      mimeType: "image/png",
      size: bytes.length,
      data,
    };

    const sw = new HarnessSwitch();
    sw.connect(pendingPort());
    void sw.switchTo("claude", "/Users/you/project").catch(() => undefined);
    void sw.send("describe this", [attachment])?.catch(() => undefined);
    const queuedRow = applySwitch(emptySnapshot(), sw.view()).rows[0]!;

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={queuedRow} text={queuedRow.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    const firstImg = host.querySelector<HTMLImageElement>(".cv-user__images img.cv-user__image");
    expect(firstImg?.getAttribute("src")).toBe(src);

    const echoedRow = {
      ...queuedRow,
      version: queuedRow.version + 1,
      pending: false,
      queued: undefined,
      images: withSentShapes(
        [{ id: sha256, mimeType: "image/png", name: "image.png", width: 420, height: 260 }],
        queuedRow.images,
      ),
      inlineParts: undefined,
    };

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={echoedRow} text={echoedRow.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    const echoedImg = host.querySelector<HTMLImageElement>(".cv-user__images img.cv-user__image");
    expect(echoedImg === firstImg).toBe(true);
    expect(echoedImg?.getAttribute("src")).toBe(src);
    sw.cancel();
  });

  test("calling primeSentImages a second time while a worker thumbnail is in flight does not trigger image.load", async () => {
    const path = "/Users/you/Desktop/double-primed.png";
    const thumb = { url: dataUrl(pngBytes(320, 180, 7)), width: 640, height: 360 };
    const worker = Promise.withResolvers<typeof thumb>();
    const attachment: ComposerAttachment = {
      id: "nt-double-prime",
      kind: "link",
      name: "double-primed.png",
      mimeType: "image/png",
      size: 9999,
      path,
      [localImagePreview]: () => worker.promise,
    };
    const hostLoads: string[] = [];
    setChipHost(async (method, params) => {
      if (method === "image.load") {
        hostLoads.push(String(params.src));
        return undefined;
      }
      return undefined;
    });

    // 1. HarnessSwitch.send primes while worker is still pending, then UserBubble mounts and awaits it.
    const sw = new HarnessSwitch();
    sw.connect(pendingPort());
    void sw.switchTo("claude", "/Users/you/project").catch(() => undefined);
    void sw.send(`${inlineToken(attachment.id)} handoff`, [attachment])?.catch(() => undefined);
    const row = applySwitch(emptySnapshot(), sw.view()).rows[0]!;

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={() => undefined}>
          <TurnActionsContext.Provider value={{}}>
            <UserBubble row={row} text={row.text ?? ""} />
          </TurnActionsContext.Provider>
        </ImageViewerContext.Provider>,
      );
    });

    // 2. direct.ts calls primeSentImages again on handoff before the worker finishes.
    const secondPrime = primeSentImages([attachment]);
    await act(async () => {
      worker.resolve(thumb);
      await secondPrime;
      for (let i = 0; i < 6; i++) await Promise.resolve();
    });

    const sentImg = host.querySelector<HTMLImageElement>("img.cv-user__image");
    expect(sentImg?.getAttribute("src")).toBe(thumb.url);
    expect(hostLoads).toEqual([]);
    sw.cancel();
  });

  test("a mounted linked-image chip initialized from cache stays drawn after cache eviction and opens full resolution", async () => {
    const path = "/Users/you/Desktop/cached-thumb.png";
    const thumbSrc = dataUrl(pngBytes(320, 240, 8));
    const fullSrc = dataUrl(pngBytes(1600, 1200, 9));
    keepSentImage(`file:${path}`, { src: thumbSrc, size: { width: 1600, height: 1200 }, thumbnail: true });

    const hostLoads: string[] = [];
    setChipHost(async (method, params) => {
      if (method === "image.load") {
        hostLoads.push(String(params.src));
        return { src: fullSrc };
      }
      return undefined;
    });
    const opened: string[] = [];
    const attachment: ComposerAttachment = {
      id: "restored-link-1",
      kind: "link",
      name: "cached-thumb.png",
      mimeType: "image/png",
      size: 50000,
      path,
    };

    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={(src) => opened.push(src)}>
          <AttachmentStrip attachments={[attachment]} onRemove={() => undefined} />
        </ImageViewerContext.Provider>,
      );
    });
    expect(host.querySelector<HTMLImageElement>(".acpmux-attachment img")?.getAttribute("src")).toBe(thumbSrc);
    expect(hostLoads).toEqual([]);

    // Cache eviction must not revert the mounted chip to a blank glyph placeholder on re-render.
    clearImageEntries();
    await act(async () => {
      root.render(
        <ImageViewerContext.Provider value={(src) => opened.push(src)}>
          <AttachmentStrip attachments={[{ ...attachment }]} onRemove={() => undefined} />
        </ImageViewerContext.Provider>,
      );
    });
    expect(host.querySelectorAll("[data-glyph]").length).toBe(0);
    expect(host.querySelector<HTMLImageElement>(".acpmux-attachment img")?.getAttribute("src")).toBe(thumbSrc);

    // Opening the cached worker thumbnail fetches the full-resolution image instead of opening the thumbnail.
    const openBtn = host.querySelector<HTMLButtonElement>(".acpmux-attachment-open");
    await act(async () => {
      openBtn?.click();
      for (let i = 0; i < 4; i++) await Promise.resolve();
    });
    expect(hostLoads).toEqual([path]);
    expect(opened).toEqual([fullSrc]);
  });

  test("normalizePromptContentPart ignores empty attachmentId so React keys fall back to id", () => {
    const part = normalizePromptContentPart({
      kind: "image",
      id: "sha256-abc",
      attachmentId: "",
      mimeType: "image/png",
    });
    expect(part?.kind).toBe("image");
    if (part?.kind === "image") {
      expect(part.attachmentId).toBeUndefined();
      expect(part.attachmentId ?? part.id).toBe("sha256-abc");
    }
  });
} finally {
  afterAll(async () => {
    act(() => root.unmount());
    await teardownDom(saved, { window: dom.window, scope });
  });
}
