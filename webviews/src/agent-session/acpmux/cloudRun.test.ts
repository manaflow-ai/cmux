import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { inlineToken, promptBlocks, type ComposerAttachment } from "../../chat/transcript/attachments";
import { setCloudPlanForTest } from "../../chat/transcript/cloudMachines";
import type { AcpmuxHostConfig } from "./direct";
import { cloudSendAgent } from "./cloudModePick";
import {
  cloudFolderGrants,
  cloudPageFolderBack,
  cloudPageRefusal,
  pageOnOtherMachine,
  cloudRunsHere,
  cloudSendAfterCheck,
  heldPromptShown,
  composerAgentLocal,
  cloudStartFolder,
  cloudStartKeys,
  cloudStartSaid,
  grantedCloudStart,
  pickedChatCloudCall,
  pickOnlyNewChat,
  makeCloudSignInRetry,
  newTabProjectPick,
  oneCloudStart,
  startCloudChat,
  composerCloudStartFolder,
} from "../../chat/transcript/cloudRun";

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

test("an explicit Cloud Gemini pick stays on Cloud even when a local first turn is possible", async () => {
  const cloudStart = { task: "fix it", cwd: "/Users/me/paint" };
  const cloudPick = cloudSendAgent("gemini", "gemini", "gemini-3.1-pro-preview", true);
  const localPick = cloudSendAgent("claude", "claude", "sonnet");
  const call = async (_method: string, params: Record<string, unknown>) => {
    if (params.cloudOnly !== true) throw { code: "run_on_this_mac" };
    expect(params).toMatchObject({ harness: "gemini", model: "gemini-3.1-pro-preview", cloudOnly: true });
  };
  expect(cloudRunsHere(await startCloudChat(call, { ...cloudStart, ...localPick }))).toBe(true);
  expect(await startCloudChat(call, { ...cloudStart, ...cloudPick })).toEqual({ ok: true });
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

test("a Cloud start sends the prompt, folder, agent and model with a key, and answers ok", async () => {
  const calls: [string, Record<string, unknown>][] = [];
  const answer = await startCloudChat(
    async (method, params) => (calls.push([method, params]), { machine: "cloud-1" }),
    { task: "fix it", cwd: "/Users/me/paint", harness: "codex", model: "gpt-6-astra" },
    "00000000-0000-4000-8000-000000000001",
  );
  expect(answer).toEqual({ ok: true });
  expect(calls).toEqual([
    [
      "cloud.startChat",
      {
        task: "fix it",
        cwd: "/Users/me/paint",
        harness: "codex",
        model: "gpt-6-astra",
        key: "00000000-0000-4000-8000-000000000001",
      },
    ],
  ]);
});

test("a refusal keeps its code and the host's words; only a start the host ran was toasted", async () => {
  const failed = await startCloudChat(
    async () => Promise.reject({ code: "cloud_start_failed", userMessage: "Could not copy the folder." }),
    { task: "t" },
  );
  expect(failed).toEqual({ ok: false, code: "cloud_start_failed", message: "Could not copy the folder." });
  expect(cloudStartSaid(failed)).toBe(true);
  expect(cloudStartSaid({ ok: false, code: "cloud_plan_required" })).toBe(true);
  const off = await startCloudChat(async () => Promise.reject({ code: "not_signed_in" }), { task: "t" });
  expect(cloudStartSaid(off)).toBe(false);
  const lost = await startCloudChat(async () => Promise.reject(new Error("bridge gone")), { task: "t" });
  expect(lost.ok).toBe(false);
});

test("Run on This Mac from the cap card is no toasted failure: the page sends the prompt here", async () => {
  const here = await startCloudChat(async () => Promise.reject({ code: "run_on_this_mac" }), { task: "t" });
  expect(here).toMatchObject({ ok: false, code: "run_on_this_mac" });
  expect(cloudRunsHere(here)).toBe(true);
  expect(cloudStartSaid(here)).toBe(false);
  const failed = await startCloudChat(async () => Promise.reject({ code: "cloud_start_failed" }), { task: "t" });
  expect(cloudRunsHere(failed)).toBe(false);
  expect(cloudRunsHere({ ok: true })).toBe(false);
});

test("a Cloud first send carries attachment contents and inline ids for the destination's ordinary send", async () => {
  const attachments: ComposerAttachment[] = [
    {
      id: "image",
      kind: "image",
      name: "reference.png",
      mimeType: "image/png",
      size: 3,
      data: "AQID",
      inline: true,
      originalPath: "/Users/me/reference.png",
      originalName: "reference.png",
      source: { name: "Screenshot", bundleId: "com.apple.screencaptureui" },
    },
    {
      id: "paste",
      kind: "pasted",
      name: "notes.txt",
      mimeType: "text/plain",
      size: 5,
      text: "notes",
      inline: true,
    },
    { id: "pdf", kind: "document", name: "plan.pdf", mimeType: "application/pdf", size: 3, data: "BAUG", pageCount: 2 },
    { id: "audio", kind: "audio", name: "voice.wav", mimeType: "audio/wav", size: 3, data: "BwgJ" },
    { id: "text", kind: "text", name: "task.txt", mimeType: "text/plain", size: 4, text: "task" },
  ];
  const task = `before${inlineToken("image")}middle${inlineToken("paste")}after`;
  let sent!: { task: string; attachments: ComposerAttachment[] };
  await startCloudChat(
    async (_method, params) => {
      sent = JSON.parse(JSON.stringify(params));
      return {};
    },
    { task, attachments, home: true, harness: "claude" },
  );
  expect(sent.task).toBe(task);
  expect(sent.attachments).toEqual(attachments);

  // The native upload remaps file references before the destination receives its ready seed.
  const remoteImage = "/home/cmux/chat/attachments/reference.png";
  const host: AcpmuxHostConfig = {
    protocolVersion: 2,
    transport: "acpmux-bridge",
    prompt: sent.task,
    promptAttachments: sent.attachments.map((chip) =>
      chip.id === "image" ? { ...chip, originalPath: remoteImage } : chip,
    ),
  };
  const blocks = promptBlocks(host.prompt ?? "", host.promptAttachments ?? []);
  expect(blocks.map((block) => block.type)).toEqual([
    "text",
    "image",
    "resource_link",
    "text",
    "text",
    "text",
    "document",
    "audio",
    "text",
  ]);
  expect(blocks.slice(0, 6)).toEqual([
    { type: "text", text: "before" },
    { type: "image", mimeType: "image/png", data: "AQID", name: "reference.png" },
    { type: "resource_link", uri: `file://${remoteImage}`, name: "reference.png" },
    { type: "text", text: "middle" },
    { type: "text", text: "notes", _meta: { cmux: { pasted: true } } },
    { type: "text", text: "after" },
  ]);
  expect(blocks[6]).toEqual({ type: "document", mimeType: "application/pdf", data: "BAUG", name: "plan.pdf" });
  expect(blocks[7]).toEqual({ type: "audio", mimeType: "audio/wav", data: "BwgJ" });
  expect(blocks[8]).toMatchObject({ type: "text", text: expect.stringContaining("task.txt") });
});

test("an attachment-only Cloud send preserves its empty task and image bytes", async () => {
  const attachments: ComposerAttachment[] = [
    { id: "image", kind: "image", name: "image.png", mimeType: "image/png", size: 3, data: "AQID" },
  ];
  const calls: Record<string, unknown>[] = [];
  expect(
    await startCloudChat(async (_method, params) => (calls.push(params), {}), { task: "", attachments, home: true }),
  ).toEqual({ ok: true });
  expect(calls[0]).toMatchObject({ task: "", attachments });
  expect(promptBlocks("", attachments)).toEqual([
    { type: "image", mimeType: "image/png", data: "AQID", name: "image.png" },
  ]);
  expect(cloudPageRefusal({ offerable: true, checked: true })).toBeUndefined();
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

test("a second Return while a start waits on the host starts nothing; after the answer one may start again", async () => {
  const calls: string[] = [];
  let answer!: () => void;
  const start = oneCloudStart((_, params) => {
    calls.push(params.task as string);
    return new Promise<void>((resolve) => (answer = resolve));
  });
  const first = start({ task: "one" });
  expect(first).toBeDefined();
  expect(start({ task: "two" })).toBeUndefined();
  answer();
  expect(await first).toEqual({ ok: true });
  expect(start({ task: "three" })).toBeDefined();
  expect(calls).toEqual(["one", "three"]);
});

test("the first message crosses the Cloud handoff exactly once while the shell waits", async () => {
  const calls: Record<string, unknown>[] = [];
  let finish!: (answer: { machine: string }) => void;
  const start = oneCloudStart(async (_method, params) => {
    calls.push(params);
    return new Promise<{ machine: string }>((resolve) => {
      finish = resolve;
    });
  });
  const request = { task: "fix the build", cwd: "/Users/me/paint", harness: "codex" };
  const first = start(request, "handoff-key");
  expect(first).toBeDefined();
  // A second Return while the origin shell is visible is held by the same serialized start;
  // it cannot issue a second seed/send to the remote chat.
  expect(start(request, "handoff-key")).toBeUndefined();
  finish({ machine: "paint-dev" });
  await expect(first).resolves.toEqual({ ok: true });
  expect(calls).toHaveLength(1);
  expect(calls[0]).toMatchObject({ task: request.task, key: "handoff-key" });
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

test("a start names the plan's largest size the page read, so the host can grow its disk within the plan", async () => {
  const calls: Record<string, unknown>[] = [];
  const send = (start: Parameters<typeof startCloudChat>[1]) =>
    startCloudChat(async (_method, params) => (calls.push(params), {}), start, "00000000-0000-4000-8000-000000000003");
  setCloudPlanForTest({ state: "active", id: "next_pro", maxSize: "lg" });
  try {
    await send({ task: "hi", home: true });
    await send({ task: "hi", home: true, planMax: "2xl" });
    setCloudPlanForTest({ state: "none", id: null, maxSize: "lg" });
    await send({ task: "hi", home: true });
  } finally {
    setCloudPlanForTest();
  }
  expect(calls.map((params) => params.planMax)).toEqual(["lg", "2xl", undefined]);
});

test("a start with no project tells the host home, and never names a folder", async () => {
  const calls: Record<string, unknown>[] = [];
  await startCloudChat(
    async (_method, params) => (calls.push(params), {}),
    { task: "hi", home: true, harness: "claude" },
    "00000000-0000-4000-8000-000000000002",
  );
  expect(calls).toEqual([{ task: "hi", home: true, harness: "claude", key: "00000000-0000-4000-8000-000000000002" }]);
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

test("the chosen Cloud environment travels with the start; an absent choice preserves the platform Default", async () => {
  const calls: Record<string, unknown>[] = [];
  const call = async (_method: string, params: Record<string, unknown>) => {
    calls.push(params);
    return {};
  };
  await startCloudChat(call, { task: "hello", home: true, environment: "env_selected" }, "selected-start");
  await startCloudChat(call, { task: "hello", home: true }, "default-start");
  expect(calls[0]?.environment).toBe("env_selected");
  expect(calls[1]).not.toHaveProperty("environment");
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

test("a retry of a start whose answer was lost sends the first key again, so the host makes no second machine (#33493)", async () => {
  const sent: unknown[] = [];
  const call = async (_method: string, params: Record<string, unknown>) => {
    sent.push(params.key);
    // The create answer is lost: the host's start ended without a chat.
    return Promise.reject({ code: "unavailable" });
  };
  const keys = cloudStartKeys(memoryStore(), () => 1_000, counter());
  const start = { task: "fix it", cwd: "/Users/me/paint", harness: "codex" };
  for (let attempt = 0; attempt < 3; attempt++) {
    const key = keys.keyFor(start);
    keys.ended(start, await startCloudChat(call, start, key));
  }
  expect(sent).toEqual([
    "00000000-0000-4000-8000-000000000001",
    "00000000-0000-4000-8000-000000000001",
    "00000000-0000-4000-8000-000000000001",
  ]);
});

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

/// A host whose workspace.useFolder answers only when released, and which records cloud.startChat.
function grantingHost() {
  const releases: (() => void)[] = [];
  const calls: string[] = [];
  const native = (method: string, params?: Record<string, unknown>): Promise<unknown> => {
    calls.push(params?.cwd ? `${method} ${String(params.cwd)}` : method);
    if (method === "workspace.useFolder")
      return new Promise((resolve) => releases.push(() => resolve({ status: "ok", cwd: params?.cwd })));
    return Promise.resolve({});
  };
  return { native, calls, releases };
}

const turns = async (count = 5) => {
  for (let index = 0; index < count; index++) await Promise.resolve();
};

// The pane's wiring (App.tsx): the New Tab pick hands its grant to cloudFolderGrants, and the Cloud
// start (grantedCloudStart) holds cloud.startChat until that folder's grant settles.
test("a Cloud start holds cloud.startChat until the sent folder's grant settles", async () => {
  const host = grantingHost();
  const grants = cloudFolderGrants(60_000);
  const start = grantedCloudStart(host.native, grants);
  newTabProjectPick(host.native, true, grants.granting).onProjectPicked!("/Users/me/src/paint");
  const answer = start({ task: "fix it", cwd: "/Users/me/src/paint" }, "key-1");
  await turns();
  expect(host.calls).toEqual(["workspace.useFolder /Users/me/src/paint"]);
  host.releases[0]!();
  expect(await answer).toEqual({ ok: true });
  expect(host.calls).toEqual(["workspace.useFolder /Users/me/src/paint", "cloud.startChat /Users/me/src/paint"]);
});

test("a grant that never answers holds the Cloud start only until the time limit", async () => {
  const host = grantingHost();
  const grants = cloudFolderGrants(20);
  const start = grantedCloudStart(host.native, grants);
  newTabProjectPick(host.native, true, grants.granting).onProjectPicked!("/Users/me/src/paint");
  const answer = start({ task: "fix it", cwd: "/Users/me/src/paint" }, "key-1");
  await turns();
  expect(host.calls).toEqual(["workspace.useFolder /Users/me/src/paint"]);
  // Never released: the start goes anyway once the wait runs out, and the host's own refusal covers it.
  expect(await answer).toEqual({ ok: true });
  expect(host.calls.at(-1)).toBe("cloud.startChat /Users/me/src/paint");
});

test("a Cloud start waits only for the grant of the folder it sends", async () => {
  const host = grantingHost();
  const grants = cloudFolderGrants(60_000);
  const start = grantedCloudStart(host.native, grants);
  const pick = newTabProjectPick(host.native, true, grants.granting).onProjectPicked!;
  pick("/Users/me/src/paint");
  pick("/Users/me/src/other");
  // The last pick's grant (other) is still out, but this send names paint: it waits for paint only.
  const answer = start({ task: "fix it", cwd: "/Users/me/src/paint" }, "key-1");
  await turns();
  expect(host.calls.some((call) => call.startsWith("cloud.startChat"))).toBe(false);
  host.releases[0]!();
  expect(await answer).toEqual({ ok: true });
  expect(host.calls.at(-1)).toBe("cloud.startChat /Users/me/src/paint");
  // A send with no folder of its own (home) waits for nothing.
  await turns();
  expect(await start({ task: "hi", home: true }, "key-2")).toEqual({ ok: true });
  expect(host.calls.at(-1)).toBe("cloud.startChat");
});

test("the pane builds its Cloud start from grantedCloudStart and uses the existing New Tab folder grants", () => {
  const source = readFileSync(join(import.meta.dir, "App.tsx"), "utf8");
  expect(source).toMatch(/const \[cloudFolderGrant\] = useState\(\(\) => cloudFolderGrants\(\)\);/);
  expect(source).toMatch(
    /const \[startCloud\] = useState\(\(\) =>\s*grantedCloudStart\(\s*pickedChatCloudCall\(reservedCloudCall\(callNative, cloudReservation\), \(ms\) => harnessSwitch\.pickSession\(ms\)\),\s*cloudFolderGrant,?\s*\),?\s*\);/,
  );
  // The New Tab page's pick is drawn in the pane body (pane/PaneBody.tsx).
  const body = readFileSync(join(import.meta.dir, "pane", "PaneBody.tsx"), "utf8");
  expect(body).toMatch(/newTabProjectPick\(callNative, cloudOfferable, cloudFolderGrant\.granting\)/);
  expect(source).not.toMatch(/oneCloudStart\(/);
  expect(body).not.toMatch(/oneCloudStart\(/);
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

test("a Cloud start from a page with a pick names the pick's local session as the chat it replaces", async () => {
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const native = async (method: string, params: Record<string, unknown> = {}) => {
    calls.push({ method, params });
    return { ok: true };
  };
  const waits: number[] = [];
  const call = pickedChatCloudCall(native, async (ms) => {
    waits.push(ms);
    return "codex-session";
  });
  await call("cloud.startChat", { key: "k", task: "1+1", harness: "codex", model: "gpt-6.1-sol" });
  expect(calls.at(-1)).toEqual({
    method: "cloud.startChat",
    params: { key: "k", task: "1+1", harness: "codex", model: "gpt-6.1-sol", replacesChat: "codex-session" },
  });
  expect(waits).toHaveLength(1);
  expect(waits[0]).toBeLessThan(30_000);
  // An empty local chat's start already names its chat; other calls pass through untouched.
  await call("cloud.startChat", { key: "k2", replacesChat: "empty-chat" });
  expect(calls.at(-1)?.params.replacesChat).toBe("empty-chat");
  await call("cloud.reserve", { composeKey: "c" });
  expect(calls.at(-1)).toEqual({ method: "cloud.reserve", params: { composeKey: "c" } });
  expect(waits).toHaveLength(1);
});

test("a Cloud start from a page with no pick goes as it is", async () => {
  const calls: Record<string, unknown>[] = [];
  const call = pickedChatCloudCall(
    async (_method, params = {}) => {
      calls.push(params);
      return { ok: true };
    },
    async () => undefined,
  );
  await call("cloud.startChat", { key: "k", task: "1+1", home: true });
  expect(calls).toEqual([{ key: "k", task: "1+1", home: true }]);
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
    /const onOtherMachinePage = pageOnOtherMachine\(\{ cloudMachineID, origin: snapshot\.origin, summary: snapshot\.summary \}\);/,
  );
  expect(source).toMatch(
    /const cloudOfferable = !onOtherMachinePage && \(sandboxOfferable \|\| emptyLocalChat \|\| pickOnlyChat\);/,
  );
  expect(source).toMatch(/const cloudPicked = sandbox\.mode === "cloud" && !onOtherMachinePage && /);
});

test("a page's Cloud send that ended here puts its folder back on the composer's chip (cmux#63348)", () => {
  // The card read "cmuxterm-hq" while the chip the prompt came back to read "No folder".
  expect(cloudPageFolderBack({ cwd: "/Users/me/cmuxterm-hq" })).toBe("/Users/me/cmuxterm-hq");
  // The machine's home: No folder on the chip too.
  expect(cloudPageFolderBack({ home: true })).toBe("");
  // A start that named neither leaves the chip as it is.
  expect(cloudPageFolderBack({})).toBeUndefined();
});
