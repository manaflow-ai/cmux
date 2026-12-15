// l10n-allow-file: synthetic filenames and upload errors for send-behind lifecycle regressions.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useImperativeHandle, type Ref } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { ComposerAttachment, LinkItem } from "../src/agent-session/acpmux/attachments";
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

function mount(options: Partial<AttachmentIntakeOptions>) {
  const full: AttachmentIntakeOptions = { allowImages: true, scope: "chat", pasteTarget: () => undefined, ...options };
  const handle: { current: Probe | null } = { current: null };
  root = createRoot(host);
  act(() => root!.render(<Harness options={full} handle={handle} />));
  return handle;
}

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
  let settled = 0;
  void settledA.then(() => settled++);
  void settledB.then(() => settled++);

  await act(async () =>
    resolvePaths([
      { path: "/Users/me/Desktop/dup.png", folder: false },
      { path: "/Users/me/Desktop/dup.png", folder: false },
    ]),
  );

  // Yield whole macrotasks (no wall-clock wait) until both stand-ins settle; on base the duplicate never does.
  for (let turn = 0; turn < 50 && settled < 2; turn++) {
    await act(() => new Promise<void>((resolve) => setTimeout(resolve, 0)));
  }
  expect(settled).toBe(2);
  const outcomes = await Promise.all([settledA, settledB]);
  const [first, second] = outcomes as [
    { chip: ComposerAttachment } | { error: string },
    { chip: ComposerAttachment } | { error: string },
  ];
  expect("chip" in first && first.chip.path).toBe("/Users/me/Desktop/dup.png");
  expect("error" in second).toBe(true);
});
