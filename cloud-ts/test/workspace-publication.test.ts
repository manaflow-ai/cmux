import { describe, expect, test } from "bun:test";
import type { ChatEvent, FromControl, Principal } from "@cloud-ts/protocol";
import { Control } from "../server/control/src/control.ts";
import {
  Store,
  WorkspaceAuthorizationError,
  WorkspaceConflictError,
  WorkspaceTombstonedError,
  type WorkspaceSeal,
} from "../server/control/src/db.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { Refused } from "../server/control/src/refusal.ts";
import { BunSql } from "../server/control/src/sql.ts";
import { removeDir, tempDir } from "./tmp.ts";

const SCOPE = "team1.user1.dev1";
const SEAL_A: WorkspaceSeal = {
  scope: SCOPE,
  workspace: "fork-a",
  snapshot: "snap-a",
  sourceWorkspace: "base",
  sourceSnapshot: "initial",
};
const SEAL_B: WorkspaceSeal = {
  scope: SCOPE,
  workspace: "fork-b",
  snapshot: "snap-b",
  sourceWorkspace: "base",
  sourceSnapshot: "initial",
};

const editEvent = (op: string, snap: string): ChatEvent => ({
  t: "tool",
  id: `op_${op}`,
  title: `Publish ${op}`,
  status: "done",
  output: { snapshot: snap },
});

function openStore(path = ":memory:", opts: { syncAppend?: boolean } = {}) {
  const sql = new BunSql(path);
  const store = new Store(sql, opts);
  return { sql, store, close: () => sql.db.close() };
}

function seedOracle(store: Store) {
  store.putThreadRuntime({
    threadId: "t",
    runtimeKind: "workspace",
    workspaceId: "ws_logical_1",
    scope: SCOPE,
    epoch: 7,
    generation: 0,
    sourceWorkspace: "base",
    sourceSnapshot: "initial",
  });
  store.admitOperationIntent({
    threadId: "t",
    opId: "A",
    requestDigest: "edit-a",
    epoch: 7,
    baseGeneration: 0,
    sourceWorkspace: "base",
    sourceSnapshot: "initial",
    candidateForkId: "fork-a",
  });
  store.admitOperationIntent({
    threadId: "t",
    opId: "B",
    requestDigest: "edit-b",
    epoch: 7,
    baseGeneration: 0,
    sourceWorkspace: "base",
    sourceSnapshot: "initial",
    candidateForkId: "fork-b",
  });
  store.appendEventNext("t", { t: "user", text: "edit the file" });
}

function uniquePermutations(chars: string[]): string[][] {
  const counts = new Map<string, number>();
  for (const c of chars) counts.set(c, (counts.get(c) ?? 0) + 1);
  const keys = [...counts.keys()].sort();
  const out: string[][] = [];
  const cur: string[] = [];
  const walk = () => {
    if (cur.length === chars.length) {
      out.push([...cur]);
      return;
    }
    for (const k of keys) {
      const left = counts.get(k)!;
      if (!left) continue;
      counts.set(k, left - 1);
      cur.push(k);
      walk();
      cur.pop();
      counts.set(k, left);
    }
  };
  walk();
  return out;
}

function throwingDriver(): MachineDriver {
  return {
    name: "no-machine-allowed",
    capabilities: { pause: false, snapshot: false, resize: false, exec: false },
    async create() {
      throw new Error("machine driver must not be invoked for workspace threads");
    },
    async pause() {},
    async resume() {},
    async destroy() {},
    async snapshot() {
      throw new Error("unused");
    },
  };
}

