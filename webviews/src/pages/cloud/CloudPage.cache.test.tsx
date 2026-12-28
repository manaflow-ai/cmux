// The Cloud page draws its last known machines in the first frame and keeps them on screen through a
// link drop (Leo, 2026-11-14: "i also want all our connectivity stuff to be quiet and load
// faster/percievably load faster / whatever it takes"): a kept list before the owner answers, the
// owner's list in its place once it does, and a drop that says one line above the list only once it
// lasts, then comes back on its own.
import { act } from "react";
import { afterAll, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { LASTING_MS } from "../../ui/lasting";
import { createStrings } from "../shared/i18n";
import { pageError } from "../shared/pageClient";
import { CloudPage } from "./CloudPage";
import table from "./generated/strings.json";
import { MockCloudProvider, sampleMachines } from "./mockProvider";
import { ACTION_RUN, CloudOps } from "./ops";
import { CLOUD_RESTART_MIN_MS, CloudStore } from "./store";
import { teardownDom } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
const globals = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in globals, globals[key]] as const);
Object.assign(globals, replacements);
// JSDOM lays nothing out: a selected row's reveal has nothing to scroll.
dom.window.HTMLElement.prototype.scrollIntoView = () => undefined;
const { createRoot } = await import("react-dom/client");
const strings = createStrings(table);
const settle = async () => {
  for (let i = 0; i < 12; i++) await Promise.resolve();
};

afterAll(async () => {
  jest.useRealTimers();
  await teardownDom(saved, { window: dom.window, scope: globals });
});

/** The key and shape the page keeps its list under (machineCache.ts), written raw so the test reads the format. */
const KEY = "cmux.cloud.machines.v1";

class MemoryStorage {
  readonly items = new Map<string, string>();
  getItem(key: string): string | null {
    return this.items.get(key) ?? null;
  }
  setItem(key: string, value: string): void {
    this.items.set(key, value);
  }
  removeItem(key: string): void {
    this.items.delete(key);
  }
}

function keptList(team: string, names: string[]): MemoryStorage {
  const storage = new MemoryStorage();
  const machines = names.map((name, index) => ({ ...sampleMachines()[0], id: `vm_kept${index}`, name }));
  storage.setItem(KEY, JSON.stringify({ team, machines, revision: 1 }));
  return storage;
}

/** A provider whose account read never answers: the page stays before its first answer. */
class SilentAuthProvider extends MockCloudProvider {
  override async call<R>(op: string, params: unknown): Promise<R> {
    if (op === CloudOps.authStatus) return new Promise<R>(() => undefined);
    return super.call<R>(op, params);
  }
}

/** A provider whose account read answers only when the test lets it: the frame before the owner. */
class HeldAuthProvider extends MockCloudProvider {
  private release?: () => void;
  readonly authHeld = new Promise<void>((resolve) => (this.release = resolve));
  answer(): void {
    this.release?.();
  }
  override async call<R>(op: string, params: unknown): Promise<R> {
    if (op === CloudOps.authStatus) await this.authHeld;
    return super.call<R>(op, params);
  }
}

async function render(store: CloudStore) {
  const rootElement = document.createElement("div");
  document.body.append(rootElement);
  const root = createRoot(rootElement);
  await act(async () => root.render(<CloudPage store={store} strings={strings} />));
  const titles = () =>
    [...rootElement.querySelectorAll(".cloud-machine-title")].map((element) => element.textContent ?? "");
  const unmount = async () => {
    await act(async () => root.unmount());
    rootElement.remove();
  };
  return { rootElement, titles, unmount };
}

test("a kept list shows in the first frame, before the owner answers", async () => {
  const store = new CloudStore(new SilentAuthProvider(), {
    cache: keptList("team_personal", ["kept-one", "kept-two"]),
  });
  const page = await render(store);
  try {
    // No timers and no answer: this is the frame the page opens with.
    expect(page.titles()).toEqual(["kept-one", "kept-two"]);
    expect(page.rootElement.querySelector(".cloud-loading")).toBeNull();
  } finally {
    await page.unmount();
  }
});

