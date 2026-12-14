import { test } from "bun:test";
import { strict as assert } from "node:assert";
import path from "node:path";
import { findFixedWaits } from "../scripts/check-fixed-waits";

// Reduced source excerpts from merged repairs, not complete historical test files. Keep both
// sides: detecting the old wait alone cannot prove that the causal replacement stays quiet.
const cases = [
  {
    // #35409: 5259ba0ab6f6be352291bd6223fc7220706de99b -> d920630e51eb9f51433f399fe1d25000a6e88aa0
    name: "transport progress waits for a held reply and the waiting signal",
    file: "src/agent-session/acpmux/transportDeadlines.test.ts",
    before: `const wait = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));
await wait(350);`,
    after: `let releaseReply = () => {};
const replyHeld = new Promise<void>((resolve) => {
  releaseReply = resolve;
});
let sawWaiting = () => {};
const waiting = new Promise<void>((resolve) => {
  sawWaiting = resolve;
});
await Promise.race([
  waiting,
  request.then(() => {
    throw new Error("the request settled before the daemon replied");
  }),
]);
releaseReply();`,
    oldLines: [1, 2],
  },
  {
    // #75866: aeeaaea978229293a2691973ef9b89f37d4bcd7e -> ef5f8afa688d8892bbb05feb5e11bdd50e3f8944
    name: "Cloud models redraws on store changes",
    file: "src/pages/settings/cloudModelsCard.test.tsx",
    before: `for (let i = 0; i < 200 && ids(rendered).length === 0; i++) {
  expect(card(rendered).querySelector('[role="alert"]')).toBeNull();
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 10)));
}`,
    after: `const storeChange = (rendered: Rendered, done: () => boolean) =>
  new Promise<void>((resolve) => {
    if (done()) {
      resolve();
      return;
    }
    const stop = rendered.store.subscribe(() => {
      stop();
      resolve();
    });
  });
const loaded = () => rendered.store.cacheView().models?.personal.available === true;
for (let i = 0; i < 50 && ids(rendered).length === 0; i++) {
  expect(card(rendered).querySelector('[role="alert"]')).toBeNull();
  await act(() => storeChange(rendered, loaded));
}`,
    oldLines: [3],
  },
  {
    // #75867: ea371c552e549170e0cdeb2c9d7900deb6ae3e6c -> dd12c22b9a92c803ba2912d471e346ae00da1695
    name: "Cloud prewarm keep uses a virtual clock",
    file: "test/cloud-v2-prewarm-kept.test.ts",
    before: `const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
await client.cloudV2Ask("cloud-v2", "cloud_prewarm", "md:claude", 60);
await wait(10);
expect(daemon.calls).not.toContain("_acpmux/kill");
await wait(90);
expect(daemon.calls).toContain("_acpmux/kill");
await client.cloudV2Ask("cloud-v2", "cloud_machines", "list");
await wait(10);`,
    after: `jest.useFakeTimers();
try {
  await client.cloudV2Ask("cloud-v2", "cloud_prewarm", "md:claude", 60);
  expect(daemon.calls).not.toContain("_acpmux/kill");
  jest.advanceTimersByTime(59);
  expect(daemon.calls).not.toContain("_acpmux/kill");
  jest.advanceTimersByTime(1);
  expect(daemon.calls).toContain("_acpmux/kill");
} finally {
  jest.useRealTimers();
}
await client.cloudV2Ask("cloud-v2", "cloud_machines", "list");
expect(daemon.calls).toContain("_acpmux/kill");`,
    oldLines: [1, 3, 5, 8],
  },
  {
    // #31153: e0fa06fec07154d27736d972e394f6b045d8e34b -> 3b6a2631962a89ffd0da03f5a0bac4c3f0c310b6
    name: "held prompt negative observation has a documented exception",
    file: "src/agent-session/acpmux/heldPrompts.test.tsx",
    before: `await new Promise((resolve) => setTimeout(resolve, 20));
expect(log).not.toContain("_acpmux/queue_get");`,
    after: `// fixed-wait: proving no queue_get is sent means outwaiting one request turn; no event marks its absence.
await new Promise((resolve) => setTimeout(resolve, 20));
expect(log).not.toContain("_acpmux/queue_get");`,
    oldLines: [1],
  },
] as const;

for (const example of cases) {
  test(`historical fixed wait: ${example.name}`, () => {
    const file = path.resolve(import.meta.dir, "..", example.file);
    const old = findFixedWaits(file, example.before).map((finding) => Number(finding.split(":").at(-1)));
    assert.deepEqual(old, [...example.oldLines]);
    assert.deepEqual(findFixedWaits(file, example.after), []);
  });
}
