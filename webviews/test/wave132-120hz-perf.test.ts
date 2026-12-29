import { describe, expect, it } from "bun:test";
import { PromptText } from "../src/agent-session/acpmux/composer/promptText";
import {
  composerSettingsSnapshot,
  DEFAULT_COMPOSER,
  readComposerSettings,
  setComposerSettings,
  subscribeComposerSettings,
} from "../src/agent-session/acpmux/composerSettings";
import {
  configureRunElsewhere,
  decodeChunk,
  firstMachine,
  inBackground,
  resetHostRelays,
  RunElsewhereStore,
} from "../src/agent-session/acpmux/conversation/runElsewhereModel";
import { loadNewTab, resetNewTabForTests } from "../src/agent-session/acpmux/newtab/newTabLoader";
import { CheckpointClient } from "../src/agent-session/acpmux/checkpoints/client";
import { ScheduledBook } from "../src/pages/home-channels/scheduled";
import { EnvironmentStore } from "../src/pages/cloud/environmentStore";

describe("Wave 132 120Hz perf regressions", () => {
  it("PromptText uses COW listener snapshots and re-entrant unsubscribe safety", () => {
    const prompt = new PromptText("");
    const calls: string[] = [];
    let unsubB: (() => void) | undefined;
    const unsubA = prompt.subscribe(() => {
      calls.push("A");
      unsubB?.();
    });
    unsubB = prompt.subscribe(() => {
      calls.push("B");
    });

    const textCalls: string[] = [];
    let unsubTextB: (() => void) | undefined;
    const unsubTextA = prompt.subscribeText(() => {
      textCalls.push("tA");
      unsubTextB?.();
    });
    unsubTextB = prompt.subscribeText(() => {
      textCalls.push("tB");
    });

    prompt.set("hello", 5);
    expect(calls).toEqual(["A"]);
    expect(textCalls).toEqual(["tA"]);

    prompt.set("hello!", 6);
    expect(calls).toEqual(["A", "A"]);
    expect(textCalls).toEqual(["tA", "tA"]);

    unsubA();
    unsubTextA();
  });

  it("composerSettings avoids redundant parsing and notifies via COW snapshots", () => {
    setComposerSettings(DEFAULT_COMPOSER);
    const parsed = readComposerSettings({ dictationSource: "superwhisper", attachmentView: "both" });
    expect(parsed.dictationSource).toBe("superwhisper");
    expect(parsed.attachmentView).toBe("inline");

    const hits: string[] = [];
    let unsub2: (() => void) | undefined;
    const unsub1 = subscribeComposerSettings(() => {
      hits.push("1");
      unsub2?.();
    });
    unsub2 = subscribeComposerSettings(() => {
      hits.push("2");
    });

    setComposerSettings({ showDictation: false, attachmentView: "strip", followUpMode: "queue" });
    expect(hits).toEqual(["1"]);
    expect(composerSettingsSnapshot().showDictation).toBe(false);
    expect(composerSettingsSnapshot().attachmentView).toBe("strip");
    expect(composerSettingsSnapshot().followUpMode).toBe("queue");

    // Identical update should not notify.
    setComposerSettings({ showDictation: false });
    expect(hits).toEqual(["1"]);

    unsub1();
    setComposerSettings(DEFAULT_COMPOSER);
  });

  it("RunElsewhereStore and helpers handle COW notifications, single-pass firstMachine, and streaming decode", () => {
    resetHostRelays();
    configureRunElsewhere(false);
    configureRunElsewhere(true);
    configureRunElsewhere(false);

    const store = new RunElsewhereStore();
    const rowCalls: string[] = [];
    let unsubRow2: (() => void) | undefined;
    const unsubRow1 = store.subscribe("call-1", () => {
      rowCalls.push("r1");
      unsubRow2?.();
    });
    unsubRow2 = store.subscribe("call-1", () => {
      rowCalls.push("r2");
    });

    store.set("call-1", { phase: "loading" });
    expect(rowCalls).toEqual(["r1"]);
    expect(store.get("call-1")).toEqual({ phase: "loading" });

    const relayCalls: string[] = [];
    let unsubRelay2: (() => void) | undefined;
    const unsubRelay1 = store.subscribeRelays(() => {
      relayCalls.push("x1");
      unsubRelay2?.();
    });
    unsubRelay2 = store.subscribeRelays(() => {
      relayCalls.push("x2");
    });
    store.hostRefused();
    expect(relayCalls).toEqual(["x1"]);
    expect(store.relays()).toBe(false);

    expect(
      firstMachine(
        [
          { name: "down", ok: false },
          { name: "alpha", ok: true },
          { name: "beta", ok: true },
        ],
        "beta",
      ),
    ).toBe("beta");
    expect(
      firstMachine(
        [
          { name: "down", ok: false },
          { name: "alpha", ok: true },
        ],
        "missing",
      ),
    ).toBe("alpha");
    expect(inBackground({ inputSummary: '{"run_in_background": true}' })).toBe(true);
    expect(inBackground({ inputSummary: '{"cmd":"ls"}' })).toBe(false);
    expect(decodeChunk(new TextDecoder(), btoa("hi"))).toBe("hi");

    unsubRow1();
    unsubRelay1();
    resetHostRelays();
  });

  it("newTabLoader, CheckpointClient, ScheduledBook, and EnvironmentStore preserve semantics with COW notifications", async () => {
    const fakeModules = {
      screen: {} as Awaited<ReturnType<typeof loadNewTab>>["screen"],
      page: {} as Awaited<ReturnType<typeof loadNewTab>>["page"],
    };
    resetNewTabForTests(async () => fakeModules);
    const loaded = await loadNewTab();
    expect(loaded).toBe(fakeModules);
    resetNewTabForTests();

    const cpStore = new Map<string, unknown>();
    const cp = new CheckpointClient(async () => ({}), {
      async get(key) {
        return cpStore.get(key);
      },
      async set(key, value) {
        cpStore.set(key, value);
      },
      async delete(key) {
        cpStore.delete(key);
      },
    });
    const cpCalls: string[] = [];
    let unsubCp2: (() => void) | undefined;
    const unsubCp1 = cp.subscribe(() => {
      cpCalls.push("c1");
      unsubCp2?.();
    });
    unsubCp2 = cp.subscribe(() => {
      cpCalls.push("c2");
    });
    cp.select({ cwd: "/tmp/repo" });
    expect(cpCalls).toEqual(["c1"]);
    unsubCp1();

    const book = new ScheduledBook(null, () => undefined);
    const bookCalls: string[] = [];
    const unsubBook = book.subscribe(() => bookCalls.push("b"));
    expect(book.list("conv-1")).toEqual([]);
    unsubBook();

    const envStore = new EnvironmentStore({
      async list() {
        return [];
      },
      async get() {
        throw new Error("unused");
      },
      async update() {
        throw new Error("unused");
      },
      async derive() {
        return { setup: { script: "" } };
      },
    });
    const envCalls: number[] = [];
    const unsubEnv = envStore.subscribe(() => envCalls.push(envStore.getSnapshot().open ? 1 : 0));
    envStore.close();
    expect(envCalls).toEqual([0]);
    unsubEnv();
  });
});
