import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  cloudPageFolderBack,
  cloudPageRefusal,
  pageOnOtherMachine,
  cloudSendAfterCheck,
  heldPromptShown,
  composerAgentLocal,
  cloudStartFolder,
  cloudStartKeys,
  pickOnlyNewChat,
  quickCloudOfferable,
  makeCloudSignInRetry,
  newTabProjectPick,
  composerCloudStartFolder,
} from "./cloudRun";

test("sign-in recovery can be reused after its card resets", async () => {
  let starts = 0;
  const retry = makeCloudSignInRetry(async () => {
    starts += 1;
    return { ok: true };
  });
  await expect(retry()).resolves.toBe(true);
  await expect(retry()).resolves.toBe(false);
  retry.reset();
  await expect(retry()).resolves.toBe(true);
  expect(starts).toBe(2);
});

test("a reset while a sign-in is out leaves the next card its own retry", async () => {
  const pending: ((answer: { ok: true }) => void)[] = [];
  const retry = makeCloudSignInRetry(
    () =>
      new Promise((resolve) => {
        pending.push(resolve);
      }),
  );
  const stale = retry();
  retry.reset();
  const fresh = retry();
  expect(fresh).not.toBe(stale);
  expect(pending).toHaveLength(2);
  // The old card's sign-in comes back first: it counts for nothing and leaves the new one out.
  pending[0]!({ ok: true });
  await expect(stale).resolves.toBe(false);
  expect(retry()).toBe(fresh);
  pending[1]!({ ok: true });
  await expect(fresh).resolves.toBe(true);
});

test("Cloud picked while a chat starts in this tab refuses the send with that reason, never sending it as a chat here", () => {
  expect(cloudPageRefusal({ offerable: false, checked: true })).toBe("cloud_chat_starting");
  expect(cloudPageRefusal({ offerable: false, checked: false })).toBe("cloud_chat_starting");
});

// Leo 2026-11-10: "then i picked bypass permissions and personal and then it said this". The tab's
// check (sandbox.state) hadn't answered on a busy Mac, so the first Return was refused with
// "Cloud isn't available for this chat" for every folder and team, and the next one started.
test("a Cloud send before the tab's check answers waits for it and then goes once, never refused", () => {
  expect(cloudPageRefusal({ offerable: true, checked: false })).toBe("cloud_checking");
  const after = cloudSendAfterCheck();
  const sent: string[] = [];
  after.hold(() => sent.push("first"));
  after.hold(() => sent.push("hey"));
  expect(after.waiting()).toBe(true);
  expect(sent).toEqual([]);
  expect(after.offered()).toBe(true);
  expect(sent).toEqual(["hey"]);
  expect(after.offered()).toBe(false);
  expect(sent).toEqual(["hey"]);
});

// Review of #40915: a held send that went left its prompt in the chat composer, so a second
// Return could send it again; and a check that answered "a chat is starting here" left
// "Checking this tab" up with nothing to do.
test("a held send's start takes its prompt out of the composer only while the composer still shows it", () => {
  const chip = { id: "a" };
  expect(heldPromptShown({ text: "hey", attachments: [chip] }, { text: "hey", attachments: [chip] })).toBe(true);
  expect(heldPromptShown({ text: "hey there", attachments: [chip] }, { text: "hey", attachments: [chip] })).toBe(false);
  expect(heldPromptShown({ text: "hey", attachments: [] }, { text: "hey", attachments: [chip] })).toBe(false);
  expect(heldPromptShown({ text: "hey", attachments: [{ id: "b" }] }, { text: "hey", attachments: [chip] })).toBe(
    false,
  );
  expect(heldPromptShown(undefined, { text: "hey", attachments: [] })).toBe(false);
  expect(heldPromptShown({ text: "hey", attachments: [] }, undefined)).toBe(false);
});

test("a held send compares the composer with its own text as held, not the send's trimmed text", () => {
  // Codex #40942 F2: an untouched "hey " failed against the sent "hey" and stayed for a second send.
  const held = { text: "hey ", attachments: [] };
  expect(heldPromptShown({ text: "hey ", attachments: [] }, held)).toBe(true);
  expect(heldPromptShown({ text: "hey there", attachments: [] }, held)).toBe(false);
});

test("a held send the check refuses is dropped and gives back its prompt and folder for New Cloud chat", () => {
  const after = cloudSendAfterCheck();
  const sent: string[] = [];
  after.hold(() => sent.push("hey"), { prompt: "hey", cwd: "/Users/leo/hey" });
  expect(after.take()).toEqual({ prompt: "hey", cwd: "/Users/leo/hey" });
  expect(after.waiting()).toBe(false);
  expect(after.offered()).toBe(false);
  expect(after.take()).toBeUndefined();
  expect(sent).toEqual([]);
});

