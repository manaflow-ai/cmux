// A sent video's tile shows its poster frame after a restart (Leo, 2026-12-16: "and how come the video
// thumb previews disappeared after i sent and after i restarted to update!?"). The row is acpmux's
// record of a prompt with two screen recordings as it comes back after a reload: a placed file part per
// video, its frames note and frames (images named "<video> frame at <time>", macOS's narrow no-break
// space before "PM" in the name), and no composer chips.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxRow, PromptContentPart, PromptImage } from "../model";
import { settleReact } from "../../../../test/support/domTeardown";
import { setChipHost } from "../chips/host";
import { clearImageEntries } from "./imageEntries";
import { PresentationContext } from "./presentationContextModel";
import { TurnActionsContext } from "./turnActions";
import { UserBubble } from "./UserBubble";

const JPEG =
  "data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAABAAEDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAr/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFAEBAAAAAAAAAAAAAAAAAAAAAP/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AL+AD//Z";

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
  setChipHost(undefined);
  clearImageEntries();
});

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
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

const NAME = "Screen Recording 2026-12-15 at 9.13.37 PM.mov";
const PATH = `/Users/me/Library/Application Support/cmux-next/Chat Uploads/sessions/s/u/0/${NAME}`;
const TIMES = ["0:00.0", "0:00.7", "0:01.5"];
const frame = (at: string, index: number): PromptImage => ({
  id: String(index + 1)
    .repeat(64)
    .slice(0, 64),
  mimeType: "image/jpeg",
  name: `${NAME} frame at ${at}`,
  width: 800,
  height: 976,
});

/// The record acpmux keeps of the prompt, read back after a restart.
function restoredRow(): AcpmuxRow {
  const note = `Frames from the video ${NAME} (0:06, 800×976), in order, at: ${TIMES.join(", ")}.`;
  const frames = TIMES.map(frame);
  const words = "help! our hover previews are slower";
  const parts: PromptContentPart[] = [
    {
      kind: "file",
      name: NAME,
      mimeType: "video/quicktime",
      placed: true,
      size: 1_919_810,
      uri: `file://${encodeURI(PATH)}`,
      width: 800,
      height: 976,
    },
    { kind: "text", text: note },
    ...frames.flatMap((image): PromptContentPart[] => [
      { kind: "text", text: image.name! },
      { kind: "image", ...image },
    ]),
    { kind: "text", text: words },
  ];
  return {
    id: "user-1",
    version: 1,
    at: 1,
    kind: "user",
    text: [note, ...frames.map((image) => image.name!), words].join("\n"),
    images: frames,
    inlineParts: parts,
  } as AcpmuxRow;
}

async function render(row: AcpmuxRow, promptImage: (id: string) => Promise<string | undefined>) {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <PresentationContext.Provider value="messages">
        <TurnActionsContext.Provider value={{ promptImage }}>
          <UserBubble row={row} text={row.text ?? ""} />
        </TurnActionsContext.Provider>
      </PresentationContext.Provider>,
    );
  });
  return container;
}

// Yields to React and the timers until done() holds or ms of wall clock pass: a wait for a state,
// not a fixed sleep (check-fixed-waits.ts).
async function until(done: () => boolean, ms: number) {
  const deadline = Date.now() + ms;
  while (!done() && Date.now() < deadline) await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
}

test("a restored message's .mov tile draws its poster frame, not an empty tile", async () => {
  // The host will not read the uploaded file itself (another chat's folder, a host not ready yet).
  setChipHost(() => Promise.reject(new Error("refused")));
  const asked: string[] = [];
  const container = await render(restoredRow(), async (id) => {
    asked.push(id);
    return JPEG;
  });
  await until(() => container.querySelector(".cv-user__video img.cv-user__image") !== null, 5_000);
  const tile = container.querySelector(".cv-user__video");
  expect(tile).not.toBeNull();
  expect(tile!.querySelector(".cv-user__image-placeholder")).toBeNull();
  const poster = tile!.querySelector("img.cv-user__image");
  expect(poster?.getAttribute("src")).toBe(JPEG);
  // Its poster is the first frame the agent got.
  expect(asked[0]).toBe(frame(TIMES[0]!, 0).id);
});

test("a poster whose read fails while the chat reconnects is read again, never left an empty tile", async () => {
  // A restart to update: the pane draws the chat before its connection has a session again, so the
  // first reads fail (direct.ts `no_session`) past their own tries (attachmentRetry.ts).
  const { attachmentRetry } = await import("../../../pages/shared/attachmentRetry");
  const delays = attachmentRetry.delaysMs;
  attachmentRetry.delaysMs = [1];
  try {
    setChipHost(() => Promise.reject(new Error("refused")));
    let connected = false;
    let reads = 0;
    const container = await render(restoredRow(), async () => {
      reads++;
      if (!connected) throw new Error("no_session");
      return JPEG;
    });
    // The first read and its one retry (attachmentRetry.delaysMs = [1]) both fail: the poster is failed.
    await until(() => reads >= 2, 5_000);
    for (let tick = 0; tick < 5; tick++) await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
    const tile = container.querySelector(".cv-user__video")!;
    expect(tile.querySelector("img.cv-user__image")).toBeNull();
    connected = true;
    // Until the poster reads again on its own (SentVideoTile.tsx `posterRetry`, first after 2 s).
    await until(() => tile.querySelector("img.cv-user__image")?.getAttribute("src") === JPEG, 15_000);
    expect(tile.querySelector(".cv-user__image-placeholder")).toBeNull();
    expect(tile.querySelector("img.cv-user__image")?.getAttribute("src")).toBe(JPEG);
  } finally {
    attachmentRetry.delaysMs = delays;
  }
}, 20_000);
