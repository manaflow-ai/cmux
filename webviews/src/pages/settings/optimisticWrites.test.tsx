// cmux-web-test-timeout: 600
// Every setting moves before the host answers (Mac Settings audit, 2026-12-15). The host holds
// every write (`cmux.settings.set`, `.reset`) and the durable history read until the test lets
// them go, so a control that waits on any of them shows its old value here and fails.
//
// - Every schema row, through the store: the new value is in the page state when `set` returns.
// - Every switch, menu, slider and radio drawn on every Settings page: its DOM shows the new value
//   in the same commit as the gesture, within LATENCY_BUDGET_MS (React's own work in jsdom; the
//   app's is lower). Each prints a SETTINGS_CONTROL line (pane, key, kind, ms).
// - Fast changes never show an older value again: an earlier write's answer and its read, which
//   come back while a newer write of the row is out, leave the newer value showing.
// - A refusal takes back only its own write and marks the row.
// - A row's writes reach the owner in order, and ones that waited behind a newer one are skipped.
// - A slider drag keeps one preview at a time on the host, and its end drops a waiting step.
// - Reset All goes after earlier writes, and writes it overtook are not sent after it.
// - A write still waiting when the page closes is sent; two fast picks on an Appearance row are
//   one undo step; a host-op control holds the pick until its op ends.
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { act } = await import("react");
const { renderPage, settle } = await import("./testing");
const { SettingsStore } = await import("./store");
const { schema } = await import("./schema");
const { shownCategories } = await import("./categories");
const { tracksAppearance } = await import("./appearanceUndo");
const { TransportError } = await import("./transport");
type SettingsClient = import("./ops").SettingsClient;
type ListRow = import("./ops").ListRow;
type ChangeEvent = import("./transport").ChangeEvent;
type SettingsTransport = import("./transport").SettingsTransport;

/** React's own time from a gesture to the commit that shows it, in jsdom (development React). A
 * control over it is slow; one that does not show the value at all is not optimistic. Loose for a
 * loaded fleet worker: a control that waits on the host never shows its value here at all. */
const LATENCY_BUDGET_MS = 250;
/** The median control's: a change that re-renders the whole page per gesture moves this first. */
const MEDIAN_BUDGET_MS = 25;

/** The host ops a write waits on. */
const HELD = new Set(["cmux.settings.set", "cmux.settings.reset", "cmux.settings.reset_all", "cmux.settings.history"]);

/** A page client whose writes (and history reads) wait until `release()`. */
function holding() {
  const waiting: Array<() => void> = [];
  const calls: Array<{ op: string; params: unknown }> = [];
  return {
    calls,
    release() {
      for (const go of waiting.splice(0)) go();
    },
    wrap(client: SettingsClient): SettingsClient {
      return {
        call<R>(op: string, params: unknown, opts?: { signal?: AbortSignal }): Promise<R> {
          calls.push({ op, params });
          if (!HELD.has(op)) return client.call<R>(op, params, opts);
          return new Promise<R>((resolve, reject) => {
            waiting.push(() => void client.call<R>(op, params, opts).then(resolve, reject));
          });
        },
        subscribe: (stream, onEvent) => client.subscribe(stream, onEvent),
      };
    },
  };
}

// Rows a gesture cannot write from the page alone: each one opens its own confirmation or picker
// first (a person answers it), so its value moves only when that answer comes. Each says why.
const ASKS_FIRST: Readonly<Record<string, string>> = {
  "app.sendAnonymousTelemetry": "turning it on asks for consent first (ConsentPrompt)",
};

type Sample = { pane: string; key: string; kind: string; ms: number; shown: boolean };

function report(sample: Sample): void {
  console.log(`::notice::SETTINGS_CONTROL ${JSON.stringify({ ...sample, ms: +sample.ms.toFixed(2) })}`);
}

/** Runs `gesture` in one act and times it: the commit it schedules lands before act returns. */
async function timed(gesture: () => void): Promise<number> {
  const start = performance.now();
  await act(async () => {
    gesture();
  });
  return performance.now() - start;
}

function rowKey(element: Element): string {
  return element.closest("[data-row-key]")?.getAttribute("data-row-key") ?? "?";
}

function setNative(element: HTMLInputElement | HTMLSelectElement, value: string): void {
  const proto = Object.getPrototypeOf(element) as object;
  Object.getOwnPropertyDescriptor(proto, "value")!.set!.call(element, value);
}