test("a held Cloud send is dropped when the person leaves Cloud before the check answers", () => {
  const after = cloudSendAfterCheck();
  const sent: string[] = [];
  after.hold(() => sent.push("hey"));
  after.drop();
  expect(after.waiting()).toBe(false);
  expect(after.offered()).toBe(false);
  expect(sent).toEqual([]);
});

test("a Cloud chat copies its project; with none (or home) it starts in the machine's own folder", () => {
  expect(cloudStartFolder("/Users/me/src/paint")).toEqual({ cwd: "/Users/me/src/paint" });
  expect(cloudStartFolder("/Users/me/src/paint/")).toEqual({ cwd: "/Users/me/src/paint" });
  for (const none of [undefined, "", "relative/path", "/", "/Users", "/Users/me", "/Users/me/", "/home/me"])
    expect(cloudStartFolder(none)).toEqual({ home: true });
  // A no-project chat's private agent-home folder is never copied.
  expect(cloudStartFolder("/Users/me/Library/Application Support/cmux/agent-home/abc123")).toEqual({ home: true });
  // Nor is Chief's own home, the folder a "No folder" tab reports.
  expect(cloudStartFolder("/Users/me/.cmux/chief/default")).toEqual({ home: true });
  expect(cloudStartFolder("/Users/me/.cmux/chief/com.cmuxterm.app.debug.tag/")).toEqual({ home: true });
  // A project whose name only looks like it still copies.
  expect(cloudStartFolder("/Users/me/src/.cmux-chief")).toEqual({ cwd: "/Users/me/src/.cmux-chief" });
});

test("a New Tab project picked before the host's sandbox check still reaches workspace.useFolder", async () => {
  const calls: [string, Record<string, unknown> | undefined][] = [];
  const native = async (method: string, params?: Record<string, unknown>) => {
    calls.push([method, params]);
    return { status: "ok" };
  };
  // `offerable` is the Cloud offer without `sandbox.checked`: the pick is wired while that check is out.
  const { onProjectPicked } = newTabProjectPick(native, true);
  expect(onProjectPicked).toBeDefined();
  onProjectPicked!("/Users/me/src/paint");
  await Promise.resolve();
  expect(calls).toEqual([["workspace.useFolder", { cwd: "/Users/me/src/paint" }]]);
  // Home or above is never copied, so it asks the host nothing here.
  onProjectPicked!("/Users/me");
  await Promise.resolve();
  expect(calls).toHaveLength(1);
  // Not offered (a chat started here, the Quick Composer): nothing is wired.
  expect(newTabProjectPick(native, false)).toEqual({});
});

/// A `localStorage` stand-in that outlives one page's `cloudStartKeys` (a page reload makes a new one).
function memoryStore() {
  const items = new Map<string, string>();
  return {
    getItem: (name: string) => items.get(name) ?? null,
    setItem: (name: string, value: string) => void items.set(name, value),
  };
}

function counter() {
  let count = 0;
  return () => `00000000-0000-4000-8000-${String(++count).padStart(12, "0")}`;
}

test("a start's key outlives a page reload while its answer is out, and is new once it opened a chat", () => {
  const store = memoryStore();
  const next = counter();
  const start = { task: "fix it", cwd: "/Users/me/paint" };
  const first = cloudStartKeys(store, () => 1_000, next).keyFor(start);
  // The page reloaded mid-create: a new page, the same prompt sent again.
  const again = cloudStartKeys(store, () => 2_000, next);
  expect(again.keyFor(start)).toBe(first);
  again.ended(start, { ok: true });
  expect(again.keyFor(start)).not.toBe(first);
});

test("the cap card's Run on This Mac ends the start; a changed prompt, folder or agent is a new start", () => {
  const keys = cloudStartKeys(memoryStore(), () => 1_000, counter());
  const start = { task: "fix it", cwd: "/Users/me/paint", harness: "codex" };
  const first = keys.keyFor(start);
  expect(keys.keyFor({ ...start, task: "fix it now" })).not.toBe(first);
  expect(keys.keyFor({ ...start, cwd: "/Users/me/other" })).not.toBe(first);
  expect(keys.keyFor({ ...start, harness: "claude" })).not.toBe(first);
  expect(keys.keyFor(start)).toBe(first);
  keys.ended(start, { ok: false, code: "run_on_this_mac" });
  expect(keys.keyFor(start)).not.toBe(first);
});

