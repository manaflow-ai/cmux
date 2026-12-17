import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { InferenceMode } from "@cloud-ts/protocol";
import { AcpmuxSocket } from "../apps/cmux-bridge/src/acpmux.ts";
import { CLOUD, Extras, type ExtSession } from "../apps/cmux-bridge/src/extras.ts";
import { SessionStore } from "../apps/cmux-bridge/src/state.ts";
import { AutoCloud, MoveRegistry, comeBack, place, type MoveDeps, type MoveEntry } from "../apps/cmux-bridge/src/moves.ts";
import { CloudClient } from "../packages/client/src/index.ts";

const dirs: string[] = [];
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function fixture(inferenceMode?: InferenceMode) {
  const cwd = mkdtempSync(join(tmpdir(), "cmux-move-inference-"));
  dirs.push(cwd);
  const calls: string[] = [];
  const reports: unknown[] = [];
  const entry: MoveEntry = { chatId: "mv1", local: "local", agent: "claude", agentSessionId: "agent", cwd, policy: "auto", place: "local", updatedAt: 0 };
  class Local extends AcpmuxSocket {
    override async request<T>(method: string): Promise<T> {
      if (method !== "_acpmux/sessions") {
        calls.push(method);
        throw new Error(method);
      }
      return { sessions: [{ sessionId: "local", agentSessionId: "agent", harness: "cmux", family: "claude", cwd, inferenceMode, lane: { state: "working" } }] } as T;
    }
    override async stop() {
      calls.push("stop");
    }
  }
  class Client extends CloudClient {
    override async call<T>(method: string, path: string, body?: unknown): Promise<T> {
      calls.push(`${method} ${path}`);
      if (path === "/v1/threads/th1") return { thread: { inferenceMode } } as T;
      if (path === "/v1/move/chats/mv1") return { chat: { place: "cloud", threadId: "th1" } } as T;
      if (path === "/v1/move/presence") {
        reports.push(body);
        return { actions: ["move_to_cloud", "stop_local"].map((action) => ({ action, chatId: "mv1" })) } as T;
      }
      throw new Error(path);
    }
  }
  const deps: MoveDeps = {
    client: new Client({ baseUrl: "https://example.invalid" }),
    local: new Local(join(cwd, "unused.sock")),
    registry: new MoveRegistry(join(cwd, "moves.json")),
    hostId: "host",
    login: async () => {
      calls.push("login");
      return undefined;
    },
  };
  return { deps, entry, calls, reports };
}

for (const mode of ["free", "free_zdr", "zdr"] as const) {
  test(`a ${mode} local chat cannot be interrupted, registered or uploaded by a move`, async () => {
    const { deps, entry, calls } = fixture(mode);
    await expect(place(deps, "local", "cloud", { interrupt: true })).rejects.toThrow("Start a new chat");
    await expect(place(deps, "local", "auto")).rejects.toThrow("Start a new chat");
    expect(deps.registry.all()).toEqual([]);
    deps.registry.put(entry);
    await expect(place(deps, "local", "auto")).rejects.toThrow("Start a new chat");
    expect(calls).toEqual([]);
  });

  test(`a ${mode} Cloud thread cannot be brought back or reassigned by AutoCloud`, async () => {
    const { deps, entry, calls } = fixture(mode);
    const cloud = deps.registry.put({ ...entry, place: "cloud", threadId: "th1" });
    await expect(comeBack(deps, cloud, { force: true, interrupt: true })).rejects.toThrow("Start a new chat");
    await expect(place(deps, "mv1", "local")).rejects.toThrow("Start a new chat");
    await expect(place(deps, "mv1", "auto")).rejects.toThrow("Start a new chat");
    expect(calls).toEqual(["GET /v1/move/chats/mv1", "GET /v1/threads/th1", "GET /v1/threads/th1", "GET /v1/threads/th1"]);
    expect(deps.registry.find("mv1")).toEqual(cloud);
  });
}

test("the picker rejects AutoCloud and changes of location before updating the registered policy", async () => {
  const { deps, entry, calls } = fixture("zdr");
  const statePath = join(entry.cwd, "sessions.json");
  const extras = new Extras({
    client: deps.client, store: new SessionStore(statePath), statePath, size: "sm",
    log() {}, persist() {}, busy: () => false, bind: async () => {},
  }, { CMUX_CLOUD_V2_AUTO: "off" }, deps.local);
  const session: ExtSession = { id: "cv2_picker", agent: "claude", mode: "default", size: "sm", lastSeq: 0, createdAt: 1 };
  try {
    extras.registry.put({ ...entry, session: session.id, policy: "here" });
    for (const policy of ["auto", "cloud"]) {
      await expect(extras.setOption(session, CLOUD.policy, policy)).rejects.toThrow("Start a new chat");
    }
    expect(extras.registry.find(session.id)?.policy).toBe("here");
    expect(calls).toEqual([]);
    extras.registry.put({ ...entry, session: session.id, place: "cloud", threadId: "th1", policy: "cloud" });
    await expect(extras.setOption(session, CLOUD.policy, "here")).rejects.toThrow("Start a new chat");
    expect(extras.registry.find(session.id)?.policy).toBe("cloud");
    expect(calls).toEqual(["GET /v1/threads/th1"]);
  } finally {
    extras.close();
  }
});

test("an old Auto registration cannot checkpoint, take over or stop a restricted local chat", async () => {
  const { deps, entry, calls, reports } = fixture("free_zdr");
  deps.registry.put(entry);
  const auto = new AutoCloud(deps, { checkpointMs: 0 });
  for (const state of ["awake", "sleeping"] as const) {
    const actions = await auto.tick(state);
    expect(actions.map((a) => a.action)).toEqual(["move_to_cloud", "stop_local"]);
    for (const action of actions) expect(action.error).toContain("Start a new chat");
    expect(reports.at(-1)).toEqual({ hostId: "host", state, chats: [{ id: "mv1", working: false }] });
  }
  expect(calls).toEqual(["POST /v1/move/presence", "POST /v1/move/presence"]);
  expect(deps.registry.find("mv1")?.place).toBe("local");
});

test("a working chat without a route restriction still has the ordinary busy refusal", async () => {
  const { deps, calls } = fixture();
  await expect(place(deps, "local", "cloud")).rejects.toThrow("a turn is running");
  expect(calls).toEqual([]);
});