test("every control on every Settings page shows its new value before the host answers", async () => {
  const samples: Sample[] = [];
  for (const category of shownCategories(true)) {
    const host = holding();
    const page = await renderPage({ path: `/settings/${category.id}`, client: host.wrap });
    try {
      const container = page.container;
      const done = new Set<string>();
      const once = (element: Element, kind: string) => {
        const id = `${rowKey(element)}:${kind}`;
        if (done.has(id) || ASKS_FIRST[rowKey(element)]) return false;
        done.add(id);
        return true;
      };
      for (const control of container.querySelectorAll<HTMLButtonElement>("[data-row-key] button[role=switch]")) {
        if (control.disabled || !control.isConnected || !once(control, "switch")) continue;
        const was = control.getAttribute("aria-checked");
        const ms = await timed(() => control.click());
        samples.push({
          pane: category.id,
          key: rowKey(control),
          kind: "switch",
          ms,
          shown: control.getAttribute("aria-checked") !== was,
        });
      }
      for (const control of container.querySelectorAll<HTMLSelectElement>("[data-row-key] select.ui-select-native")) {
        if (control.disabled || !control.isConnected || !once(control, "menu")) continue;
        const pick = [...control.options].find(
          (option) => !option.disabled && option.value !== control.value && option.value !== "__custom__",
        );
        if (!pick) continue;
        const ms = await timed(() => {
          setNative(control, pick.value);
          control.dispatchEvent(new window.Event("change", { bubbles: true }));
        });
        samples.push({
          pane: category.id,
          key: rowKey(control),
          kind: "menu",
          ms,
          shown: control.value === pick.value,
        });
      }
      for (const control of container.querySelectorAll<HTMLInputElement>("[data-row-key] input[type=range]")) {
        if (control.disabled || !control.isConnected || !once(control, "slider")) continue;
        const min = Number(control.min);
        const max = Number(control.max);
        const next = String(Number(control.value) === max ? min : max);
        // A drag step, then the release that writes it: the thumb stays on it through both.
        const step = await timed(() => {
          setNative(control, next);
          control.dispatchEvent(new window.Event("input", { bubbles: true }));
        });
        const shownOnStep = Number(control.value) === Number(next);
        const ms = await timed(() => control.dispatchEvent(new window.Event("change", { bubbles: true })));
        samples.push({
          pane: category.id,
          key: rowKey(control),
          kind: "slider",
          ms: Math.max(step, ms),
          shown: shownOnStep && Number(control.value) === Number(next),
        });
      }
      const groups = new Set<string>();
      for (const control of container.querySelectorAll<HTMLInputElement>("[data-row-key] input[type=radio]")) {
        if (control.disabled || control.checked || !control.isConnected || groups.has(control.name)) continue;
        if (!once(control, `radio:${control.name}`)) continue;
        groups.add(control.name);
        const ms = await timed(() => control.click());
        samples.push({ pane: category.id, key: rowKey(control), kind: "radio", ms, shown: control.checked });
      }
    } finally {
      host.release();
      await settle();
      page.unmount();
    }
  }
  for (const sample of samples) report(sample);
  // CMUX_SETTINGS_SWEEP_OUT: also write the samples there (the audit's before/after table).
  if (process.env.CMUX_SETTINGS_SWEEP_OUT) {
    const { writeFileSync } = await import("node:fs");
    writeFileSync(process.env.CMUX_SETTINGS_SWEEP_OUT, JSON.stringify(samples));
  }
  // CMUX_SETTINGS_SWEEP_REPORT_ONLY=1: measure a tree without asserting (a base build's numbers).
  if (process.env.CMUX_SETTINGS_SWEEP_REPORT_ONLY === "1") return;
  // The sweep reached the page's controls (a page that stopped drawing them would pass vacuously).
  expect(samples.length).toBeGreaterThan(60);
  for (const kind of ["switch", "menu", "slider", "radio"])
    expect(samples.some((sample) => sample.kind === kind)).toBe(true);
  const sorted = samples.map((sample) => sample.ms).sort((a, b) => a - b);
  expect(sorted[Math.floor(sorted.length / 2)]!).toBeLessThan(MEDIAN_BUDGET_MS);
  const late = samples.filter((sample) => !sample.shown || sample.ms > LATENCY_BUDGET_MS);
  expect(
    late.map(
      (sample) =>
        `${sample.pane} ${sample.key} ${sample.kind} ${sample.shown ? `${sample.ms.toFixed(1)}ms` : "not shown"}`,
    ),
  ).toEqual([]);
}, 300_000);

