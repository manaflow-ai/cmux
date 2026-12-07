import { expect, test } from "bun:test";
import { CLOUD_WAKE_HINT_VERSION, CloudWakeHint, cloudWakeHintTarget, cloudWakeShown } from "./cloudWakeHint";

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

test("a focus forwards the versioned raw signal for the shown machine", async () => {
  const calls: unknown[] = [];
  const hint = new CloudWakeHint({ call: async (method, params) => calls.push({ method, params }) });
  hint.signal(undefined);
  hint.signal("m-1");
  await flush();
  expect(calls).toEqual([
    { method: "cloudMachine.wakeHint", params: { v: CLOUD_WAKE_HINT_VERSION, id: "m-1", signal: "focus" } },
  ]);
});

test("the page does not debounce: the host's rules do", async () => {
  let n = 0;
  const hint = new CloudWakeHint({ call: async () => (n += 1) });
  hint.signal("m");
  hint.signal("m");
  await flush();
  expect(n).toBe(2);
});

test("an old host (no method) is asked once, then never again", async () => {
  for (const code of ["native.invalid_request", "unsupported"]) {
    let n = 0;
    const hint = new CloudWakeHint({
      call: () => {
        n += 1;
        return Promise.reject(Object.assign(new Error("no"), { code }));
      },
    });
    hint.signal("m");
    await flush();
    hint.signal("m");
    await flush();
    expect(n).toBe(1);
  }
});

test("a host that skipped or failed one hint is still asked next time", async () => {
  let n = 0;
  const hint = new CloudWakeHint({
    call: () => {
      n += 1;
      return Promise.reject(Object.assign(new Error("busy"), { code: "unavailable" }));
    },
  });
  hint.signal("m");
  await flush();
  hint.signal("m");
  await flush();
  expect(n).toBe(2);
});

test("a paused machine's chat with no handshake still names its machine from the paused link", () => {
  expect(cloudWakeHintTarget({ picked: null, bound: undefined, sleeping: "m-paused" })).toBe("m-paused");
  expect(cloudWakeHintTarget({ picked: null, bound: "m-bound", sleeping: "m-paused" })).toBe("m-bound");
  expect(cloudWakeHintTarget({ picked: "m-pick", bound: "m-bound", sleeping: "m-paused" })).toBe("m-pick");
  expect(cloudWakeHintTarget({ picked: "", bound: undefined, sleeping: undefined })).toBeUndefined();
});

test("a newly known machine hints only while the chat is shown and focused", () => {
  const view = (visibilityState: string, focus: boolean) => ({ visibilityState, hasFocus: () => focus });
  expect(cloudWakeShown(view("visible", true))).toBe(true);
  expect(cloudWakeShown(view("visible", false))).toBe(false);
  expect(cloudWakeShown(view("hidden", true))).toBe(false);
});
