import { expect, test } from "bun:test";
import { CLOUD_V2_HARNESS } from "./cloudV2";
import { extraConfigOptions } from "./agentOptions";
import {
  CLOUD_V2_OPTION,
  cloudV2GitHubConnect,
  cloudV2Meta,
  cloudV2MoveGrant,
  cloudV2Offload,
  cloudV2StartOptions,
  splitCloudV2Options,
  type CloudV2Meta,
  type CloudV2MovePort,
  cloudV2SetPolicy,
  cloudV2ShowChat,
} from "./cloudV2Moves";

/// A pane on `chat`, whose bridge answers each option set from `answers` (a status asked past the list: the last).
function pane(
  chat: { sessionId?: string; harness?: string; cwd?: string },
  answers: (CloudV2Meta | undefined)[] = [],
  over: Partial<CloudV2MovePort> = {},
) {
  const sets: [string, string][] = [];
  const opened: string[] = [];
  const shown: string[] = [];
  const notices: string[] = [];
  const reports: [string, string | undefined, string?][] = [];
  let asked = 0;
  const port: CloudV2MovePort = {
    on: () => true,
    chat: () => chat,
    open: async (folder) => {
      opened.push(folder);
      return "cloud-chat";
    },
    set: async (configId, value) => {
      sets.push([configId, value]);
      const answer = answers[Math.min(asked, answers.length - 1)];
      asked += 1;
      return answer;
    },
    show: (sessionId) => void shown.push(sessionId),
    notice: (text) => void notices.push(text),
    report: (sessionId, move) =>
      void reports.push(move?.files ? [sessionId, move.state, move.files.join(",")] : [sessionId, move?.state]),
    wait: async () => undefined,
    ...over,
  };
  return { port, sets, opened, shown, notices, reports };
}

test("the chat shown again is the tab's chat too, once it opened", async () => {
  const kept: string[] = [];
  const persist = async (sessionId: string) => void kept.push(sessionId);
  let open: (sessionId: string | undefined) => void = () => undefined;
  const showing = cloudV2ShowChat({ select: () => new Promise((resolve) => (open = resolve)) }, "local-1", persist);
  expect(kept).toEqual([]);
  open("local-1");
  await showing;
  expect(kept).toEqual(["local-1"]);
  // The person went elsewhere meanwhile, or it did not open: the tab stays as it is.
  await cloudV2ShowChat({ select: async () => undefined }, "local-1", persist);
  await cloudV2ShowChat({ select: () => Promise.reject(new Error("gone")) }, "local-1", persist);
  await cloudV2ShowChat(undefined, "local-1", persist);
  expect(kept).toEqual(["local-1"]);
});

test("off, or a move that is not Cloud v2's: nothing is asked and the caller runs the app's move", async () => {
  const off = pane({ sessionId: "c1", harness: "claude", cwd: "/w" }, [], { on: () => false });
  expect(await cloudV2Offload("move", off.port)).toBe(false);
  expect(off.sets).toEqual([]);
  expect(off.opened).toEqual([]);
  // Bring Back of a chat that is not on the bridge (a v1 Cloud chat) stays the app's.
  const classic = pane({ sessionId: "c1", harness: "claude", cwd: "/w" });
  expect(await cloudV2Offload("bringBack", classic.port)).toBe(false);
  expect(classic.sets).toEqual([]);
  // A local chat with no folder has nothing to move.
  const bare = pane({ sessionId: "c1", harness: "claude" });
  expect(await cloudV2Offload("move", bare.port)).toBe(false);
  expect(bare.opened).toEqual([]);
});