test("the owner's list replaces the kept one in place, and is kept for the next open", async () => {
  const storage = keptList("team_personal", ["kept-one"]);
  const provider = new HeldAuthProvider();
  const store = new CloudStore(provider, { cache: storage });
  const page = await render(store);
  try {
    expect(page.titles()).toEqual(["kept-one"]);
    await act(async () => {
      provider.answer();
      await settle();
    });
    expect(page.titles()).toHaveLength(sampleMachines().length);
    expect(page.titles()).not.toContain("kept-one");
    const kept = JSON.parse(storage.getItem(KEY)!) as { team: string; machines: Array<{ id: string }> };
    expect(kept.team).toBe("team_personal");
    expect(kept.machines.map((machine) => machine.id)).toEqual(sampleMachines().map((machine) => machine.id));
  } finally {
    await page.unmount();
  }
});

test("a kept list of another team, or of a signed-out account, never stays", async () => {
  for (const signedIn of [true, false]) {
    const storage = keptList("team_other", ["not-yours"]);
    const store = new CloudStore(new MockCloudProvider({ signedIn }), { cache: storage });
    const page = await render(store);
    try {
      await act(settle);
      expect(page.titles()).not.toContain("not-yours");
      if (!signedIn) expect(storage.getItem(KEY)).toBeNull();
    } finally {
      await page.unmount();
    }
  }
});

test("a link drop keeps the list on screen, says one line only once it lasts, and comes back on its own", async () => {
  jest.useFakeTimers();
  const provider = new MockCloudProvider();
  const store = new CloudStore(provider);
  const page = await render(store);
  try {
    await act(settle);
    const owner = page.titles();
    expect(owner).toHaveLength(sampleMachines().length);
    // The link drops under a read the page makes (a machine's detail).
    provider.offline = true;
    await act(async () => {
      await store.select(owner.length ? sampleMachines()[0].id : undefined);
      await settle();
    });
    expect(store.getSnapshot().connection).toBe("disconnected");
    // Under the grace: the list as it was, and no word about the link.
    expect(page.titles()).toEqual(owner);
    expect(page.rootElement.querySelector(".cloud-disconnected")).toBeNull();
    expect(page.rootElement.querySelector(".cloud-disconnected-line")).toBeNull();
    // Past it: one line above the same list.
    await act(async () => {
      jest.advanceTimersByTime(LASTING_MS);
      await settle();
    });
    expect(page.titles()).toEqual(owner);
    expect(page.rootElement.querySelectorAll(".cloud-disconnected-line").length).toBe(1);
    expect(page.rootElement.querySelector(".cloud-disconnected")).toBeNull();
    // The link is back: the page reads again by itself, with no Retry, and the line goes.
    provider.offline = false;
    await act(async () => {
      for (let wait = 0; wait < 6 && store.getSnapshot().connection !== "connected"; wait++) {
        jest.advanceTimersByTime(CLOUD_RESTART_MIN_MS * 2 ** wait);
        await settle();
      }
    });
    expect(store.getSnapshot().connection).toBe("connected");
    expect(page.titles()).toEqual(owner);
    expect(page.rootElement.querySelector(".cloud-disconnected-line")).toBeNull();
  } finally {
    await page.unmount();
    jest.useRealTimers();
  }
});

test("a machine event that proves the link is back takes the drop's words with it", async () => {
  jest.useFakeTimers();
  const provider = new MockCloudProvider();
  const store = new CloudStore(provider);
  const page = await render(store);
  try {
    await act(settle);
    provider.offline = true;
    await act(async () => {
      await store.select(sampleMachines()[0].id);
      await settle();
    });
    expect(store.getSnapshot().connection).toBe("disconnected");
    provider.offline = false;
    // The owner's next event arrives before the page's own re-read.
    await act(async () => {
      provider.emitUpsert({ ...sampleMachines()[0], name: "api-dev-renamed" });
      await settle();
    });
    expect(store.getSnapshot().connection).toBe("connected");
    expect(store.getSnapshot().error).toBeUndefined();
    expect(page.rootElement.querySelector(".cloud-error")).toBeNull();
  } finally {
    await page.unmount();
    jest.useRealTimers();
  }
});