describe("workspace checkpoint publication transaction", () => {
  test("restart before commit rolls back cleanly, then lost ack replays original receipt", () => {
    const dir = tempDir("ws-pub-crash");
    const dbPath = `${dir}/owner.db`;
    try {
      let handle = openStore(dbPath);
      seedOracle(handle.store);

      expect(() =>
        handle.store.publishWorkspaceRevision({
          threadId: "t",
          opId: "A",
          requestDigest: "edit-a",
          seal: SEAL_A,
          event: editEvent("A", "snap-a"),
          onBeforeEventInsert() {
            throw new Error("lost transaction before event insert");
          },
        }),
      ).toThrow("lost transaction before event insert");
      handle.close();

      // Reopen after crash before commit: head and events are untouched.
      handle = openStore(dbPath);
      const before = handle.store.getThreadRuntime("t")!;
      expect([before.generation, before.sourceWorkspace, before.sourceSnapshot]).toEqual([0, "base", "initial"]);
      expect(handle.store.events("t")).toHaveLength(1);

      const first = handle.store.publishWorkspaceRevision({
        threadId: "t",
        opId: "A",
        requestDigest: "edit-a",
        seal: SEAL_A,
        event: editEvent("A", "snap-a"),
      });
      expect(first.status).toBe("published");
      if (first.status !== "published") throw new Error("unreachable");
      expect(first.replayed).toBe(false);
      expect(first.eventSeq).toBe(2);
      expect(first.generation).toBe(1);
      handle.close(); // Caller never saw the acknowledgement.

      // Reopen after lost ack: retry returns original seq without duplicating event or advancing head.
      handle = openStore(dbPath);
      const retry = handle.store.publishWorkspaceRevision({
        threadId: "t",
        opId: "A",
        requestDigest: "edit-a",
        seal: SEAL_A,
        event: editEvent("A", "snap-a"),
      });
      expect(retry.status).toBe("published");
      if (retry.status !== "published") throw new Error("unreachable");
      expect(retry.replayed).toBe(true);
      expect(retry.eventSeq).toBe(2);
      expect(retry.generation).toBe(1);

      const head = handle.store.getThreadRuntime("t")!;
      expect([head.generation, head.sourceWorkspace, head.sourceSnapshot]).toEqual([1, "fork-a", "snap-a"]);
      expect(handle.store.events("t")).toHaveLength(2);
      handle.close();
    } finally {
      removeDir(dir);
    }
  });

  test("missing, unauthorized, or mismatched receipt is rejected without mutating head", () => {
    const { store, close } = openStore();
    try {
      seedOracle(store);

      expect(
        store.publishWorkspaceRevision({
          threadId: "t",
          opId: "A",
          requestDigest: "edit-a",
          seal: null,
          event: editEvent("A", "snap-a"),
        }),
      ).toEqual({ status: "unconfirmed" });

      const unauthorizedSeals: WorkspaceSeal[] = [
        SEAL_B,
        { ...SEAL_A, sourceWorkspace: "unrelated" },
        { ...SEAL_A, sourceSnapshot: "wrong-cut" },
        { ...SEAL_A, scope: "team1.user2.dev1" },
        { ...SEAL_A, scope: "team1.user1.dev2" },
      ];
      for (const wrong of unauthorizedSeals) {
        expect(() =>
          store.publishWorkspaceRevision({
            threadId: "t",
            opId: "A",
            requestDigest: "edit-a",
            seal: wrong,
            event: editEvent("A", wrong.snapshot),
          }),
        ).toThrow(WorkspaceAuthorizationError);
      }

      expect(() =>
        store.publishWorkspaceRevision({
          threadId: "another-thread",
          opId: "A",
          requestDigest: "edit-a",
          seal: SEAL_A,
          event: editEvent("A", "snap-a"),
        }),
      ).toThrow(WorkspaceAuthorizationError);

      expect(store.getThreadRuntime("t")!.generation).toBe(0);

      const ok = store.publishWorkspaceRevision({
        threadId: "t",
        opId: "A",
        requestDigest: "edit-a",
        seal: SEAL_A,
        event: editEvent("A", "snap-a"),
      });
      expect(ok.status).toBe("published");
      if (ok.status === "published") expect(ok.eventSeq).toBe(2);

      // Same opId with a different request digest -> conflict.
      expect(() =>
        store.publishWorkspaceRevision({
          threadId: "t",
          opId: "A",
          requestDigest: "different",
          seal: SEAL_A,
          event: editEvent("A", "snap-a"),
        }),
      ).toThrow(WorkspaceConflictError);

      // Same opId and digest with a different sealed snapshot -> conflict.
      expect(() =>
        store.publishWorkspaceRevision({
          threadId: "t",
          opId: "A",
          requestDigest: "edit-a",
          seal: { ...SEAL_A, snapshot: "other" },
          event: editEvent("A", "other"),
        }),
      ).toThrow(WorkspaceConflictError);
    } finally {
      close();
    }
  });

  test("old receipt survives later ordinary chat event, later edit, and holder handoff", () => {
    const { store, close } = openStore();
    try {
      seedOracle(store);

      const first = store.publishWorkspaceRevision({
        threadId: "t",
        opId: "A",
        requestDigest: "edit-a",
        seal: SEAL_A,
        event: editEvent("A", "snap-a"),
      });
      expect(first.status).toBe("published");
      if (first.status === "published") expect(first.eventSeq).toBe(2);

      // Ordinary chat event shares the single sequence allocator (seq 3).
      const chatEv = store.appendEventNext("t", { t: "text", text: "ordinary reply" });
      expect(chatEv.seq).toBe(3);

      // Holder handoff advances epoch 7 -> 8; new op D targets generation 1.
      const handedOff = store.advanceThreadEpoch("t", 8);
      expect(handedOff.epoch).toBe(8);
      store.admitOperationIntent({
        threadId: "t",
        opId: "D",
        requestDigest: "edit-d",
        epoch: 8,
        baseGeneration: 1,
        sourceWorkspace: "fork-a",
        sourceSnapshot: "snap-a",
        candidateForkId: "fork-d",
      });

      const sealD: WorkspaceSeal = {
        scope: SCOPE,
        workspace: "fork-d",
        snapshot: "snap-d",
        sourceWorkspace: "fork-a",
        sourceSnapshot: "snap-a",
      };
      const second = store.publishWorkspaceRevision({
        threadId: "t",
        opId: "D",
        requestDigest: "edit-d",
        seal: sealD,
        event: editEvent("D", "snap-d"),
      });
      expect(second.status).toBe("published");
      if (second.status === "published") {
        expect(second.eventSeq).toBe(4);
        expect(second.generation).toBe(2);
      }

      // Late authorized retry of A returns original seq 2 without moving head backwards.
      const replayA = store.publishWorkspaceRevision({
        threadId: "t",
        opId: "A",
        requestDigest: "edit-a",
        seal: SEAL_A,
        event: editEvent("A", "snap-a"),
      });
      expect(replayA.status).toBe("published");
      if (replayA.status === "published") {
        expect(replayA.replayed).toBe(true);
        expect(replayA.eventSeq).toBe(2);
        expect(replayA.generation).toBe(1);
      }

      // Stale sibling B admitted against generation 0 / epoch 7 is detached.
      expect(
        store.publishWorkspaceRevision({
          threadId: "t",
          opId: "B",
          requestDigest: "edit-b",
          seal: SEAL_B,
          event: editEvent("B", "snap-b"),
        }),
      ).toEqual({ status: "detached" });

      const head = store.getThreadRuntime("t")!;
      expect([head.epoch, head.generation, head.sourceWorkspace, head.sourceSnapshot]).toEqual([8, 2, "fork-d", "snap-d"]);
      expect(store.events("t").map((e) => e.seq)).toEqual([1, 2, 3, 4]);
    } finally {
      close();
    }
  });

  test("all 180 completion, retry, cancel, and handoff permutations satisfy single-winner invariant", () => {
    const schedules = uniquePermutations(["A", "A", "B", "B", "C", "H"]);
    expect(schedules).toHaveLength(180);

    for (const order of schedules) {
      const { store, close } = openStore();
      try {
        seedOracle(store);
        const handoffIdx = order.indexOf("H");
        const beforeHandoff = order.slice(0, handoffIdx);
        const eligible = beforeHandoff.filter((op, i) => op === "B" || (op === "A" && !order.slice(0, i).includes("C")));
        const winner = eligible[0] ?? null;

        for (const op of order) {
          if (op === "C") {
            store.cancelOperationIntent("t", "A");
          } else if (op === "H") {
            store.advanceThreadEpoch("t");
          } else {
            const seal = op === "A" ? SEAL_A : SEAL_B;
            const res = store.publishWorkspaceRevision({
              threadId: "t",
              opId: op,
              requestDigest: `edit-${op.toLowerCase()}`,
              seal,
              event: editEvent(op, seal.snapshot),
            });
            const won = res.status === "published" && res.eventSeq === 2;
            expect(won).toBe(op === winner);
          }
        }

        const publishedEvents = store.events("t", 1);
        expect(publishedEvents).toHaveLength(winner ? 1 : 0);
        if (winner) {
          expect(publishedEvents[0]!.seq).toBe(2);
          expect((publishedEvents[0]!.ev as { id?: string }).id).toBe(`op_${winner}`);
        }

        const head = store.getThreadRuntime("t")!;
        const sealed = winner === "A" ? SEAL_A : winner === "B" ? SEAL_B : null;
        expect([head.generation, head.sourceWorkspace, head.sourceSnapshot]).toEqual(
          sealed ? [1, sealed.workspace, sealed.snapshot] : [0, "base", "initial"],
        );
      } finally {
        close();
      }
    }
  });

  test("drains buffered events before allocating publication seq and rejects duplicate seq inserts", () => {
    const { store, close } = openStore(":memory:", { syncAppend: false });
    try {
      seedOracle(store);
      // Buffer an ordinary event without flushing yet (seq 2).
      store.appendEvent("t", { seq: 2, ts: Date.now(), ev: { t: "text", text: "streamed" } });

      // Publication drains the buffered batch first and allocates seq 3 (no collision with seq 2).
      const pub = store.publishWorkspaceRevision({
        threadId: "t",
        opId: "A",
        requestDigest: "edit-a",
        seal: SEAL_A,
        event: editEvent("A", "snap-a"),
      });
      expect(pub.status).toBe("published");
      if (pub.status === "published") expect(pub.eventSeq).toBe(3);
      expect(store.events("t").map((e) => e.seq)).toEqual([1, 2, 3]);

      // Duplicate seq insert is rejected rather than silently overwriting an existing event.
      store.appendEvent("t", { seq: 3, ts: Date.now(), ev: { t: "text", text: "overwrite attempt" } });
      expect(() => store.flush()).toThrow();
    } finally {
      close();
    }
  });

  test("candidate fork must be bound before publish and rejects rebinding to a different fork", () => {
    const { store, close } = openStore();
    try {
      store.putThreadRuntime({
        threadId: "t",
        runtimeKind: "workspace",
        workspaceId: "ws_1",
        scope: SCOPE,
        epoch: 1,
        generation: 0,
        sourceWorkspace: "base",
        sourceSnapshot: "initial",
      });
      // Admit without candidateForkId yet.
      const intent = store.admitOperationIntent({
        threadId: "t",
        opId: "op1",
        requestDigest: "d1",
        epoch: 1,
        baseGeneration: 0,
        sourceWorkspace: "base",
        sourceSnapshot: "initial",
      });
      expect(intent.candidateForkId).toBeNull();
      // Idempotent admission retry succeeds; digest mismatch throws.
      expect(
        store.admitOperationIntent({
          threadId: "t",
          opId: "op1",
          requestDigest: "d1",
          epoch: 1,
          baseGeneration: 0,
          sourceWorkspace: "base",
          sourceSnapshot: "initial",
        }).opId,
      ).toBe("op1");
      expect(() =>
        store.admitOperationIntent({
          threadId: "t",
          opId: "op1",
          requestDigest: "d2",
          epoch: 1,
          baseGeneration: 0,
          sourceWorkspace: "base",
          sourceSnapshot: "initial",
        }),
      ).toThrow(WorkspaceConflictError);

      // Cannot publish before fork is bound.
      expect(() =>
        store.publishWorkspaceRevision({
          threadId: "t",
          opId: "op1",
          requestDigest: "d1",
          seal: SEAL_A,
          event: editEvent("op1", "snap-a"),
        }),
      ).toThrow(WorkspaceAuthorizationError);

      // Bind fork idempotently; conflicting rebind throws.
      expect(store.bindOperationCandidateFork("t", "op1", "fork-a").candidateForkId).toBe("fork-a");
      expect(store.bindOperationCandidateFork("t", "op1", "fork-a").candidateForkId).toBe("fork-a");
      expect(() => store.bindOperationCandidateFork("t", "op1", "fork-b")).toThrow(WorkspaceConflictError);

      const pub = store.publishWorkspaceRevision({
        threadId: "t",
        opId: "op1",
        requestDigest: "d1",
        seal: SEAL_A,
        event: editEvent("op1", "snap-a"),
      });
      expect(pub.status).toBe("published");
    } finally {
      close();
    }
  });

  test("tombstoned thread rejects late completions, new admissions, and event appends", () => {
    const { store, close } = openStore();
    try {
      seedOracle(store);
      store.putThread({
        id: "t",
        title: "To delete",
        machineId: null,
        sessionId: "s_t",
        agent: "echo",
        model: null,
        createdAt: Date.now(),
        lastSeq: 1,
        status: "ready",
        marks: {},
        runtime: { kind: "workspace", workspaceId: "ws_logical_1", generation: 0 },
      });

      store.deleteThread("t");
      expect(store.getThread("t")).toBeUndefined();
      expect(store.events("t")).toHaveLength(0);
      expect(store.getThreadRuntime("t")?.tombstoned).toBe(true);
      expect(store.getOperationIntent("t", "A")?.status).toBe("cancelled");

      // Wrong scope still throws authorization error (does not leak tombstone).
      expect(() =>
        store.publishWorkspaceRevision({
          threadId: "t",
          opId: "A",
          requestDigest: "edit-a",
          seal: { ...SEAL_A, scope: "wrong.scope" },
          event: editEvent("A", "snap-a"),
        }),
      ).toThrow(WorkspaceAuthorizationError);

      // Authorized late completion is rejected as tombstoned and does not recreate thread/events.
      expect(
        store.publishWorkspaceRevision({
          threadId: "t",
          opId: "A",
          requestDigest: "edit-a",
          seal: SEAL_A,
          event: editEvent("A", "snap-a"),
        }),
      ).toEqual({ status: "tombstoned" });
      expect(store.getThread("t")).toBeUndefined();
      expect(store.events("t")).toHaveLength(0);
      expect(store.getThreadRuntime("t")?.generation).toBe(0);

      // New admissions and direct event appends are blocked on tombstoned threads.
      expect(() =>
        store.admitOperationIntent({
          threadId: "t",
          opId: "C",
          requestDigest: "edit-c",
          epoch: 7,
          baseGeneration: 0,
          sourceWorkspace: "base",
          sourceSnapshot: "initial",
          candidateForkId: "fork-c",
        }),
      ).toThrow(WorkspaceTombstonedError);
      expect(() => store.appendEventNext("t", { t: "text", text: "late" })).toThrow(WorkspaceTombstonedError);
    } finally {
      close();
    }
  });
});