test("Move to Cloud of a local chat opens a bridge chat in its folder and names the chat to move", async () => {
  const p = pane({ sessionId: "local-1", harness: "claude", cwd: "/Users/me/paint" }, [
    undefined,
    { move: { state: "moving", to: "cloud" } },
    { move: { state: "done", to: "cloud" }, moved: { local: "local-1", place: "cloud", policy: "cloud" } },
  ]);
  expect(await cloudV2Offload("move", p.port)).toBe(true);
  expect(p.opened).toEqual(["/Users/me/paint"]);
  expect(p.sets).toEqual([
    [CLOUD_V2_OPTION.moveFrom, "local-1"],
    [CLOUD_V2_OPTION.move, "status"],
    [CLOUD_V2_OPTION.move, "status"],
  ]);
  expect(p.notices).toEqual([]);
  expect(p.shown).toEqual([]);
  // The move shows on the machine row only: running on the local chat while the bridge chat opens, then on the
  // bridge chat until it is over.
  expect(p.reports).toEqual([
    ["local-1", "moving"],
    ["local-1", undefined],
    ["cloud-chat", "moving"],
    ["cloud-chat", undefined],
  ]);
});

test("Bring Back shows the local chat; a conflict is said with its files and the next Bring Back forces", async () => {
  const chat = { sessionId: "cloud-chat", harness: CLOUD_V2_HARNESS, cwd: "/Users/me/paint" };
  const refused = pane(chat, [
    undefined,
    { move: { state: "failed", to: "local", code: "conflict", message: "the folder changed here", files: ["a.txt"] } },
  ]);
  expect(await cloudV2Offload("bringBack", refused.port)).toBe(true);
  expect(refused.sets[0]).toEqual([CLOUD_V2_OPTION.move, "here"]);
  // Said once, and the reason and its files stay on the machine row with Retry.
  expect(refused.notices).toEqual(["Could not move this chat. Its folder on this computer has changed: a.txt"]);
  expect(refused.reports).toEqual([
    ["cloud-chat", "moving"],
    ["cloud-chat", undefined],
    ["cloud-chat", "failed", "a.txt"],
  ]);
  expect(refused.shown).toEqual([]);

  const forced = pane(chat, [
    undefined,
    { move: { state: "returning", to: "local" } },
    { move: { state: "done", to: "local" }, moved: { local: "local-1", place: "local", policy: "here" } },
  ]);
  expect(await cloudV2Offload("bringBack", forced.port)).toBe(true);
  expect(forced.sets[0]).toEqual([CLOUD_V2_OPTION.move, "here_force"]);
  expect(forced.shown).toEqual(["local-1"]);
  expect(forced.notices).toEqual([]);

  // The force is spent: the Bring Back after it asks plainly again.
  const plain = pane(chat, [undefined, { move: { state: "done", to: "local" } }]);
  await cloudV2Offload("bringBack", plain.port);
  expect(plain.sets[0]).toEqual([CLOUD_V2_OPTION.move, "here"]);
  // A pane with no row to show it still says it, on one line.
  const rowless = pane(
    chat,
    [
      undefined,
      { move: { state: "failed", to: "local", code: "busy", message: "a turn is running", files: ["a.txt"] } },
    ],
    { report: undefined },
  );
  await cloudV2Offload("bringBack", rowless.port);
  expect(rowless.notices).toEqual(["Could not move this chat. It's still working. Try again when it's done."]);
});