test("the kept list names its user, and another user's list never stays", async () => {
  // Kept by another user of the same team: the account stream's first event reloads it away.
  const storage = new MemoryStorage();
  storage.setItem(
    KEY,
    JSON.stringify({
      team: "team_personal",
      user: "user_other",
      machines: [{ ...sampleMachines()[0], id: "vm_theirs", name: "theirs" }],
      revision: 1,
    }),
  );
  const store = new CloudStore(new MockCloudProvider(), { cache: storage });
  const page = await render(store);
  try {
    await act(settle);
    await act(settle);
    expect(page.titles()).not.toContain("theirs");
    const kept = JSON.parse(storage.getItem(KEY)!) as { user?: string | null; machines: Array<{ id: string }> };
    expect(kept.user).toBe("user_1");
    expect(kept.machines.map((machine) => machine.id)).not.toContain("vm_theirs");
  } finally {
    await page.unmount();
  }
});

/** The account stream answers only when the test lets it: the list is kept before it names its user. */
class LateAccountProvider extends MockCloudProvider {
  private release?: () => void;
  private readonly authHeld = new Promise<void>((resolve) => (this.release = resolve));
  answer(): void {
    this.release?.();
  }
  override async subscribe<E>(stream: string, onEvent: (data: E, seq: number) => void): Promise<() => void> {
    if (stream === CloudOps.authWatch) await this.authHeld;
    return super.subscribe<E>(stream, onEvent);
  }
}

test("a list kept before the account stream names its user is kept again with it", async () => {
  const storage = new MemoryStorage();
  const provider = new LateAccountProvider();
  const store = new CloudStore(provider, { cache: storage });
  const page = await render(store);
  try {
    await act(settle);
    expect(storage.getItem(KEY)).not.toBeNull();
    await act(async () => {
      provider.answer();
      await settle();
    });
    const kept = JSON.parse(storage.getItem(KEY)!) as { user?: string | null };
    expect(kept.user).toBe("user_1");
  } finally {
    await page.unmount();
  }
});

/** The account read fails for good (not the link): nothing confirms the kept list. */
class RefusedAuthProvider extends MockCloudProvider {
  override async call<R>(op: string, params: unknown): Promise<R> {
    if (op === CloudOps.authStatus) throw pageError("cmux.protocol.invalid_result", "Malformed auth reply");
    return super.call<R>(op, params);
  }
}

test("a kept list leaves when the account read fails for good", async () => {
  const storage = keptList("team_personal", ["kept-one"]);
  const store = new CloudStore(new RefusedAuthProvider(), { cache: storage });
  const page = await render(store);
  try {
    await act(settle);
    expect(page.titles()).not.toContain("kept-one");
    expect(store.getSnapshot().connection).toBe("failed");
    expect(storage.getItem(KEY)).toBeNull();
  } finally {
    await page.unmount();
  }
});

for (const recovery of ["backoff", "event", "snapshot error"] as const) {
  test(`a machine selected during a drop shows its own forwards and snapshots after ${recovery}`, async () => {
    jest.useFakeTimers();
    const provider = new MockCloudProvider();
    const [machine, other] = provider.machines;
    for (const [index, owner] of [other, machine].entries()) {
      provider.forwards.push({
        machine: owner.id,
        port: 3000,
        host: "127.0.0.1",
        localPort: 51000 + index,
        scheme: "http",
        url: `http://127.0.0.1:${51000 + index}/`,
        generation: 1,
        state: "up",
      });
    }
    const store = new CloudStore(provider);
    const page = await render(store);
    try {
      await act(settle);
      const row = [...page.rootElement.querySelectorAll<HTMLElement>(".cloud-machine")].find(
        (node) => node.querySelector(".cloud-machine-title")?.textContent === machine.name,
      );
      if (recovery === "snapshot error") {
        // The snapshot owner answers with a real error while the port read loses the link.
        const call = provider.call.bind(provider);
        provider.call = async <R,>(op: string, params: unknown) => {
          if (provider.offline && op === CloudOps.snapshotList)
            throw pageError("cmux.cloud.upstream_error", "Snapshot list unavailable");
          return call<R>(op, params);
        };
      }
      provider.offline = true;
      await act(async () => {
        row!.click();
        await settle();
      });
      expect(store.getSnapshot().connection).toBe("disconnected");
      expect(store.getSnapshot().selection).toBe(machine.id);
      expect(page.rootElement.querySelector(".cloud-forward")).toBeNull();
      provider.offline = false;
      await act(async () => {
        if (recovery !== "backoff") provider.emitUpsert({ ...other, name: "changed" });
        else jest.advanceTimersByTime(CLOUD_RESTART_MIN_MS);
        await settle();
      });
      expect(store.getSnapshot().connection).toBe("connected");
      expect(store.getSnapshot().selection).toBe(machine.id);
      expect([...page.rootElement.querySelectorAll(".cloud-forward-local")].map((node) => node.textContent)).toEqual([
        "127.0.0.1:51001",
      ]);
      if (recovery === "snapshot error") {
        expect(store.getSnapshot().errorCode).toBe("cmux.cloud.upstream_error");
        expect(page.rootElement.querySelector(".cloud-snapshot")).toBeNull();
      } else expect(page.rootElement.querySelector(".cloud-snapshot")?.textContent).toContain("before upgrade");
      // A second machine event and the old retry timer must not replay the recovery.
      await act(async () => {
        provider.emitUpsert({ ...machine, name: "renamed" });
        jest.advanceTimersByTime(CLOUD_RESTART_MIN_MS);
        await settle();
      });
      expect(provider.calls.filter(({ op }) => op === CloudOps.portList).map(({ params }) => params)).toEqual([
        { machine: machine.id },
        { machine: machine.id },
      ]);
      expect(provider.calls.some(({ op }) => op === CloudOps.portForward || op === CloudOps.browserOpen)).toBe(false);
    } finally {
      await page.unmount();
      jest.useRealTimers();
    }
  });
}