test("a refused plan keeps the retry key until the person chooses Run Here inline", () => {
  const keys = cloudStartKeys(memoryStore(), () => 1_000, counter());
  const start = { task: "fix it", home: true };
  const first = keys.keyFor(start);
  keys.ended(start, { ok: false, code: "cloud_plan_required" });
  expect(keys.keyFor(start)).toBe(first);
  // The inline action must send the same explicit local-choice answer as the native cap card.
  keys.ended(start, { ok: false, code: "run_on_this_mac" });
  expect(keys.keyFor(start)).not.toBe(first);
});

test("a kept key expires after a day, and a store that refuses writes still dedupes this page's retries", () => {
  let now = 1_000;
  const store = memoryStore();
  const next = counter();
  const keys = cloudStartKeys(store, () => now, next);
  const start = { task: "t", home: true };
  const first = keys.keyFor(start);
  now += 25 * 60 * 60 * 1000;
  expect(cloudStartKeys(store, () => now, next).keyFor(start)).not.toBe(first);

  const refusing = cloudStartKeys(
    {
      getItem: () => null,
      setItem: () => {
        throw new Error("QuotaExceededError");
      },
    },
    () => 1_000,
    counter(),
  );
  expect(refusing.keyFor(start)).toBe(refusing.keyFor(start));
});

test("the stored entry names the start by a hash, never its prompt", () => {
  const store = memoryStore();
  cloudStartKeys(store, () => 1_000, counter()).keyFor({ task: "my secret plan", cwd: "/Users/me/paint" });
  const saved = store.getItem("cmux.cloudStart.keys") ?? "";
  expect(saved).not.toContain("secret");
  expect(saved).not.toContain("paint");
});

test("a New Tab project pick hands its grant over, so a Cloud send can wait for it", async () => {
  let release: (() => void) | undefined;
  const native = (method: string) =>
    method === "workspace.useFolder"
      ? new Promise((resolve) => (release = () => resolve({ status: "ok" })))
      : Promise.resolve({});
  const grants: Promise<unknown>[] = [];
  const { onProjectPicked } = newTabProjectPick(native, true, (cwd, grant) => {
    expect(cwd).toBe("/Users/me/src/paint");
    grants.push(grant);
  });
  onProjectPicked!("/Users/me/src/paint");
  expect(grants).toHaveLength(1);
  let settled = false;
  void grants[0]!.then(() => (settled = true));
  await Promise.resolve();
  expect(settled).toBe(false);
  release!();
  await grants[0];
  expect(settled).toBe(true);
  // Home or above is never copied: no grant to wait for.
  onProjectPicked!("/Users/me");
  expect(grants).toHaveLength(1);
});

test("a new chat with Cloud picked reads no sign-in of this Mac's agent; every other local chat does", () => {
  // Run 42953585969: the runner's composer named UniiChat, signed out, and every Cloud send was kept.
  expect(composerAgentLocal(true, "cloud", undefined)).toBe(false);
  expect(composerAgentLocal(true, "persistent", undefined)).toBe(true);
  expect(composerAgentLocal(true, "sandboxed", undefined)).toBe(true);
  expect(composerAgentLocal(true, undefined, undefined)).toBe(true);
  // A chat that started is wherever it runs: Cloud picked for it no longer moves its agent.
  expect(composerAgentLocal(true, "cloud", "s1")).toBe(true);
  expect(composerAgentLocal(false, "persistent", undefined)).toBe(false);
});

test("a composer's Cloud start copies only the folder its chip names, never one the host only offered", () => {
  const local = { sessionId: "", host: "This Mac", hostKind: "local" as const };
  // No folder on the chip: home, nothing copied, whatever folder the app or its New Tab page inherited.
  expect(composerCloudStartFolder(local)).toEqual({ home: true });
  expect(composerCloudStartFolder(undefined)).toEqual({ home: true });
  expect(
    composerCloudStartFolder({ ...local, cwd: "/Users/me/Library/Application Support/cmux/agent-home/abc" }),
  ).toEqual({ home: true });
  // The chat's own project (a pick folds into the summary, newtab/draftFolder.ts) is copied.
  expect(composerCloudStartFolder({ ...local, cwd: "/Users/me/src/paint/" })).toEqual({ cwd: "/Users/me/src/paint" });
  // A folder on another machine is not this Mac's to copy.
  expect(composerCloudStartFolder({ ...local, peer: "build-box", cwd: "/home/me/api" })).toEqual({ home: true });
});