/** An owner in memory whose writes wait for `answer()`, in any order the test picks. */
function memoryOwner() {
  const values = new Map<string, unknown>();
  const writes: Array<{ key: string; value: unknown; answer(refuse?: string): void }> = [];
  let revision = 1;
  let changed: ((event: ChangeEvent) => void) | null = null;
  const transport: SettingsTransport = {
    async get() {
      const rows: ListRow[] = schema.rows.map((row) => ({
        key: row.key,
        value: values.has(row.key) ? values.get(row.key) : row.default,
        default: row.default,
        customized: values.has(row.key),
        managed: null,
      }));
      return { rows, snapshot: { revision, schema_hash: "", effective: {}, managed: {}, diagnostics: [] } };
    },
    set(key, value) {
      return new Promise<number>((resolve, reject) => {
        writes.push({
          key,
          value,
          answer(refuse) {
            if (refuse) return reject(new TransportError({ code: refuse, message: "refused" }));
            values.set(key, value);
            revision += 1;
            resolve(revision);
            changed?.({ keys: [key], revision });
          },
        });
      });
    },
    async reset(key) {
      if (key === "all") values.clear();
      else values.delete(key);
      revision += 1;
      return revision;
    },
    async subscribe(listener) {
      changed = listener.changed;
      return () => (changed = null);
    },
  };
  return { values, writes, transport };
}

/** The host's own ops: the durable history read never answers (a write must not wait on it). */
const silentHost: SettingsClient = {
  call: (op) =>
    op === "cmux.settings.history"
      ? new Promise(() => {})
      : Promise.reject({ code: "cmux.protocol.unknown_op", message: "none" }),
  subscribe: () => Promise.reject(new Error("none")),
};

const drain = async () => {
  for (let index = 0; index < 5; index += 1) await new Promise((resolve) => setTimeout(resolve, 0));
};

/** A value the row takes that differs from its default, for the store sweep (the store does not
 * validate; the owner does). */
function otherValue(row: (typeof schema.rows)[number]): unknown {
  // The page draws this row's value through its own resolver (composeState), which reads a placement.
  if (row.key === "agentPane.display.harnessPlacement") return "left";
  if (typeof row.default === "boolean") return !row.default;
  if (typeof row.default === "number") return row.default + 1;
  if (typeof row.default === "string") return `${row.default}-probe`;
  return { probe: row.key };
}

test("every schema row's write is in the page state when set returns, history read or not", async () => {
  const owner = memoryOwner();
  const store = new SettingsStore(silentHost, { transport: owner.transport });
  await store.start();
  const slow: string[] = [];
  let tracked = 0;
  for (const row of schema.rows) {
    const value = otherValue(row);
    void store.set(row.key, value);
    // No await: a control's next frame reads exactly this.
    if (!Object.is(store.getSnapshot().rows.get(row.key)?.value, value)) slow.push(row.key);
    if (tracksAppearance(row.key)) tracked += 1;
  }
  if (process.env.CMUX_SETTINGS_STORE_OUT) {
    const { writeFileSync } = await import("node:fs");
    writeFileSync(process.env.CMUX_SETTINGS_STORE_OUT, JSON.stringify({ rows: schema.rows.length, slow }));
  }
  if (process.env.CMUX_SETTINGS_SWEEP_REPORT_ONLY === "1") return store.dispose();
  expect(tracked).toBeGreaterThan(20);
  expect(slow).toEqual([]);
  store.dispose();
}, 120_000);

const KEY = "history.commandRetentionDays";

test("fast changes never show an older value again", async () => {
  const owner = memoryOwner();
  const store = new SettingsStore(silentHost, { transport: owner.transport });
  await store.start();
  const seen: unknown[] = [];
  store.subscribe(() => {
    const value = store.getSnapshot().rows.get(KEY)?.value;
    if (seen.at(-1) !== value) seen.push(value);
  });
  const first = store.set(KEY, 41);
  await drain();
  const second = store.set(KEY, 42);
  await drain();
  // The first write's answer, its change event and its read land while the second is out.
  owner.writes[0]!.answer();
  await first;
  await drain();
  expect(store.getSnapshot().rows.get(KEY)?.value).toBe(42);
  owner.writes[1]!.answer();
  await second;
  expect(store.getSnapshot().rows.get(KEY)?.value).toBe(42);
  expect(seen).toEqual([41, 42]);
  store.dispose();
});

