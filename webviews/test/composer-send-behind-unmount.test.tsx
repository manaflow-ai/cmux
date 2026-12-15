// l10n-allow-file: synthetic filenames and upload errors for send-behind lifecycle regressions.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useImperativeHandle, type Ref } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { ComposerAttachment, LinkItem } from "../src/agent-session/acpmux/attachments";
import type { UploadCancelled, UploadResult } from "../src/agent-session/acpmux/cloudUploads";
import {
  useAttachmentIntake,
  type AttachmentIntakeOptions,
} from "../src/agent-session/acpmux/composer/attachmentIntakeModel";
import { settleBehindSend } from "../src/agent-session/acpmux/composer/sendBehind";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "IS_REACT_ACT_ENVIRONMENT", "Node", "Element"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const { window } = dom;
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

type Probe = ReturnType<typeof useAttachmentIntake>;
function Harness({ options, handle }: { options: AttachmentIntakeOptions; handle: Ref<Probe> }) {
  const intake = useAttachmentIntake(options);
  useImperativeHandle(handle, () => intake);
  return null;
}

const turn = () => new Promise((resolve) => setTimeout(resolve, 0));

function mount(options: Partial<AttachmentIntakeOptions>) {
  const full: AttachmentIntakeOptions = { allowImages: true, scope: "chat", pasteTarget: () => undefined, ...options };
  const handle: { current: Probe | null } = { current: null };
  root = createRoot(host);
  act(() => root!.render(<Harness options={full} handle={handle} />));
  return handle;
}

function fakeDmg(name = "NaverWhale.dmg", size = 100 * 1024 * 1024): File {
  return {
    name,
    type: "application/x-apple-diskimage",
    size,
    lastModified: 0,
    webkitRelativePath: "",
    slice: () => new Blob([new Uint8Array(16)]),
    arrayBuffer: () => Promise.reject(new Error("whole file read")),
  } as unknown as File;
}

test("unmounting composer during an in-flight send-behind upload settles the stand-in and cancels the upload", async () => {
  let uploadCancelled: UploadCancelled | undefined;
  let cancelNotified = 0;
  let releaseUpload!: (result: UploadResult) => void;
  const handle = mount({
    upload: (_files, cancelled) => {
      uploadCancelled = cancelled;
      cancelled?.subscribe?.(0, () => {
        cancelNotified += 1;
      });
      return new Promise<UploadResult>((resolve) => (releaseUpload = resolve));
    },
  });

  act(() => void handle.current!.attach([fakeDmg()], true, "drop"));
  const standIns = handle.current!.goAhead();
  expect(standIns).toHaveLength(1);
  const settled = settleBehindSend(standIns![0]!);

  // Wait for upload() to start.
  for (let i = 0; i < 10 && !uploadCancelled; i += 1) await act(turn);
  expect(uploadCancelled).toBeDefined();
  expect(uploadCancelled!(0)).toBe(false);

  // Unmounting while the 100 MB upload is still in flight must settle the stand-in
  // immediately (instead of hanging direct.ts aheadTail forever) and signal cancellation.
  act(() => root!.unmount());
  root = undefined;

  const outcome = await Promise.race([
    settled,
    new Promise<"hung">((resolve) => setTimeout(() => resolve("hung"), 500)),
  ]);
  expect(outcome).not.toBe("hung");
  expect(outcome && typeof outcome === "object" && "error" in outcome).toBe(true);
  expect(uploadCancelled!(0)).toBe(true);
  expect(cancelNotified).toBeGreaterThan(0);

  // Late upload resolution after unmount must not throw or leave dangling state.
  releaseUpload({ paths: ["/tmp/NaverWhale.dmg"] });
  await turn();
});

test("a duplicate file in a send-behind batch still settles its stand-in instead of hanging", async () => {
  let resolvePaths!: (items: LinkItem[]) => void;
  const handle = mount({
    localPaths: () => new Promise<LinkItem[]>((resolve) => (resolvePaths = resolve)),
  });

  const a = new File(["png"], "dup.png", { type: "image/png" });
  const b = new File(["png"], "dup.png", { type: "image/png" });
  act(() => void handle.current!.attach([a, b], true, "drop"));
  const standIns = handle.current!.goAhead();
  expect(standIns).toHaveLength(2);

  const settledA = settleBehindSend(standIns![0]!);
  const settledB = settleBehindSend(standIns![1]!);

  await act(async () =>
    resolvePaths([
      { path: "/Users/me/Desktop/dup.png", folder: false },
      { path: "/Users/me/Desktop/dup.png", folder: false },
    ]),
  );

  const outcomes = await Promise.race([
    Promise.all([settledA, settledB]),
    new Promise<"hung">((resolve) => setTimeout(() => resolve("hung"), 500)),
  ]);
  expect(outcomes).not.toBe("hung");
  const [first, second] = outcomes as [
    { chip: ComposerAttachment } | { error: string },
    { chip: ComposerAttachment } | { error: string },
  ];
  expect("chip" in first && first.chip.path).toBe("/Users/me/Desktop/dup.png");
  expect("error" in second).toBe(true);
});