test("a move to Cloud that did not happen: the person is back on their chat, with the reason and Retry there", async () => {
  const local = { sessionId: "local-1", harness: "claude", cwd: "/w" };
  const NOT_HERE = "Your Cloud machine did not answer. This chat stays on your computer.";
  /// A pane that follows what is opened and shown in it, as the app's does.
  const walk = (answers: (CloudV2Meta | undefined)[], over: Partial<CloudV2MovePort> = {}) => {
    let on: { sessionId?: string; harness?: string; cwd?: string } = local;
    const p = pane(local, answers, {
      chat: () => on,
      open: async () => {
        on = { sessionId: "cloud-chat", harness: CLOUD_V2_HARNESS, cwd: "/w" };
        return "cloud-chat";
      },
      show: (sessionId) => {
        on = sessionId === "local-1" ? local : { sessionId };
      },
      ...over,
    });
    return { ...p, on: () => on.sessionId, go: (sessionId: string) => void (on = { sessionId }) };
  };
  const failed = { move: { state: "failed", to: "cloud", code: "http_502", message: NOT_HERE } } as const;

  const refused = walk([undefined, failed]);
  expect(await cloudV2Offload("move", refused.port)).toBe(true);
  expect(refused.on()).toBe("local-1");
  expect(refused.notices).toEqual(["Could not move this chat. Cloud couldn't start it. Try again in a moment."]);
  expect(refused.reports.at(-1)).toEqual(["local-1", "failed"]);
  expect(refused.reports).toContainEqual(["cloud-chat", undefined]);

  // The bridge would not even start it.
  const thrown = walk([], {
    set: async () => {
      throw new Error("this chat is working: stop it first");
    },
  });
  await cloudV2Offload("move", thrown.port);
  expect(thrown.on()).toBe("local-1");
  expect(thrown.notices).toEqual(["Could not move this chat"]);

  // Refused with no word of why, or failed with none: the person is still told that it did not happen.
  const mute = walk([undefined, { move: { state: "failed", to: "cloud" } }]);
  await cloudV2Offload("move", mute.port);
  const blank = walk([], {
    set: async () => {
      throw new Error("");
    },
  });
  await cloudV2Offload("move", blank.port);
  for (const p of [mute, blank]) {
    expect(p.on()).toBe("local-1");
    expect(p.notices).toEqual(["Could not move this chat"]);
  }

  // The person went to another chat while it moved: they stay there, and are told.
  const away = walk([undefined, { move: { state: "moving", to: "cloud" } }, failed], {
    wait: async () => away.go("other"),
  });
  await cloudV2Offload("move", away.port);
  expect(away.on()).toBe("other");
  expect(away.notices).toHaveLength(1);
  expect(away.reports.at(-1)).toEqual(["local-1", "failed"]);
});

test("a move whose Cloud chat could not start: the person is back on their chat, with the reason and Retry there", async () => {
  const local = { sessionId: "local-1", harness: "claude", cwd: "/w" };
  const failing = (reason: string | undefined) =>
    pane(local, [], { open: async () => undefined, dropFailedOpen: () => reason });

  const refused = failing("This folder is outside the folders this pane may use.");
  expect(await cloudV2Offload("move", refused.port)).toBe(true);
  expect(refused.shown).toEqual(["local-1"]);
  expect(refused.notices).toEqual(["Could not move this chat"]);
  expect(refused.reports).toEqual([
    ["local-1", "moving"],
    ["local-1", undefined],
    ["local-1", "failed"],
  ]);
  // The chat was never named to a bridge chat: there is none.
  expect(refused.sets).toEqual([]);

  // It gave no reason: the person is still told that the chat did not move.
  const mute = failing("");
  await cloudV2Offload("move", mute.port);
  expect(mute.shown).toEqual(["local-1"]);
  expect(mute.notices).toEqual(["Could not move this chat"]);

  // The person went to another chat while it started: nothing failed, and they stay there.
  const away = failing(undefined);
  expect(await cloudV2Offload("move", away.port)).toBe(true);
  expect(away.shown).toEqual([]);
  expect(away.notices).toEqual([]);
  expect(away.reports.at(-1)).toEqual(["local-1", undefined]);
});

test("a move the bridge refuses outright is said, not in its words, and is still Cloud v2's", async () => {
  const p = pane({ sessionId: "cloud-chat", harness: CLOUD_V2_HARNESS }, [], {
    set: async () => {
      throw new Error("this chat is working: stop it first");
    },
  });
  expect(await cloudV2Offload("move", p.port)).toBe(true);
  expect(p.notices).toEqual(["Could not move this chat"]);
  // Nothing ran: the row is left with no move.
  expect(p.reports).toEqual([["cloud-chat", undefined]]);
});

test("AutoCloud is asked of a bridge chat only, as its policy; a refusal is said", async () => {
  const local = pane({ sessionId: "c1", harness: "claude" });
  expect(await cloudV2SetPolicy("auto", local.port)).toBeUndefined();
  expect(local.sets).toEqual([]);
  const moved = { local: "c1", place: "cloud", policy: "auto" } as const;
  const v2 = pane({ sessionId: "b1", harness: CLOUD_V2_HARNESS }, [{ moved }]);
  expect(await cloudV2SetPolicy("auto", v2.port)).toEqual({ moved });
  expect(v2.sets).toEqual([[CLOUD_V2_OPTION.policy, "auto"]]);
  const refused = pane({ sessionId: "b1", harness: CLOUD_V2_HARNESS }, [], {
    set: async () => {
      throw new Error("this chat started in Cloud and stays there");
    },
  });
  expect(await cloudV2SetPolicy("auto", refused.port)).toBeUndefined();
  expect(refused.notices).toEqual(["this chat started in Cloud and stays there"]);
});