test("a refusal takes back only its own write and marks the row", async () => {
  const owner = memoryOwner();
  const store = new SettingsStore(silentHost, { transport: owner.transport });
  await store.start();
  const before = store.getSnapshot().rows.get(KEY)?.value;
  const refused = store.set(KEY, 41);
  await drain();
  owner.writes[0]!.answer("cmux.settings.invalid");
  expect((await refused).ok).toBe(false);
  expect(store.getSnapshot().rows.get(KEY)?.value).toBe(before);
  expect(store.getSnapshot().errors.get(KEY)?.code).toBe("invalid");
  // Another row's write in flight keeps showing through this row's refusal.
  const other = store.set("history.terminalCommands", true);
  const again = store.set(KEY, 43);
  await drain();
  owner.writes.find((write) => write.key === KEY && write.value === 43)!.answer("cmux.settings.invalid");
  await again;
  expect(store.getSnapshot().rows.get("history.terminalCommands")?.value).toBe(true);
  owner.writes.find((write) => write.key === "history.terminalCommands")!.answer();
  await other;
  store.dispose();
});

test("a row's writes reach the owner in order; one a newer write overtook is skipped", async () => {
  const owner = memoryOwner();
  const store = new SettingsStore(silentHost, { transport: owner.transport });
  await store.start();
  const results = [41, 42, 43, 44].map((value) => store.set(KEY, value));
  await drain();
  // Only the first went; the rest wait behind it.
  expect(owner.writes.map((write) => write.value)).toEqual([41]);
  owner.writes[0]!.answer();
  await drain();
  // 42 and 43 were overtaken while they waited: the owner gets 44 next.
  expect(owner.writes.map((write) => write.value)).toEqual([41, 44]);
  expect(store.getSnapshot().rows.get(KEY)?.value).toBe(44);
  owner.writes[1]!.answer();
  for (const result of await Promise.all(results)) expect(result.ok).toBe(true);
  expect(owner.values.get(KEY)).toBe(44);
  expect(store.getSnapshot().rows.get(KEY)?.value).toBe(44);
  store.dispose();
});

test("a slider drag keeps one preview at a time on the host and ends on the last step", async () => {
  const previews: Array<{ value: unknown; answer(): void }> = [];
  const client: SettingsClient = {
    call: (op, params) => {
      if (op === "cmux.settings.preview") {
        return new Promise((resolve) =>
          previews.push({ value: (params as { value: unknown }).value, answer: () => resolve({} as never) }),
        );
      }
      return Promise.reject({ code: "cmux.protocol.unknown_op", message: "none" });
    },
    subscribe: () => Promise.reject(new Error("none")),
  };
  const owner = memoryOwner();
  const store = new SettingsStore(client, { transport: owner.transport });
  await store.start();
  for (let step = 0; step <= 60; step += 1) store.preview("appearance.backgroundOpacity", step / 60);
  // The page shows every step itself (liveValue); the host gets the first and then the newest.
  expect(store.liveValue("appearance.backgroundOpacity")).toBe(1);
  expect(previews.map((preview) => preview.value)).toEqual([0]);
  previews[0]!.answer();
  await drain();
  expect(previews.map((preview) => preview.value)).toEqual([0, 1]);
  store.dispose();
});

test("a host-op control shows the pick at once and the host's state once its op ends", async () => {
  const { useHeldValue } = await import("./heldValue");
  const { createElement, useState } = await import("react");
  const { renderCard } = await import("./testing");
  const answers: Array<() => void> = [];
  let setHost: (value: string) => void = () => {};
  let pick: (value: string) => void = () => {};
  function Probe() {
    const [host, setHostValue] = useState("a");
    const [shown, hold] = useHeldValue(host);
    setHost = setHostValue;
    pick = (value) => hold(value, () => new Promise<void>((resolve) => answers.push(resolve)));
    return createElement("output", { "data-shown": shown });
  }
  const page = await renderCard(createElement(Probe));
  const shown = () => page.container.querySelector("output")!.getAttribute("data-shown");
  try {
    await act(async () => pick("b"));
    expect(shown()).toBe("b");
    // Refused (the host's re-read still says "a", as a refusal that comes back as state does).
    await act(async () => answers.shift()!());
    expect(shown()).toBe("a");
    // Taken: the host's re-read lands before the op ends, so nothing flickers in between.
    await act(async () => pick("c"));
    await act(async () => setHost("c"));
    expect(shown()).toBe("c");
    await act(async () => answers.shift()!());
    expect(shown()).toBe("c");
    // Two fast picks: the first one's end does not take the second one back.
    await act(async () => pick("d"));
    await act(async () => pick("e"));
    await act(async () => answers.shift()!());
    expect(shown()).toBe("e");
    // The host normalized the pick: its state wins once the op ends.
    await act(async () => setHost("E"));
    await act(async () => answers.shift()!());
    expect(shown()).toBe("E");
  } finally {
    page.unmount();
  }
});

