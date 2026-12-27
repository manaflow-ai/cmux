import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../src/pages/settings/testDom";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { inlineOrder } from "../src/agent-session/acpmux/conversation/bubbleParts";
import { blockWrapOf, setBlockWrap } from "../src/agent-session/acpmux/conversation/blockWrap";
type PromptContentPart = Parameters<typeof inlineOrder>[0][number];

const restore = installDom();
afterAll(() => restore());

const { renderCard } = await import("../src/pages/settings/testing");
const { BillingCard } = await import("../src/pages/settings/components/BillingCard");
const { AccountsSection } = await import("../src/pages/settings/components/AccountsSection");
const { Highlight } = await import("../src/pages/settings/components/Highlight");
const { SearchMarks } = await import("../src/pages/settings/components/searchMarks");

const flushMicrotasks = async () => {
  await act(async () => {
    for (let i = 0; i < 8; i += 1) await Promise.resolve();
  });
};

test("BillingCard skips focus refetch while parked (data-cmux-page-hidden) and refetches on unpark", async () => {
  const page = await renderCard(<BillingCard />);
  const billingReads = () => page.provider.log.filter((c) => c.op === "cmux.settings.billing.summary").length;
  expect(billingReads()).toBe(1);

  document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  await flushMicrotasks();

  // Window focus while the Settings tab is parked must not fire a background billing RPC.
  window.dispatchEvent(new window.Event("focus"));
  await flushMicrotasks();
  expect(billingReads()).toBe(1);

  // Removing data-cmux-page-hidden while visibilityState remains "visible" wakes the card.
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  await flushMicrotasks();
  expect(billingReads()).toBe(2);

  page.unmount();
});

test("AccountsSection skips focus RPC while parked and wakes on unpark", async () => {
  const page = await renderCard(<AccountsSection />);
  const focusCalls = () =>
    page.provider.log.filter(
      (c) => c.op === "cmux.settings.accounts.run" && (c.params as { action?: string } | undefined)?.action === "focus",
    ).length;
  expect(focusCalls()).toBe(0);

  document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  await flushMicrotasks();

  window.dispatchEvent(new window.Event("focus"));
  await flushMicrotasks();
  expect(focusCalls()).toBe(0);

  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  await flushMicrotasks();
  expect(focusCalls()).toBe(1);

  page.unmount();
});

test("Highlight caches compiled search RegExp per query and updates across queries", async () => {
  const host = document.createElement("div");
  document.body.appendChild(host);
  const root = createRoot(host);

  await act(async () => {
    root.render(
      <SearchMarks.Provider value="tailnet (mac)">
        <p data-a="">
          <Highlight text="Connect Tailnet (Mac) now" />
        </p>
        <p data-b="">
          <Highlight text="Another tailnet (mac) row" />
        </p>
      </SearchMarks.Provider>,
    );
  });

  const marksA = [...host.querySelectorAll("[data-a] mark")].map((el) => el.textContent);
  const marksB = [...host.querySelectorAll("[data-b] mark")].map((el) => el.textContent);
  expect(marksA).toEqual(["Tailnet", "(Mac)"]);
  expect(marksB).toEqual(["tailnet", "(mac)"]);

  await act(async () => {
    root.render(
      <SearchMarks.Provider value="billing">
        <p data-a="">
          <Highlight text="Billing & usage" />
        </p>
      </SearchMarks.Provider>,
    );
  });
  expect([...host.querySelectorAll("[data-a] mark")].map((el) => el.textContent)).toEqual(["Billing"]);

  await act(async () => {
    root.render(
      <SearchMarks.Provider value="">
        <p data-a="">
          <Highlight text="Plain text" />
        </p>
      </SearchMarks.Provider>,
    );
  });
  expect(host.querySelectorAll("mark").length).toBe(0);
  expect(host.querySelector("[data-a]")?.textContent).toBe("Plain text");

  await act(async () => root.unmount());
  host.remove();
});

test("bubbleParts.inlineOrder preserves inline order and appends unplaced media in O(N)", () => {
  const textPart: PromptContentPart = { kind: "text", text: "hello" };
  const placed: PromptContentPart = { kind: "file", name: "a.png", mimeType: "image/png" };
  const unplaced1: PromptContentPart = { kind: "file", name: "b.png", mimeType: "image/png" };
  const unplaced2: PromptContentPart = { kind: "file", name: "c.png", mimeType: "image/png" };
  const parts: PromptContentPart[] = [textPart, placed, unplaced1, unplaced2];

  expect(inlineOrder(parts, [textPart, placed])).toEqual([textPart, placed, unplaced1, unplaced2]);
  expect(inlineOrder(parts, [])).toEqual([placed, unplaced1, unplaced2]);
  expect(inlineOrder([textPart, placed], [textPart, placed])).toEqual([textPart, placed]);
});

test("blockWrap.setBlockWrap skips redundant localStorage writes without masking external clear()", () => {
  const prevDescriptor = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const backing = new Map<string, string>();
  let writes = 0;
  const storage: Storage = {
    get length() {
      return backing.size;
    },
    clear() {
      backing.clear();
    },
    getItem(key: string) {
      return backing.get(key) ?? null;
    },
    key(index: number) {
      return [...backing.keys()][index] ?? null;
    },
    removeItem(key: string) {
      backing.delete(key);
    },
    setItem(key: string, value: string) {
      writes += 1;
      backing.set(key, String(value));
    },
  };
  Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true, writable: true });

  try {
    setBlockWrap("code", true);
    expect(blockWrapOf("code")).toBe(true);
    expect(writes).toBe(1);

    // Repeating the same value skips redundant synchronous localStorage.setItem I/O.
    setBlockWrap("code", true);
    expect(writes).toBe(1);

    // External localStorage.clear() must NOT be masked by an in-memory cache.
    storage.clear();
    setBlockWrap("code", true);
    expect(writes).toBe(2);
    expect(storage.getItem("cmux.agentPane.blockWrap")).not.toBeNull();
  } finally {
    if (prevDescriptor) Object.defineProperty(globalThis, "localStorage", prevDescriptor);
    else Reflect.deleteProperty(globalThis, "localStorage");
  }
});
