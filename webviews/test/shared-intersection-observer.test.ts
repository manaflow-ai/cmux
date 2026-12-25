import { describe, expect, test } from "bun:test";
import {
  observeElementIntersection,
  sharedIntersectionObserverTargetCount,
} from "../src/ui/sharedIntersectionObserver";

class FakeIntersectionObserver {
  static instances: FakeIntersectionObserver[] = [];
  readonly callback: IntersectionObserverCallback;
  readonly options: IntersectionObserverInit | undefined;
  readonly observed = new Set<Element>();
  disconnected = false;

  constructor(callback: IntersectionObserverCallback, options?: IntersectionObserverInit) {
    this.callback = callback;
    this.options = options;
    FakeIntersectionObserver.instances.push(this);
  }

  observe(target: Element): void {
    this.observed.add(target);
  }

  unobserve(target: Element): void {
    this.observed.delete(target);
  }

  disconnect(): void {
    this.disconnected = true;
    this.observed.clear();
  }

  takeRecords(): IntersectionObserverEntry[] {
    return [];
  }

  fire(entries: Array<{ target?: Element; isIntersecting: boolean }>): void {
    this.callback(entries as unknown as IntersectionObserverEntry[], this as unknown as IntersectionObserver);
  }
}

function fakeElement(ctor: typeof IntersectionObserver): Element {
  return {
    ownerDocument: { defaultView: { IntersectionObserver: ctor } },
  } as unknown as Element;
}