test("Reset All goes after the writes made before it, and a write it overtook never shows again", async () => {
  const owner = memoryOwner();
  const store = new SettingsStore(silentHost, { transport: owner.transport });
  await store.start();
  const fallback = store.getSnapshot().rows.get(KEY)?.value;
  const first = store.set(KEY, 41);
  const second = store.set(KEY, 42);
  const reset = store.resetAll();
  await drain();
  // The reset waits for the row's write that is out; the page already shows the defaults.
  expect(store.getSnapshot().rows.get(KEY)?.value).toBe(fallback);
  owner.writes[0]!.answer();
  await Promise.all([first, second, reset]);
  await drain();
  // 42 was made before the reset: the owner never gets it after the reset.
  expect(owner.writes.map((write) => write.value)).toEqual([41]);
  expect(owner.values.has(KEY)).toBe(false);
  expect(store.getSnapshot().rows.get(KEY)?.value).toBe(fallback);
  // A row's write made after the reset goes after it.
  const after = store.set(KEY, 45);
  await drain();
  owner.writes[1]!.answer();
  await after;
  expect(owner.values.get(KEY)).toBe(45);
  store.dispose();
});

test("a write still waiting when the page closes reaches the owner", async () => {
  const owner = memoryOwner();
  const store = new SettingsStore(silentHost, { transport: owner.transport });
  await store.start();
  const first = store.set(KEY, 41);
  const second = store.set(KEY, 42);
  await drain();
  store.dispose();
  owner.writes[0]!.answer();
  await first;
  await drain();
  expect(owner.writes.map((write) => write.value)).toEqual([41, 42]);
  owner.writes[1]!.answer();
  expect((await second).ok).toBe(true);
  expect(owner.values.get(KEY)).toBe(42);
});

test("two fast picks on an Appearance row are one undo step", async () => {
  let answerHistory: () => void = () => {};
  const client: SettingsClient = {
    call: (op) =>
      op === "cmux.settings.history"
        ? new Promise((_, reject) => {
            // The first head read is out while the second pick is made; then the host has no history.
            answerHistory = () => reject({ code: "cmux.protocol.unknown_op", message: "none" });
          })
        : Promise.reject({ code: "cmux.protocol.unknown_op", message: "none" }),
    subscribe: () => Promise.reject(new Error("none")),
  };
  const owner = memoryOwner();
  const store = new SettingsStore(client, { transport: owner.transport });
  await store.start();
  const DENSITY = "appearance.density";
  expect(tracksAppearance(DENSITY)).toBe(true);
  const original = store.getSnapshot().rows.get(DENSITY)?.value;
  const first = store.set(DENSITY, "compact");
  const second = store.set(DENSITY, "spacious");
  expect(store.getSnapshot().rows.get(DENSITY)?.value).toBe("spacious");
  answerHistory();
  await drain();
  // Only the newest pick goes to the owner.
  expect(owner.writes.map((write) => write.value)).toEqual(["spacious"]);
  owner.writes[0]!.answer();
  await Promise.all([first, second]);
  await drain();
  const step = store.appearance.takeUndo();
  expect(step).toBeTruthy();
  expect(JSON.stringify(step)).toContain(JSON.stringify(original));
  expect(JSON.stringify(step)).toContain("spacious");
  expect(store.appearance.takeUndo()).toBeFalsy();
  store.dispose();
});

test("a slider's end drops the step still waiting for the host", async () => {
  const sent: Array<{ op: string; value?: unknown }> = [];
  let answer: () => void = () => {};
  const client: SettingsClient = {
    call: (op, params) => {
      sent.push({ op, value: (params as { value?: unknown }).value });
      if (op === "cmux.settings.preview") return new Promise((resolve) => (answer = () => resolve({} as never)));
      return Promise.reject({ code: "cmux.protocol.unknown_op", message: "none" });
    },
    subscribe: () => Promise.reject(new Error("none")),
  };
  const owner = memoryOwner();
  const store = new SettingsStore(client, { transport: owner.transport });
  await store.start();
  sent.length = 0;
  store.preview("appearance.backgroundOpacity", 0.2);
  store.preview("appearance.backgroundOpacity", 0.6);
  store.previewEnd("appearance.backgroundOpacity");
  answer();
  await drain();
  // The waiting 0.6 is not sent after the end (it would show again over the written value).
  expect(sent.filter((call) => call.op === "cmux.settings.preview").map((call) => call.value)).toEqual([0.2]);
  expect(sent.some((call) => call.op === "cmux.settings.preview.end")).toBe(true);
  store.dispose();
});
