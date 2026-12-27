import { afterAll, expect, test } from "bun:test";
import { installDom } from "../src/pages/settings/testDom";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { installPageKey, pageIsKey, watchPageKey } from "../src/agent-session/acpmux/pageKey";
import { approvedPlanClosed, rememberApprovedPlanClosed } from "../src/agent-session/acpmux/approvedPlan";
import { saveProjectCloudOptions } from "../src/agent-session/acpmux/cloudOptions/chatCloudOptions";
import { resetDetails, setDetail } from "../src/pages/home-channels/presentation";

const restore = installDom();
afterAll(() => restore());

const flushMicrotasks = async () => {
  for (let i = 0; i < 8; i += 1) await Promise.resolve();
};

function withMockLocalStorage(run: (ctx: { storage: Storage; writes: () => number; clear: () => void }) => void) {
  const prevDescriptor = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const prevWindowDescriptor = Object.getOwnPropertyDescriptor(window, "localStorage");
  const backing = new Map<string, string>();
  let count = 0;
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
      count += 1;
      backing.set(key, String(value));
    },
  };
  Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true, writable: true });
  Object.defineProperty(window, "localStorage", { value: storage, configurable: true, writable: true });
  try {
    run({ storage, writes: () => count, clear: () => backing.clear() });
  } finally {
    if (prevDescriptor) Object.defineProperty(globalThis, "localStorage", prevDescriptor);
    else Reflect.deleteProperty(globalThis, "localStorage");
    if (prevWindowDescriptor) Object.defineProperty(window, "localStorage", prevWindowDescriptor);
    else Reflect.deleteProperty(window, "localStorage");
  }
}

test("installPageKey marks page inactive on data-cmux-page-hidden, ignores focus while parked, and restores on unpark", async () => {
  const origHasFocus = document.hasFocus;
  document.hasFocus = () => true;
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);

  const states: boolean[] = [];
  const stopInstall = installPageKey(document);
  const stopWatch = watchPageKey(() => states.push(pageIsKey(document)), document);
  try {
    expect(pageIsKey(document)).toBe(true);

    document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await flushMicrotasks();
    expect(pageIsKey(document)).toBe(false);

    // Focus while parked must not flip pageIsKey back to true.
    window.dispatchEvent(new window.Event("focus"));
    await flushMicrotasks();
    expect(pageIsKey(document)).toBe(false);

    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushMicrotasks();
    expect(pageIsKey(document)).toBe(true);
    expect(states).toEqual([false, true]);
  } finally {
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    stopWatch();
    stopInstall();
    document.hasFocus = origHasFocus;
  }
});

test("approvedPlan, chatCloudOptions, and home-channels presentation skip unchanged localStorage writes without masking clear()", () => {
  withMockLocalStorage(({ writes, clear }) => {
    rememberApprovedPlanClosed("chat-1:perm-1");
    expect(approvedPlanClosed("chat-1:perm-1")).toBe(true);
    expect(writes()).toBe(1);

    // Identical write skips redundant localStorage.setItem I/O.
    rememberApprovedPlanClosed("chat-1:perm-1");
    expect(writes()).toBe(1);

    // External clear() is never masked.
    clear();
    rememberApprovedPlanClosed("chat-1:perm-1");
    expect(writes()).toBe(2);

    const beforeCloud = writes();
    saveProjectCloudOptions("/repo/a", { environment: "env-1" });
    expect(writes()).toBe(beforeCloud + 1);
    saveProjectCloudOptions("/repo/a", { environment: "env-1" });
    expect(writes()).toBe(beforeCloud + 1);
    clear();
    saveProjectCloudOptions("/repo/a", { environment: "env-1" });
    expect(writes()).toBe(beforeCloud + 2);

    resetDetails();
    const beforeDetail = writes();
    setDetail("conv-1", "messages");
    expect(writes()).toBe(beforeDetail + 1);
    setDetail("conv-1", "messages");
    expect(writes()).toBe(beforeDetail + 1);
    clear();
    setDetail("conv-1", "messages");
    expect(writes()).toBe(beforeDetail + 2);
    resetDetails();
  });
});