test("the Cloud options of a start become the bridge's options, set on the opened chat rather than held", () => {
  const options = cloudV2StartOptions({
    task: "fix it",
    cwd: "/Users/me/paint",
    environment: "env_1",
    snapshot: "snap_1",
    envVars: [
      { name: "API_URL", value: "https://example.test" },
      // Picked from the chat's folder: named by reference, the value never leaves the page (the bridge reads it).
      { name: "MODE", scope: "folder", secretRef: "folder:.env#MODE" },
      // The app marked it secret, though its name does not look like one: never a plain variable, so left out.
      { name: "SIGNING_PHRASE", scope: "folder", secretRef: "folder:.env#SIGNING_PHRASE", secret: true },
      // A credential-shaped name is left out too, by reference or by value.
      { name: "OPENAI_API_KEY", scope: "folder", secretRef: "folder:.env#OPENAI_API_KEY" },
      { name: "DB_PASSWORD", scope: "dependency", value: "typed-here" },
      // A saved environment's variables are that environment's own on Cloud v2: no option of the start.
      { name: "", scope: "dependency", secretRef: "env:env_1" },
      { name: "DEP", scope: "dependency", secretRef: "env:env_1" },
    ],
  } as Parameters<typeof cloudV2StartOptions>[0]);
  expect(options).toEqual({
    [CLOUD_V2_OPTION.environment]: "env_1",
    [CLOUD_V2_OPTION.snapshot]: "snap_1",
    [CLOUD_V2_OPTION.env]: JSON.stringify({ API_URL: "https://example.test" }),
    [CLOUD_V2_OPTION.envRefs]: JSON.stringify({ MODE: "folder:.env#MODE" }),
  });
  expect(JSON.stringify(options)).not.toMatch(/SIGNING_PHRASE|OPENAI_API_KEY|DB_PASSWORD|typed-here/);
  expect(cloudV2StartOptions({ task: "fix it" } as Parameters<typeof cloudV2StartOptions>[0])).toEqual({});
  expect(splitCloudV2Options({ ...options, effort: "high" })).toEqual({
    held: { effort: "high" },
    direct: [
      [CLOUD_V2_OPTION.environment, "env_1"],
      [CLOUD_V2_OPTION.snapshot, "snap_1"],
      [CLOUD_V2_OPTION.env, JSON.stringify({ API_URL: "https://example.test" })],
      [CLOUD_V2_OPTION.envRefs, JSON.stringify({ MODE: "folder:.env#MODE" })],
    ],
  });
});

test("the GitHub card's Connect opens Cloud v2's page for a bridge chat only, and only an https one", async () => {
  const urls: string[] = [];
  const openURL = (url: string) => void urls.push(url);
  const local = pane({ harness: "claude" });
  expect(await cloudV2GitHubConnect({ ...local.port, openURL })).toBe(false);
  expect(local.sets).toEqual([]);

  const v2 = pane({ harness: CLOUD_V2_HARNESS }, [{ github: { connectUrl: "https://cloud.example/connect?state=1" } }]);
  expect(await cloudV2GitHubConnect({ ...v2.port, openURL })).toBe(true);
  expect(v2.sets).toEqual([[CLOUD_V2_OPTION.github, "connect"]]);
  expect(urls).toEqual(["https://cloud.example/connect?state=1"]);

  const bad = pane({ harness: CLOUD_V2_HARNESS }, [{ github: { connectUrl: "file:///etc/passwd" } }]);
  await expect(cloudV2GitHubConnect({ ...bad.port, openURL })).rejects.toThrow();
  expect(urls).toHaveLength(1);
});

test("the bridge's word of a chat is read from the answer's _meta, and from nothing else", () => {
  expect(cloudV2Meta({ _meta: { "cmux.cloud": { threadId: "t1" } } })).toEqual({ threadId: "t1" });
  expect(cloudV2Meta({ configOptions: [] })).toBeUndefined();
  expect(cloudV2Meta(undefined)).toBeUndefined();
  expect(cloudV2Meta({ _meta: { "cmux.cloud": "x" } })).toBeUndefined();
});

