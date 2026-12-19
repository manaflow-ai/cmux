import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import {
  MINIMAL_SCROLLER_ATTRIBUTE,
  SCROLLER_FADE_ATTRIBUTE,
  SHOWN_SCROLLER_ATTRIBUTE,
  markScrolling,
  thumbShown,
} from "../../../scrollers";
import { AnnotationList } from "./AnnotationChip";

const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><body><button id='anchor'></button><div id='mount'></div></body>", {
    url: "http://localhost/",
  });
  dom.window.document.documentElement.setAttribute(SCROLLER_FADE_ATTRIBUTE, "");
  for (const key of KEYS) saved.set(key, scope[key]);
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.navigator = dom.window.navigator;
  scope.Node = dom.window.Node;
  scope.Element = dom.window.Element;
  scope.HTMLElement = dom.window.HTMLElement;
  scope.MutationObserver = dom.window.MutationObserver;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number;
  scope.cancelAnimationFrame = (id: number) => clearTimeout(id);
  scope.IS_REACT_ACT_ENVIRONMENT = true;
});

afterEach(async () => {
  act(() => root?.unmount());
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

test("AnnotationList hover card inherits minimal auto-fading scroller and stays hidden until scrolled", () => {
  const doc = dom!.window.document;
  const anchor = doc.getElementById("anchor")!;
  const mount = doc.getElementById("mount")!;
  root = createRoot(mount);
  act(() => {
    root!.render(
      <AnnotationList
        anchor={anchor}
        annotations={[
          {
            id: "a1",
            text: "quoted text",
            annotation: "note",
            source: { messageId: "m1", startOffset: 0, endOffset: 5 },
          },
        ]}
        editable={false}
        onGo={() => undefined}
        onEdit={() => undefined}
        onDelete={() => undefined}
        onEnter={() => undefined}
        onLeave={() => undefined}
        onKeep={() => undefined}
      />,
    );
  });

  const list = doc.querySelector<HTMLElement>(".cv-annotation-list")!;
  expect(list.hasAttribute(SHOWN_SCROLLER_ATTRIBUTE)).toBe(true);
  expect(list.hasAttribute(MINIMAL_SCROLLER_ATTRIBUTE)).toBe(true);
  expect(list.style.overflowY).toBe("auto");
  expect(thumbShown(list)).toBe(false);

  markScrolling(list);
  expect(thumbShown(list)).toBe(true);
});