describe("sharedIntersectionObserver", () => {
  test("consolidates 150 elements onto 1 native IntersectionObserver per config and routes to resized targets", () => {
    FakeIntersectionObserver.instances = [];
    const ctor = FakeIntersectionObserver as unknown as typeof IntersectionObserver;
    const stops: Array<() => void> = [];
    const elements: Element[] = [];
    const seen = new Map<number, boolean>();

    for (let i = 0; i < 150; i += 1) {
      const el = fakeElement(ctor);
      elements.push(el);
      stops.push(
        observeElementIntersection(
          el,
          (entry) => {
            seen.set(i, entry.isIntersecting);
          },
          { rootMargin: "100% 0px" },
        ),
      );
    }

    expect(FakeIntersectionObserver.instances).toHaveLength(1);
    expect(sharedIntersectionObserverTargetCount(ctor, { rootMargin: "100% 0px" })).toBe(150);

    const observer = FakeIntersectionObserver.instances[0]!;
    expect(observer.options).toEqual({ rootMargin: "100% 0px" });
    observer.fire([
      { target: elements[7], isIntersecting: true },
      { target: elements[99], isIntersecting: false },
    ]);
    expect(seen.size).toBe(2);
    expect(seen.get(7)).toBe(true);
    expect(seen.get(99)).toBe(false);

    for (const stop of stops) stop();
    expect(observer.disconnected).toBe(true);
    expect(sharedIntersectionObserverTargetCount(ctor, { rootMargin: "100% 0px" })).toBe(0);
  });

  test("isolates distinct root, rootMargin, threshold, and constructor configs into separate hubs", () => {
    FakeIntersectionObserver.instances = [];
    class OtherFakeIntersectionObserver extends FakeIntersectionObserver {
      static otherInstances: OtherFakeIntersectionObserver[] = [];
      constructor(callback: IntersectionObserverCallback, options?: IntersectionObserverInit) {
        super(callback, options);
        OtherFakeIntersectionObserver.otherInstances.push(this);
      }
    }
    const ctorA = FakeIntersectionObserver as unknown as typeof IntersectionObserver;
    const ctorB = OtherFakeIntersectionObserver as unknown as typeof IntersectionObserver;
    const rootA = fakeElement(ctorA);
    const rootB = fakeElement(ctorA);
    const el1 = fakeElement(ctorA);
    const el2 = fakeElement(ctorA);
    const el3 = fakeElement(ctorA);
    const el4 = fakeElement(ctorA);
    const el5 = fakeElement(ctorA);
    const elOtherWin = fakeElement(ctorB);

    const seen4: boolean[] = [];
    const seenOther: boolean[] = [];

    const s1 = observeElementIntersection(el1, () => {}, { root: rootA, rootMargin: "50% 0px" });
    const s2 = observeElementIntersection(el2, () => {}, { root: rootB, rootMargin: "50% 0px" });
    const s3 = observeElementIntersection(el3, () => {}, { root: rootA, rootMargin: "200px 0px" });
    const s4 = observeElementIntersection(el4, (entry) => seen4.push(entry.isIntersecting), {
      root: rootA,
      rootMargin: "50% 0px",
      threshold: [0, 0.5],
    });
    // Equivalent unsorted threshold array shares the same hub as s4.
    const s5 = observeElementIntersection(el5, () => {}, {
      root: rootA,
      rootMargin: "50% 0px",
      threshold: [0.5, 0],
    });
    // Separate window/constructor with identical options gets its own hub and independent delivery.
    const sOther = observeElementIntersection(elOtherWin, (entry) => seenOther.push(entry.isIntersecting), {
      root: rootA,
      rootMargin: "50% 0px",
      threshold: [0, 0.5],
    });

    expect(FakeIntersectionObserver.instances).toHaveLength(5);
    expect(OtherFakeIntersectionObserver.otherInstances).toHaveLength(1);

    OtherFakeIntersectionObserver.otherInstances[0]!.fire([{ target: elOtherWin, isIntersecting: true }]);
    expect(seenOther).toEqual([true]);
    expect(seen4).toEqual([]);

    FakeIntersectionObserver.instances[3]!.fire([{ target: el4, isIntersecting: true }]);
    expect(seen4).toEqual([true]);
    expect(seenOther).toEqual([true]);

    s1();
    s2();
    s3();
    s4();
    s5();
    sOther();
    expect(FakeIntersectionObserver.instances.every((inst) => inst.disconnected)).toBe(true);
  });

  test("replays cached lastEntry via microtask for a second listener on an already-observed element", async () => {
    FakeIntersectionObserver.instances = [];
    const ctor = FakeIntersectionObserver as unknown as typeof IntersectionObserver;
    const el = fakeElement(ctor);
    const callsA: boolean[] = [];
    const callsB: boolean[] = [];

    const stopA = observeElementIntersection(el, (entry) => callsA.push(entry.isIntersecting));
    const observer = FakeIntersectionObserver.instances[0]!;
    observer.fire([{ target: el, isIntersecting: true }]);
    expect(callsA).toEqual([true]);

    const stopB = observeElementIntersection(el, (entry) => callsB.push(entry.isIntersecting));
    expect(callsB).toEqual([]);
    await Promise.resolve();
    expect(callsB).toEqual([true]);
    expect(FakeIntersectionObserver.instances).toHaveLength(1);

    // A live delivery arriving before the microtask suppresses stale replay.
    const callsC: boolean[] = [];
    const stopC = observeElementIntersection(el, (entry) => callsC.push(entry.isIntersecting));
    observer.fire([{ target: el, isIntersecting: false }]);
    await Promise.resolve();
    expect(callsC).toEqual([false]);

    stopA();
    stopB();
    expect(observer.disconnected).toBe(false);
    stopC();
    expect(observer.disconnected).toBe(true);
  });

  test("supports synchronous one-shot stop inside observe() and mocks without unobserve()", () => {
    let disconnected = false;
    class SyncMockObserver {
      constructor(private readonly cb: IntersectionObserverCallback) {}
      observe(target: Element): void {
        this.cb(
          [{ target, isIntersecting: true } as unknown as IntersectionObserverEntry],
          this as unknown as IntersectionObserver,
        );
      }
      disconnect(): void {
        disconnected = true;
      }
    }
    const ctor = SyncMockObserver as unknown as typeof IntersectionObserver;
    const el = fakeElement(ctor);
    let fired = 0;
    const stop = observeElementIntersection(el, (entry, unsub) => {
      if (!entry.isIntersecting) return;
      fired += 1;
      unsub();
    });
    expect(fired).toBe(1);
    expect(disconnected).toBe(true);
    stop();
  });

  test("isolates listener errors so remaining targets still receive intersection updates", () => {
    FakeIntersectionObserver.instances = [];
    const ctor = FakeIntersectionObserver as unknown as typeof IntersectionObserver;
    const el1 = fakeElement(ctor);
    const el2 = fakeElement(ctor);
    let secondSeen = false;

    const s1 = observeElementIntersection(el1, () => {
      throw new Error("boom");
    });
    const s2 = observeElementIntersection(el2, (entry) => {
      secondSeen = entry.isIntersecting;
    });

    const observer = FakeIntersectionObserver.instances[0]!;
    expect(() =>
      observer.fire([
        { target: el1, isIntersecting: true },
        { target: el2, isIntersecting: true },
      ]),
    ).toThrow("boom");
    expect(secondSeen).toBe(true);
    s1();
    s2();
  });
});