describe("durable create-key idempotency and workspace runtime seam in Control", () => {
  test("clientRef survives restart past 1,000 threads, isolates scopes, and rejects digest mismatches", () => {
    const dir = tempDir("ws-create-keys-1000");
    const dbPath = `${dir}/control.db`;
    const alice: Principal = { kind: "user", userId: "u_alice", teamId: "team_1", role: "member" };
    const bob: Principal = { kind: "user", userId: "u_bob", teamId: "team_1", role: "member" };
    try {
      const sql1 = new BunSql(dbPath);
      const store1 = new Store(sql1, { syncAppend: true });
      const c1 = new Control({
        store: store1,
        driver: throwingDriver(),
        controlUrl: () => "ws://127.0.0.1:0/v1/machine",
        pool: {},
        warmAgents: "",
        idlePauseMs: 0,
      });

      const first = c1.createThread(
        {
          agent: "echo",
          prompt: "initial workspace task",
          clientRef: "create-key-0",
          runtime: { kind: "workspace" },
        },
        alice,
      );
      expect(first.machineId).toBeNull();
      expect(first.runtime?.kind).toBe("workspace");

      // Insert 1,005 newer threads so `first` falls outside Control's 1,000-thread startup cache.
      const baseTs = first.createdAt + 10;
      sql1.transaction(() => {
        for (let i = 1; i <= 1005; i++) {
          store1.putThread({
            id: `th_filler_${i}`,
            title: `Filler ${i}`,
            machineId: null,
            sessionId: `s_filler_${i}`,
            agent: "echo",
            model: null,
            createdAt: baseTs + i,
            lastSeq: 0,
            status: "ready",
            marks: {},
            teamId: alice.teamId,
            createdBy: alice.userId,
          });
        }
      });

      // Mark `first` as error to verify failed starts still deduplicate under durable create keys.
      c1.updateThread(first.id, { status: "error" });
      c1.shutdown();
      sql1.db.close();

      // Restart Control on the same SQLite database.
      const sql2 = new BunSql(dbPath);
      const store2 = new Store(sql2, { syncAppend: true });
      const c2 = new Control({
        store: store2,
        driver: throwingDriver(),
        controlUrl: () => "ws://127.0.0.1:0/v1/machine",
        pool: {},
        warmAgents: "",
        idlePauseMs: 0,
      });

      // Confirm `first` is beyond the 1,000 most recent threads loaded at startup.
      expect(c2.listThreads(alice)).toHaveLength(1000);
      expect(c2.listThreads(alice).some((t) => t.id === first.id)).toBe(false);

      // Identical retry recovers the exact original thread without creating a second one.
      const recovered = c2.createThread(
        {
          agent: "echo",
          prompt: "initial workspace task",
          clientRef: "create-key-0",
          runtime: { kind: "workspace" },
        },
        alice,
      );
      expect(recovered.id).toBe(first.id);
      expect(recovered.runtime).toEqual(first.runtime);

      // Durable clientRef lookup also finds it.
      expect(c2.findThreadsByClientRef("create-key-0", alice).map((t) => t.id)).toEqual([first.id]);

      // Different request under the same (scope, clientRef) is rejected with 409.
      let caught: unknown;
      try {
        c2.createThread(
          {
            agent: "echo",
            prompt: "changed prompt under same key",
            clientRef: "create-key-0",
            runtime: { kind: "workspace" },
          },
          alice,
        );
      } catch (e) {
        caught = e;
      }
      expect(caught).toBeInstanceOf(Refused);
      expect((caught as Refused).code).toBe("idempotency_key_mismatch");
      expect((caught as Refused).status).toBe(409);

      // Different user scope can reuse the same clientRef independently.
      const bobThread = c2.createThread(
        {
          agent: "echo",
          prompt: "bob task",
          clientRef: "create-key-0",
          runtime: { kind: "workspace" },
        },
        bob,
      );
      expect(bobThread.id).not.toBe(first.id);

      // Deleting the thread tombstones it; retrying the same create key refuses instead of recreating.
      expect(c2.deleteThread(first.id)).toBe("deleted");
      let deletedErr: unknown;
      try {
        c2.createThread(
          {
            agent: "echo",
            prompt: "initial workspace task",
            clientRef: "create-key-0",
            runtime: { kind: "workspace" },
          },
          alice,
        );
      } catch (e) {
        deletedErr = e;
      }
      expect(deletedErr).toBeInstanceOf(Refused);
      expect((deletedErr as Refused).code).toBe("thread_deleted");
      expect((deletedErr as Refused).status).toBe(410);

      c2.shutdown();
      sql2.db.close();
    } finally {
      removeDir(dir);
    }
  });

  test("workspace thread allocates zero machines, publishes to subscribers after commit, and supports nonzero-cursor reconnect", async () => {
    const dir = tempDir("ws-control-live");
    const dbPath = `${dir}/control.db`;
    try {
      const sql = new BunSql(dbPath);
      const store = new Store(sql, { syncAppend: true });
      const control = new Control({
        store,
        driver: throwingDriver(),
        controlUrl: () => "ws://127.0.0.1:0/v1/machine",
        pool: {},
        warmAgents: "",
        idlePauseMs: 0,
      });

      const thread = control.createThread({
        agent: "echo",
        prompt: "patch README",
        runtime: { kind: "workspace", workspaceId: "ws_pub_live" },
      });
      expect(thread.machineId).toBeNull();
      expect(thread.runtime).toEqual({ kind: "workspace", workspaceId: "ws_pub_live", generation: 0 });
      expect(control.listMachines()).toHaveLength(0);
      expect(control.wakeThread(thread.id)).toEqual({ asked: false });

      // Bind initial physical source snapshot and scope.
      store.putThreadRuntime({
        threadId: thread.id,
        runtimeKind: "workspace",
        workspaceId: "ws_pub_live",
        scope: SCOPE,
        epoch: 1,
        generation: 0,
        sourceWorkspace: "base",
        sourceSnapshot: "initial",
      });

      const live1: FromControl[] = [];
      control.subscribe(thread.id, { principal: null, send: (m) => live1.push(m) }, 0);
      const initialSnap = live1.find((m) => m.op === "snapshot") as Extract<FromControl, { op: "snapshot" }>;
      expect(initialSnap.events).toHaveLength(1);
      expect(initialSnap.events[0]!.seq).toBe(1);

      store.admitOperationIntent({
        threadId: thread.id,
        opId: "op_1",
        requestDigest: "dig_1",
        epoch: 1,
        baseGeneration: 0,
        sourceWorkspace: "base",
        sourceSnapshot: "initial",
        candidateForkId: "fork-a",
      });

      const pub1 = control.publishWorkspaceRevision({
        threadId: thread.id,
        opId: "op_1",
        requestDigest: "dig_1",
        seal: SEAL_A,
        event: editEvent("op_1", "snap-a"),
      });
      expect(pub1.status).toBe("published");
      if (pub1.status !== "published") throw new Error("unreachable");
      expect(pub1.eventSeq).toBe(2);
      expect(pub1.generation).toBe(1);
      expect(control.getThread(thread.id)?.runtime).toEqual({ kind: "workspace", workspaceId: "ws_pub_live", generation: 1 });
      expect(control.getThread(thread.id)?.machineId).toBeNull();

      // Replayed publish does not broadcast duplicate live events.
      const beforeReplayCount = live1.length;
      const replay1 = control.publishWorkspaceRevision({
        threadId: thread.id,
        opId: "op_1",
        requestDigest: "dig_1",
        seal: SEAL_A,
        event: editEvent("op_1", "snap-a"),
      });
      expect(replay1.status).toBe("published");
      if (replay1.status === "published") expect(replay1.replayed).toBe(true);
      expect(live1.length).toBe(beforeReplayCount);

      // Second revision advances generation 1 -> 2 and seq -> 3.
      store.admitOperationIntent({
        threadId: thread.id,
        opId: "op_2",
        requestDigest: "dig_2",
        epoch: 1,
        baseGeneration: 1,
        sourceWorkspace: "fork-a",
        sourceSnapshot: "snap-a",
        candidateForkId: "fork-d",
      });
      const pub2 = control.publishWorkspaceRevision({
        threadId: thread.id,
        opId: "op_2",
        requestDigest: "dig_2",
        seal: { scope: SCOPE, workspace: "fork-d", snapshot: "snap-d", sourceWorkspace: "fork-a", sourceSnapshot: "snap-a" },
        event: editEvent("op_2", "snap-d"),
      });
      expect(pub2.status).toBe("published");
      if (pub2.status === "published") {
        expect(pub2.eventSeq).toBe(3);
        expect(pub2.generation).toBe(2);
      }

      // Nonzero-cursor reconnect (`since: 2`) returns only seq 3 and updated runtime binding.
      const live2: FromControl[] = [];
      control.subscribe(thread.id, { principal: null, send: (m) => live2.push(m) }, 2);
      const resumedSnap = live2.find((m) => m.op === "snapshot") as Extract<FromControl, { op: "snapshot" }>;
      expect(resumedSnap.events.map((e) => e.seq)).toEqual([3]);
      expect(resumedSnap.thread.runtime).toEqual({ kind: "workspace", workspaceId: "ws_pub_live", generation: 2 });
      expect(resumedSnap.thread.machineId).toBeNull();

      // Prompting a workspace thread through the legacy machine link returns typed 501 refusal instead of crashing.
      let promptErr: unknown;
      try {
        await control.prompt(thread.id, "next");
      } catch (e) {
        promptErr = e;
      }
      expect(promptErr).toBeInstanceOf(Refused);
      expect((promptErr as Refused).code).toBe("workspace_runtime_unavailable");
      expect((promptErr as Refused).status).toBe(501);

      control.shutdown();
      sql.db.close();
    } finally {
      removeDir(dir);
    }
  });
});
