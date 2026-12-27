import { describe, expect, test } from "bun:test";
import {
  observeElementResize,
  observeElementsResize,
  sharedResizeObserverTargetCount,
} from "../src/ui/sharedResizeObserver";

type MockRecord = {
  callback: ResizeObserverCallback;
  observed: Set<Element>;
  disconnected: boolean;
  observeCalls: number;
  unobserveCalls: number;
};

function makeMockResizeObserver(opts?: { omitUnobserve?: boolean }) {
  const instances: MockRecord[] = [];
  class MockRO {
    private readonly record: MockRecord;
    constructor(callback: ResizeObserverCallback) {
      this.record = {
        callback,
        observed: new Set(),
        disconnected: false,
        observeCalls: 0,
        unobserveCalls: 0,
      };
      instances.push(this.record);
      if (opts?.omitUnobserve) {
        (this as unknown as { unobserve?: unknown }).unobserve = undefined;
      }
    }
    observe(target: Element) {
      this.record.observeCalls += 1;
      this.record.observed.add(target);
    }
    unobserve(target: Element) {
      this.record.unobserveCalls += 1;
      this.record.observed.delete(target);
    }
    disconnect() {
      this.record.disconnected = true;
      this.record.observed.clear();
    }
  }
  return { MockRO: MockRO as unknown as typeof ResizeObserver, instances };
}

function makeFakeElement(ctor: typeof ResizeObserver): Element {
  return {
    ownerDocument: {
      defaultView: { ResizeObserver: ctor },
    },
  } as unknown as Element;
}

describe("sharedResizeObserver", () => {
  test("consolidates 120 observed elements onto 1 shared native ResizeObserver and routes entries only to the resized target", () => {
    const { MockRO, instances } = makeMockResizeObserver();
    const elements: Element[] = [];
    const calls: number[] = [];
    const stops: Array<() => void> = [];

    for (let i = 0; i < 120; i += 1) {
      const el = makeFakeElement(MockRO);
      elements.push(el);
      calls.push(0);
      stops.push(
        observeElementResize(el, () => {
          calls[i] += 1;
        }),
      );
    }

    // O(N) -> 1 native ResizeObserver instance across 120 transcript cards/rows
    expect(instances).toHaveLength(1);
    expect(instances[0]!.observed.size).toBe(120);
    expect(sharedResizeObserverTargetCount(MockRO)).toBe(120);

    // Resizing one element notifies ONLY that element's subscriber
    instances[0]!.callback(
      [{ target: elements[42]!, contentRect: { width: 320, height: 48 } } as unknown as ResizeObserverEntry],
      {} as ResizeObserver,
    );
    expect(calls[42]).toBe(1);
    expect(calls.reduce((sum, n) => sum + n, 0)).toBe(1);

    // Unsubscribing all elements unobserves each and disconnects the shared observer cleanly
    for (const stop of stops) stop();
    expect(instances[0]!.disconnected).toBe(true);
    expect(sharedResizeObserverTargetCount(MockRO)).toBe(0);
  });

  test("deduplicates multi-element callbacks within a single delivery batch and shares native observation per element", () => {
    const { MockRO, instances } = makeMockResizeObserver();
    const parent = makeFakeElement(MockRO);
    const child = makeFakeElement(MockRO);

    let batchCalls = 0;
    const stopMulti = observeElementsResize([parent, child, parent, null, undefined], () => {
      batchCalls += 1;
    });
    let siblingCalls = 0;
    const stopSibling = observeElementResize(parent, () => {
      siblingCalls += 1;
    });

    // parent is observed natively only once even with two subscribers
    expect(instances).toHaveLength(1);
    expect(instances[0]!.observeCalls).toBe(2);

    // Both parent and child resizing in one batch triggers the multi-element callback once
    instances[0]!.callback(
      [{ target: parent } as ResizeObserverEntry, { target: child } as ResizeObserverEntry],
      {} as ResizeObserver,
    );
    expect(batchCalls).toBe(1);
    expect(siblingCalls).toBe(1);

    // Stopping one subscriber on parent keeps parent observed for the remaining subscriber
    stopSibling();
    expect(instances[0]!.observed.has(parent)).toBe(true);
    expect(instances[0]!.disconnected).toBe(false);

    stopMulti();
    expect(instances[0]!.disconnected).toBe(true);
    expect(sharedResizeObserverTargetCount(MockRO)).toBe(0);
  });

  test("handles mocks without unobserve(), empty callback entries, and reentrant unsubscribe safely", () => {
    const { MockRO, instances } = makeMockResizeObserver({ omitUnobserve: true });
    const a = makeFakeElement(MockRO);
    const b = makeFakeElement(MockRO);

    let aCalls = 0;
    let bCalls = 0;
    let stopB: (() => void) | undefined;
    const stopA = observeElementResize(a, () => {
      aCalls += 1;
      stopB?.();
    });
    stopB = observeElementResize(b, () => {
      bCalls += 1;
    });

    // Empty entry array notifies all subscribed listeners (test-mock fallback) without throwing when b unsubscribes
    instances[0]!.callback([], {} as ResizeObserver);
    expect(aCalls).toBe(1);
    expect(bCalls).toBe(0);

    // Calling stop twice is idempotent and cleans up cleanly without .unobserve()
    stopA();
    stopA();
    expect(instances[0]!.disconnected).toBe(true);
    expect(sharedResizeObserverTargetCount(MockRO)).toBe(0);
  });

  test("isolates separate ResizeObserver constructors (windows/iframes/test stubs)", () => {
    const winA = makeMockResizeObserver();
    const winB = makeMockResizeObserver();
    const elA = makeFakeElement(winA.MockRO);
    const elB = makeFakeElement(winB.MockRO);

    const stopA = observeElementResize(elA, () => {});
    const stopB = observeElementResize(elB, () => {});

    expect(winA.instances).toHaveLength(1);
    expect(winB.instances).toHaveLength(1);
    expect(sharedResizeObserverTargetCount(winA.MockRO)).toBe(1);
    expect(sharedResizeObserverTargetCount(winB.MockRO)).toBe(1);

    stopA();
    expect(winA.instances[0]!.disconnected).toBe(true);
    expect(winB.instances[0]!.disconnected).toBe(false);

    stopB();
    expect(winB.instances[0]!.disconnected).toBe(true);
  });

  test("delivers resize notifications to remaining targets even if one listener throws", () => {
    const { MockRO, instances } = makeMockResizeObserver();
    const a = makeFakeElement(MockRO);
    const b = makeFakeElement(MockRO);
    let bCalls = 0;
    const stopA = observeElementResize(a, () => {
      throw new Error("boom");
    });
    const stopB = observeElementResize(b, () => {
      bCalls += 1;
    });

    expect(() =>
      instances[0]!.callback(
        [{ target: a } as ResizeObserverEntry, { target: b } as ResizeObserverEntry],
        {} as ResizeObserver,
      ),
    ).toThrow("boom");
    expect(bCalls).toBe(1);

    stopA();
    stopB();
    expect(instances[0]!.disconnected).toBe(true);
  });
});