// cmux#45946: GPT-6.1 Sol picked on a new chat (a harness switch, no chat yet) with Cloud picked. The pick is
// no chat starting here: Cloud stays offered, and the start names the pick's local session as the one it replaces.
test("a new chat that holds only an agent or model pick still offers Cloud", () => {
  const page = { fresh: true, switching: true, selectionPending: false, quick: false };
  expect(pickOnlyNewChat(page)).toBe(true);
  expect(pickOnlyNewChat({ ...page, summarySessionId: "" })).toBe(true);
  // A chat that opened, a chat being opened, a page with no pick, or the floating chat: not this case.
  expect(pickOnlyNewChat({ ...page, sessionId: "s1" })).toBe(false);
  expect(pickOnlyNewChat({ ...page, summarySessionId: "s1" })).toBe(false);
  expect(pickOnlyNewChat({ ...page, selectionPending: true })).toBe(false);
  expect(pickOnlyNewChat({ ...page, switching: false })).toBe(false);
  expect(pickOnlyNewChat({ ...page, fresh: false })).toBe(false);
  expect(pickOnlyNewChat({ ...page, quick: true })).toBe(false);
});

// cmux#47679: a second Cloud chat in a Cloud chat's workspace (a new tab or split there opens on the Cloud
// machine) offered Cloud, and Enter sent `cloud.startChat`, which the host refuses from a page on another
// machine: "Cloud isn't available for this chat", stalled at Clone repository. The new chat runs on that
// machine already, so Enter starts it in this pane and Cloud is never offered or picked there.
test("a page whose chat runs on another machine never offers or picks Cloud", () => {
  expect(pageOnOtherMachine({ cloudMachineID: "m-1" })).toBe(true);
  expect(pageOnOtherMachine({ origin: "remote" })).toBe(true);
  expect(pageOnOtherMachine({ origin: "peer" })).toBe(true);
  expect(pageOnOtherMachine({ summary: { peer: "devbox" } })).toBe(true);
  expect(pageOnOtherMachine({ summary: { hostKind: "cloud" } })).toBe(true);
  // This Mac's page: a new chat there may start on Cloud.
  expect(pageOnOtherMachine({})).toBe(false);
  expect(pageOnOtherMachine({ origin: "local", summary: { hostKind: "local" } })).toBe(false);
  expect(pageOnOtherMachine({ origin: "unknown", summary: { peer: "" } })).toBe(false);

  const source = readFileSync(join(import.meta.dir, "App.tsx"), "utf8");
  expect(source).toMatch(
    /const onOtherMachinePage = pageOnOtherMachine\(\{\s*cloudMachineID,\s*origin: snapshot\.origin,\s*summary: snapshot\.summary,?\s*\}\);/,
  );
  expect(source).toMatch(
    /const cloudOfferable =\s*!onOtherMachinePage &&\s*\(sandboxOfferable \|\| quickCloud \|\| \(surface !== "quick" && emptyLocalChat\) \|\| pickOnlyChat\);/,
  );
  expect(source).toMatch(/const cloudPicked = sandbox\.mode === "cloud" && !onOtherMachinePage && /);
});

test("Start Agent quick panel offers Cloud with Cloud v2 before a chat starts", () => {
  const base = {
    quick: true,
    fresh: true,
    onOtherMachine: false,
    switching: false,
    selectionPending: false,
    cloudV2: true,
  };
  expect(quickCloudOfferable(base)).toBe(true);
  // An empty local session opened by switching harness/model keeps Cloud offered.
  expect(quickCloudOfferable({ ...base, sessionId: "s1", summarySessionId: "s1" })).toBe(true);
  expect(quickCloudOfferable({ ...base, sessionId: "s1", switching: true })).toBe(true);
  // Off when Cloud v2 is unavailable, on another machine, not quick, or once a chat started.
  expect(quickCloudOfferable({ ...base, cloudV2: false })).toBe(false);
  expect(quickCloudOfferable({ ...base, onOtherMachine: true })).toBe(false);
  expect(quickCloudOfferable({ ...base, quick: false })).toBe(false);
  expect(quickCloudOfferable({ ...base, fresh: false })).toBe(false);
  expect(quickCloudOfferable({ ...base, selectionPending: true })).toBe(false);
});

test("a page's Cloud send that ended here puts its folder back on the composer's chip (cmux#63348)", () => {
  // The card read "cmuxterm-hq" while the chip the prompt came back to read "No folder".
  expect(cloudPageFolderBack({ cwd: "/Users/me/cmuxterm-hq" })).toBe("/Users/me/cmuxterm-hq");
  // The machine's home: No folder on the chip too.
  expect(cloudPageFolderBack({ home: true })).toBe("");
  // A start that named neither leaves the chip as it is.
  expect(cloudPageFolderBack({})).toBeUndefined();
});