test("a repository picked for the folder names the bridge's repo, by its short name or its GitHub URL", () => {
  const start = (cwd: string) =>
    cloudV2StartOptions({ task: "fix it", cwd } as Parameters<typeof cloudV2StartOptions>[0]);
  expect(start("github:manaflow-ai/cmux")).toEqual({ [CLOUD_V2_OPTION.repo]: "manaflow-ai/cmux" });
  expect(start("git:https://github.com/manaflow-ai/cmux.git")).toEqual({ [CLOUD_V2_OPTION.repo]: "manaflow-ai/cmux" });
  expect(start("git:https://github.com/manaflow-ai/cmux")).toEqual({ [CLOUD_V2_OPTION.repo]: "manaflow-ai/cmux" });
  // Another host has no Cloud v2 clone yet; a URL that only looks like GitHub names nothing.
  expect(start("git:https://gitlab.com/group/project.git")).toEqual({});
  expect(start("git:https://github.com.evil.test/a/b")).toEqual({});
  expect(start("git:https://github.com/a/b/c")).toEqual({});
});

test("a v2 chat's footer draws no picker for its place options", () => {
  const size = {
    id: "cloud_machine_size",
    name: "Machine size",
    currentValue: "sm",
    options: [{ value: "sm" }, { value: "md" }],
  };
  const other = { id: "sandbox", name: "Sandbox", currentValue: "on", options: [{ value: "on" }, { value: "off" }] };
  const summary = (harness: string) =>
    ({ harness, configOptions: [size, other] }) as Parameters<typeof extraConfigOptions>[0];
  expect(extraConfigOptions(summary("cloud-v2")).map((option) => option.id)).toEqual(["sandbox"]);
  expect(extraConfigOptions(summary("claude")).map((option) => option.id)).toEqual(["cloud_machine_size", "sandbox"]);
});

test("Move to Cloud asks the host for the local chat's folder before the bridge chat opens there", async () => {
  // A chat started outside this pane (the CLI's --cwd) runs in a folder the pane may not name: the bridge chat's
  // session/new there was refused (transport.path_outside_roots) until the person's click granted it.
  const order: string[] = [];
  const native = async (method: string, params?: Record<string, unknown>) => {
    order.push(`${method} ${String(params?.cwd)}`);
    return { status: "ok", cwd: params?.cwd };
  };
  const p = pane(
    { sessionId: "local-1", harness: "claude", cwd: "/Users/me/elsewhere" },
    [undefined, { move: { state: "done", to: "cloud" } }],
    { grant: (folder) => cloudV2MoveGrant(native, folder) },
  );
  const open = p.port.open;
  p.port.open = (folder) => {
    order.push(`open ${folder}`);
    return open(folder);
  };
  expect(await cloudV2Offload("move", p.port)).toBe(true);
  expect(order).toEqual(["workspace.useFolder /Users/me/elsewhere", "open /Users/me/elsewhere"]);
  // A chat already on the bridge, and Bring Back, open nothing and so ask for no folder.
  order.length = 0;
  const onBridge = pane(
    { sessionId: "cloud-1", harness: "cloud-v2", cwd: "/w" },
    [{ move: { state: "done", to: "cloud" } }],
    {
      grant: (folder) => cloudV2MoveGrant(native, folder),
    },
  );
  expect(await cloudV2Offload("move", onBridge.port)).toBe(true);
  expect(order).toEqual([]);
});

test("a host that refuses or cannot answer the folder leaves the move to open as before", async () => {
  await cloudV2MoveGrant(async () => {
    throw new Error("transport.path_invalid");
  }, "/gone");
  const p = pane(
    { sessionId: "local-1", harness: "claude", cwd: "/w" },
    [undefined, { move: { state: "done", to: "cloud" } }],
    {
      grant: (folder) =>
        cloudV2MoveGrant(async () => {
          throw new Error("no such action");
        }, folder),
    },
  );
  expect(await cloudV2Offload("move", p.port)).toBe(true);
  expect(p.opened).toEqual(["/w"]);
});

