import { afterAll, afterEach, beforeAll, describe, expect, jest, mock, test } from "bun:test";
import { JSDOM } from "jsdom";
import React, { act, type RefObject } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { Strings } from "../src/pages/shared/i18n";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { Media } = await importWithDom(() => import("../src/pages/changelog/ReleaseParts"));
const { VideoThumbnail } = await importWithDom(() => import("../src/agent-session/acpmux/chips/ReplyMedia"));
const { locationMenuSide, sideAwayFromChat, sideAwayFromInput, useLocationOpener, useLocationPopover } =
  await importWithDom(() => import("../src/agent-session/acpmux/locationPopover"));
const { openPicker } = await importWithDom(() => import("../src/agent-session/acpmux/pickerOpeners"));
const { UiPointerStage } = await importWithDom(() => import("../src/agent-session/acpmux/uiPointer/UiPointerStage"));
const { MEDIA_PREVIEW_DWELL } = await importWithDom(() => import("../src/ui/hoverIntent"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "HTMLButtonElement",
  "HTMLVideoElement",
  "Node",
  "Element",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "MutationObserver",
  "DOMRect",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

let dom: JSDOM;
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];
let savedPlay: PropertyDescriptor | undefined;
let savedPause: PropertyDescriptor | undefined;
let savedPaused: PropertyDescriptor | undefined;
let playSpy = mock((_el: HTMLVideoElement) => Promise.resolve());
let pauseSpy = mock((_el: HTMLVideoElement) => {});
const pausedMap = new WeakMap<HTMLVideoElement, boolean>();

function setPageHidden(hidden: boolean) {
  if (hidden) dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "true");
  else dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
}

async function flushMutations() {
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
}

function createMountedHost(): { host: HTMLDivElement; root: Root } {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const root = createRoot(host);
  activeRoots.push({ root, host });
  return { host, root };
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const proto = dom.window.HTMLMediaElement.prototype;
  savedPlay = Object.getOwnPropertyDescriptor(proto, "play");
  savedPause = Object.getOwnPropertyDescriptor(proto, "pause");
  savedPaused = Object.getOwnPropertyDescriptor(proto, "paused");
  Object.defineProperty(proto, "paused", {
    configurable: true,
    get() {
      return pausedMap.get(this as HTMLVideoElement) ?? true;
    },
  });
  Object.defineProperty(proto, "play", {
    configurable: true,
    writable: true,
    value(this: HTMLVideoElement) {
      pausedMap.set(this, false);
      this.dispatchEvent(new dom.window.Event("play"));
      return playSpy(this);
    },
  });
  Object.defineProperty(proto, "pause", {
    configurable: true,
    writable: true,
    value(this: HTMLVideoElement) {
      pausedMap.set(this, true);
      this.dispatchEvent(new dom.window.Event("pause"));
      pauseSpy(this);
    },
  });

  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    HTMLVideoElement: dom.window.HTMLVideoElement,
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    DOMRect:
      dom.window.DOMRect ??
      class DOMRect {
        constructor(
          public x = 0,
          public y = 0,
          public width = 0,
          public height = 0,
        ) {}
        get top() {
          return this.y;
        }
        get left() {
          return this.x;
        }
        get right() {
          return this.x + this.width;
        }
        get bottom() {
          return this.y + this.height;
        }
      },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
});

afterEach(async () => {
  jest.useRealTimers();
  setPageHidden(false);
  for (const { root, host } of activeRoots) {
    await act(async () => {
      root.unmount();
    });
    host.remove();
  }
  activeRoots = [];
  playSpy = mock((_el: HTMLVideoElement) => Promise.resolve());
  pauseSpy = mock((_el: HTMLVideoElement) => {});
  dom.window.document.documentElement.removeAttribute("data-agent-motion");
  dom.window.document.documentElement.removeAttribute("data-cmux-motion");
  dom.window.document.documentElement.removeAttribute("data-status-indicators");
});

afterAll(async () => {
  const proto = dom.window.HTMLMediaElement.prototype;
  if (savedPlay) Object.defineProperty(proto, "play", savedPlay);
  if (savedPause) Object.defineProperty(proto, "pause", savedPause);
  if (savedPaused) Object.defineProperty(proto, "paused", savedPaused);
  await teardownDom(saved, { scope, window: dom.window });
});