for (const next of ["create", "switch machine", "create before a late error"] as const) {
  test(`a delayed reconnect snapshot read cannot undo a newer choice: ${next}`, async () => {
    jest.useFakeTimers();
    const provider = new MockCloudProvider();
    const [first, second] = provider.machines;
    const store = new CloudStore(provider);
    const page = await render(store);
    const click = async (selector: string) => {
      await act(async () => {
        page.rootElement.querySelector<HTMLElement>(selector)!.click();
        await settle();
      });
    };
    const snapshots = () => [...page.rootElement.querySelectorAll(".cloud-snapshot")].map((node) => node.textContent);
    let release!: () => void;
    const held = new Promise<void>((resolve) => (release = resolve));
    try {
      await act(settle);
      provider.offline = true;
      await click(".cloud-machine");
      expect(store.getSnapshot().selection).toBe(first.id);
      expect(store.getSnapshot().connection).toBe("disconnected");

      // Capture the owner's answer before a later click changes the selection or the list.
      const call = provider.call.bind(provider);
      let captured = false;
      provider.call = async <R,>(op: string, params: unknown) => {
        const answer = await call<R>(op, params);
        if (!captured && op === CloudOps.snapshotList && (params as { machine?: string }).machine === first.id) {
          captured = true;
          await held;
          if (next === "create before a late error") throw pageError("cmux.protocol.transport", "old link lost");
        }
        return answer;
      };
      provider.offline = false;
      await act(async () => {
        provider.emitUpsert({ ...first, name: "changed" });
        await settle();
      });
      expect(captured).toBe(true);
      expect(snapshots()).toHaveLength(0);
      expect(store.getSnapshot().detail?.ports).toEqual([]);
      if (next === "switch machine") {
        await click(".cloud-machine:not(.selected)");
        expect(store.getSnapshot().selection).toBe(second.id);
        expect(snapshots()[0]).toContain("warm cache");
      } else {
        await click(".cloud-snapshot-create");
        expect(snapshots()).toHaveLength(3);
        expect(provider.snapshots.filter((snapshot) => snapshot.machine === first.id)).toHaveLength(3);
      }
      const shown = snapshots();
      await act(async () => {
        release();
        await settle();
      });
      expect(snapshots()).toEqual(shown);
      expect(store.getSnapshot().selection).toBe(next === "switch machine" ? second.id : first.id);
      expect(store.getSnapshot().connection).toBe("connected");
      expect(store.getSnapshot().error).toBeUndefined();
      expect(provider.calls.filter(({ op }) => op === ACTION_RUN)).toHaveLength(next === "switch machine" ? 0 : 1);
    } finally {
      release();
      await page.unmount();
      jest.useRealTimers();
    }
  });
}