/// The host's rule as the app applies it: one press of the person's, spent by whatever takes it first (a ticket,
/// the folder's grant, the bridge chat's start); an option set goes through only on the press or on its ticket.
function pressed(chat: { sessionId?: string; harness?: string; cwd?: string }, journal: (CloudV2Meta | undefined)[]) {
  let press = true;
  const tickets = new Map<string, string>();
  const order: string[] = [];
  let read = 0;
  const port: CloudV2MovePort = {
    on: () => true,
    chat: () => chat,
    ticket: async (configId, value) => {
      if (!press) return undefined;
      press = false;
      tickets.set("t1", `${configId}=${value}`);
      return "t1";
    },
    grant: async () => {
      order.push("grant");
      press = false;
    },
    open: async () => {
      order.push("open");
      press = false;
      return "cloud-chat";
    },
    set: async (configId, value, to) => {
      const byTicket = to?.ticket !== undefined && tickets.get(to.ticket) === `${configId}=${value}`;
      if (to?.ticket) tickets.delete(to.ticket);
      if (!byTicket && !press) throw new Error("transport.gesture_required");
      press = false;
      order.push(`set ${configId}=${value} in ${to?.sessionId ?? "shown"}`);
      return {
        move: {
          state: configId === CLOUD_V2_OPTION.move && value !== "cloud" ? "returning" : "moving",
          to: "cloud",
          at: 5,
        },
      };
    },
    status: async () => {
      const meta = journal[Math.min(read, journal.length - 1)];
      read += 1;
      return meta;
    },
    show: (sessionId) => void order.push(`show ${sessionId}`),
    notice: (text) => void order.push(`notice ${text}`),
    wait: async () => undefined,
  };
  return { port, order, reads: () => read };
}

test("Move to Cloud names the chat to move on a ticket of the press, and follows the move without asking again", async () => {
  // The app's order (cloud-v2-v15): the grant and the start spent the press, `cloud_move_from` was refused, and the
  // bridge chat sat there moving nothing. Each `cloud_move status` after it would have been refused too.
  const p = pressed({ sessionId: "local-1", harness: "claude", cwd: "/Users/me/paint" }, [
    // An earlier move's end, still the journal's latest word: not this move's.
    { move: { state: "done", to: "local", at: 1 }, moved: { local: "local-1", place: "local", policy: "here" } },
    { move: { state: "moving", to: "cloud", at: 5 } },
    { move: { state: "done", to: "cloud", at: 5 }, moved: { local: "local-1", place: "cloud", policy: "cloud" } },
  ]);
  expect(await cloudV2Offload("move", p.port)).toBe(true);
  expect(p.order).toEqual(["grant", "open", `set ${CLOUD_V2_OPTION.moveFrom}=local-1 in cloud-chat`]);
  expect(p.reads()).toBe(3);
});

test("Bring Back asks once on its press and reads its end from the journal, then shows the local chat", async () => {
  const p = pressed({ sessionId: "cloud-chat", harness: CLOUD_V2_HARNESS, cwd: "/w" }, [
    { move: { state: "returning", to: "local", at: 5 } },
    { move: { state: "done", to: "local", at: 5 }, moved: { local: "local-1", place: "local", policy: "here" } },
  ]);
  expect(await cloudV2Offload("bringBack", p.port)).toBe(true);
  expect(p.order).toEqual([`set ${CLOUD_V2_OPTION.move}=here in shown`, "show local-1"]);
});

test("an ask the bridge answers as already over is the move's end: nothing is read or asked after it", async () => {
  const p = pressed({ sessionId: "cloud-chat", harness: CLOUD_V2_HARNESS, cwd: "/w" }, []);
  p.port.set = async () => ({ move: { state: "failed", to: "cloud", at: 9, message: "no local chat to move" } });
  const notices: string[] = [];
  p.port.notice = (text) => void notices.push(text);
  expect(await cloudV2Offload("move", p.port)).toBe(true);
  expect(p.reads()).toBe(0);
  expect(notices).toEqual(["Could not move this chat"]);
});