const stubStrings: Strings = {
  language: "en",
  t: (key: string) => key,
} as unknown as Strings;

describe("Wave 57 hidden-tab guards", () => {
  describe("ReleaseParts LazyVideo & MediaLightbox", () => {
    test("LazyVideo pauses on hide, resumes on visible return, and withholds autoplay when intersecting while hidden", async () => {
      const observers: Array<{
        intersect(target: Element, isIntersecting: boolean): void;
      }> = [];
      class FakeIntersectionObserver {
        observe = mock((_el: Element) => {});
        unobserve = mock((_el: Element) => {});
        disconnect = mock(() => {});
        constructor(readonly cb: IntersectionObserverCallback) {
          observers.push(this);
        }
        intersect(target: Element, isIntersecting: boolean) {
          this.cb([{ target, isIntersecting } as IntersectionObserverEntry], this as unknown as IntersectionObserver);
        }
      }
      const prevIO = scope.IntersectionObserver;
      scope.IntersectionObserver = FakeIntersectionObserver;
      try {
        const media = {
          light: "data:video/mp4;base64,AAAA",
          dark: "data:video/mp4;base64,AAAA",
          alt: "Demo",
          video: true,
        };
        const { host, root } = createMountedHost();
        await act(async () => {
          root.render(<Media media={media} />);
        });
        const video = host.querySelector("video") as HTMLVideoElement;
        expect(video).not.toBeNull();

        await act(async () => observers[0]!.intersect(video, true));
        expect(video.autoplay).toBe(true);
        pausedMap.set(video, false);

        setPageHidden(true);
        await flushMutations();
        expect(pauseSpy).toHaveBeenCalledWith(video);
        expect(video.autoplay).toBe(false);
        expect(playSpy).not.toHaveBeenCalled();

        setPageHidden(false);
        await flushMutations();
        expect(playSpy).toHaveBeenCalledWith(video);
        expect(video.autoplay).toBe(true);

        // Intersecting while already hidden must keep autoplay=false and pause until visible.
        const playBefore = playSpy.mock.calls.length;
        const pauseBefore = pauseSpy.mock.calls.length;
        setPageHidden(true);
        await flushMutations();
        const { host: host2, root: root2 } = createMountedHost();
        await act(async () => {
          root2.render(<Media media={media} />);
        });
        const video2 = host2.querySelector("video") as HTMLVideoElement;
        await act(async () => observers[observers.length - 1]!.intersect(video2, true));
        expect(video2.autoplay).toBe(false);
        expect(pauseSpy.mock.calls.length).toBeGreaterThan(pauseBefore);
        expect(playSpy.mock.calls.length).toBe(playBefore);

        setPageHidden(false);
        await flushMutations();
        expect(playSpy).toHaveBeenCalledWith(video2);
        expect(video2.autoplay).toBe(true);
      } finally {
        if (prevIO === undefined) delete scope.IntersectionObserver;
        else scope.IntersectionObserver = prevIO;
      }
    });

    test("MediaLightbox pauses playing video on hide, resumes on return, and preserves manual pause", async () => {
      const prevIO = scope.IntersectionObserver;
      delete scope.IntersectionObserver;
      try {
        const media = {
          light: "data:video/mp4;base64,BBBB",
          dark: "data:video/mp4;base64,BBBB",
          alt: "Clip",
          video: true,
        };
        const { host, root } = createMountedHost();
        await act(async () => {
          root.render(<Media media={media} strings={stubStrings} />);
        });
        const openButton = host.querySelector<HTMLButtonElement>("button.cl-media-open")!;
        await act(async () => {
          openButton.click();
        });
        await flushMutations();

        const lbVideo = dom.window.document.querySelector<HTMLVideoElement>(".cl-lightbox video")!;
        expect(lbVideo).not.toBeNull();
        expect(lbVideo.autoplay).toBe(true);

        // Hiding while clip is still loading (paused === true, initial autoplay not yet started)
        // must still resume automatically on visible return.
        playSpy.mockClear();
        pauseSpy.mockClear();
        setPageHidden(true);
        await flushMutations();
        expect(pauseSpy).toHaveBeenCalledWith(lbVideo);
        expect(lbVideo.autoplay).toBe(false);

        setPageHidden(false);
        await flushMutations();
        expect(playSpy).toHaveBeenCalledWith(lbVideo);

        // Playing video -> hide pauses -> visible resumes.
        playSpy.mockClear();
        pauseSpy.mockClear();
        setPageHidden(true);
        await flushMutations();
        expect(pauseSpy).toHaveBeenCalledWith(lbVideo);

        setPageHidden(false);
        await flushMutations();
        expect(playSpy).toHaveBeenCalledWith(lbVideo);

        // Simulate user manually pausing before hide -> visible must NOT auto-resume.
        lbVideo.pause();
        playSpy.mockClear();
        pauseSpy.mockClear();
        setPageHidden(true);
        await flushMutations();
        expect(pauseSpy).not.toHaveBeenCalledWith(lbVideo);

        setPageHidden(false);
        await flushMutations();
        expect(playSpy).not.toHaveBeenCalledWith(lbVideo);
        expect(lbVideo.autoplay).toBe(false);
      } finally {
        if (prevIO === undefined) delete scope.IntersectionObserver;
        else scope.IntersectionObserver = prevIO;
      }
    });
  });

  describe("ReplyMedia VideoThumbnail hover preview", () => {
    test("skips dwell preview playback while hidden and cancels an active preview on hide", async () => {
      const { host, root } = createMountedHost();
      await act(async () => {
        root.render(<VideoThumbnail src="data:video/mp4;base64,CCCC" name="demo.mp4" onError={() => {}} />);
      });
      const poster = host.querySelector<HTMLButtonElement>("button.cv-media__poster")!;
      const video = host.querySelector<HTMLVideoElement>("video")!;
      expect(poster).not.toBeNull();

      jest.useFakeTimers();

      // Hover while hidden must not schedule preview playback.
      setPageHidden(true);
      await flushMutations();
      await act(async () => {
        poster.dispatchEvent(new dom.window.MouseEvent("mouseover", { bubbles: true }));
        jest.advanceTimersByTime(MEDIA_PREVIEW_DWELL + 50);
      });
      expect(playSpy).not.toHaveBeenCalledWith(video);

      // Visible hover starts muted preview; hiding immediately cancels & pauses it.
      setPageHidden(false);
      await flushMutations();
      await act(async () => {
        poster.dispatchEvent(new dom.window.MouseEvent("mouseout", { bubbles: true }));
        poster.dispatchEvent(new dom.window.MouseEvent("mouseover", { bubbles: true }));
        jest.advanceTimersByTime(MEDIA_PREVIEW_DWELL);
      });
      expect(playSpy).toHaveBeenCalledWith(video);
      expect(host.querySelector(".cv-media__frame")?.getAttribute("data-previewing")).toBe("true");

      pauseSpy.mockClear();
      setPageHidden(true);
      await flushMutations();
      expect(pauseSpy).toHaveBeenCalledWith(video);
      expect(host.querySelector(".cv-media__frame")?.getAttribute("data-previewing")).toBeNull();
    });
  });

  describe("locationPopover hidden-tab guards", () => {
    test("sideAwayFromInput, sideAwayFromChat, and locationMenuSide return undefined with zero layout reads while hidden", () => {
      const form = dom.window.document.createElement("form");
      form.className = "acpmux-composer";
      const box = dom.window.document.createElement("div");
      box.className = "acpmux-composer-box";
      const textarea = dom.window.document.createElement("textarea");
      const control = dom.window.document.createElement("span");
      box.appendChild(textarea);
      form.appendChild(control);
      form.appendChild(box);
      dom.window.document.body.appendChild(form);

      let reads = 0;
      const rect = (top: number, bottom: number) =>
        ({ top, bottom, height: bottom - top, left: 0, right: 100, width: 100, x: 0, y: top }) as DOMRect;
      form.getBoundingClientRect = () => {
        reads += 1;
        return rect(300, 440);
      };
      textarea.getBoundingClientRect = () => {
        reads += 1;
        return rect(340, 420);
      };
      control.getBoundingClientRect = () => {
        reads += 1;
        return rect(305, 327);
      };

      try {
        setPageHidden(true);
        expect(sideAwayFromInput(control)).toBeUndefined();
        expect(sideAwayFromChat(control, 600)).toBeUndefined();
        expect(locationMenuSide(control, 600)).toBeUndefined();
        expect(reads).toBe(0);

        setPageHidden(false);
        expect(sideAwayFromInput(control)).toBe("top");
        expect(sideAwayFromChat(control, 600)).toBe("bottom");
        expect(locationMenuSide(control, 600)).toBe("top");
        expect(reads).toBeGreaterThan(0);
      } finally {
        form.remove();
      }
    });

    test("useLocationPopover skips hidden opens, caches anchor rect across hide, and useLocationOpener ignores hidden triggers", async () => {
      let api: ReturnType<typeof useLocationPopover> | null = null;
      const openerSpy = mock(() => {});
      function Harness() {
        const pop = useLocationPopover();
        api = pop;
        useLocationOpener("wave57-test-picker", () => {
          openerSpy();
          pop.setOpen(true);
        });
        return (
          <div>
            <input data-testid="focus-target" />
            <span ref={pop.control as RefObject<HTMLSpanElement | null>} data-open={String(pop.open)} />
          </div>
        );
      }
      const { host, root } = createMountedHost();
      await act(async () => {
        root.render(<Harness />);
      });
      const span = host.querySelector("span")!;
      const input = host.querySelector<HTMLInputElement>("input")!;
      let rectReads = 0;
      span.getBoundingClientRect = () => {
        rectReads += 1;
        return new dom.window.DOMRect(12, 40, 80, 22);
      };

      // Visible anchor read caches rect.
      const visibleRect = api!.anchor.getBoundingClientRect();
      expect(visibleRect.top).toBe(40);
      expect(rectReads).toBe(1);

      // Hidden: anchor returns cached rect with zero layout reads; setOpen(true) is ignored; opener does not blur or open.
      input.focus();
      expect(dom.window.document.activeElement).toBe(input);
      setPageHidden(true);
      const hiddenRect = api!.anchor.getBoundingClientRect();
      expect(hiddenRect.top).toBe(40);
      expect(rectReads).toBe(1);

      await act(async () => {
        api!.setOpen(true);
      });
      expect(api!.open).toBe(false);
      expect(rectReads).toBe(1);

      await act(async () => {
        openPicker("wave57-test-picker");
      });
      expect(openerSpy).not.toHaveBeenCalled();
      expect(dom.window.document.activeElement).toBe(input);

      // Visible: setOpen(true) opens cleanly.
      setPageHidden(false);
      await act(async () => {
        api!.setOpen(true);
      });
      expect(api!.open).toBe(true);
      expect(rectReads).toBe(2);
    });
  });

  describe("UiPointerStage hidden-tab guards", () => {
    test("skips target layout reads while hidden, stops on hide, ignores hidden resize, and drives on visible return", async () => {
      setPageHidden(true);
      let targetReads = 0;
      const step = { kind: "hover" as const, target: "btn" };
      const { host, root } = createMountedHost();
      await act(async () => {
        root.render(
          <UiPointerStage step={step}>
            <button type="button" data-ui-pointer-target="btn">
              Target
            </button>
          </UiPointerStage>,
        );
      });
      const target = host.querySelector<HTMLButtonElement>('[data-ui-pointer-target="btn"]')!;
      target.getBoundingClientRect = () => {
        targetReads += 1;
        return new dom.window.DOMRect(20, 30, 100, 40);
      };
      const prevElementFromPoint = dom.window.document.elementFromPoint;
      dom.window.document.elementFromPoint = () => target;
      // Wait for dynamic import("./picker") to settle.
      for (let i = 0; i < 6; i++) await flushMutations();

      expect(targetReads).toBe(0);

      // Hidden resize must not trigger layout reads.
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.Event("resize"));
      });
      await flushMutations();
      expect(targetReads).toBe(0);

      try {
        // Becoming visible drives the stage and reads target geometry.
        setPageHidden(false);
        await flushMutations();
        expect(targetReads).toBeGreaterThan(0);
        const readsAfterFirstDrive = targetReads;

        // Hiding again stops picker and keeps subsequent hidden resizes silent.
        setPageHidden(true);
        await flushMutations();
        await act(async () => {
          dom.window.dispatchEvent(new dom.window.Event("resize"));
        });
        await flushMutations();
        expect(targetReads).toBe(readsAfterFirstDrive);

        // Visible return re-drives cleanly.
        setPageHidden(false);
        await flushMutations();
        expect(targetReads).toBeGreaterThan(readsAfterFirstDrive);
      } finally {
        dom.window.document.elementFromPoint = prevElementFromPoint;
      }
    });
  });
});
