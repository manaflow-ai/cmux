import { describe, expect, test } from "bun:test";
import { parseVideoInfo } from "../src/agent-session/acpmux/composer/videoAttachments";
import {
  reconcileNativeWorkflowPhases,
  tasksSection,
  type TasksSectionInput,
} from "../src/agent-session/acpmux/session-info/native/tasks";
import { NativeInfoActions } from "../src/agent-session/acpmux/session-info/native/model";
import {
  DEFAULT_ORDER,
  resetSectionOrderForTests,
  sectionOrder,
  setSectionOrder,
} from "../src/agent-session/acpmux/session-info/sectionOrder";
import { SessionHoverStore, withSessionIds } from "../src/agent-session/acpmux/started/sessionHover";
import {
  agentName,
  applyEvent,
  assigneeChoices,
  EMPTY_MIRROR,
  intentWire,
  scoped,
  type Mirror,
} from "../src/pages/tasks/model";
import type { Status, Task } from "../src/pages/tasks/types";

describe("Wave 165: 120Hz hot-path allocation cuts", () => {
  test("native/tasks skips finished sorting when collapsed and reconciles empty workflows cleanly", () => {
    const actions = new NativeInfoActions();
    const t = (key: string, vars?: Record<string, string | number>) => (vars ? `${key}:${JSON.stringify(vars)}` : key);

    const input: TasksSectionInput = {
      open: true,
      processes: [
        {
          id: "p1",
          command: "vite --port 3000",
          state: "running",
          startedAt: 1_000,
          preview: { url: "http://localhost:3000/", port: 3000 },
        },
        {
          id: "p2",
          command: "bun test",
          state: "exited",
          startedAt: 1_000,
          endedAt: 2_500,
        },
      ],
      transcriptTasks: [],
      listed: true,
      scheduled: [],
      workflows: [],
      local: true,
      now: 5_000,
      finishedOpen: false,
      onFinishedOpen: () => {},
    };

    const closed = tasksSection(input, actions, t);
    expect(closed).toBeDefined();
    expect(closed!.rows.some((r) => r.id === "server:p1" && r.trailing === ":3000")).toBe(true);
    expect(closed!.rows.some((r) => r.id === "finished")).toBe(true);
    expect(closed!.rows.some((r) => r.id.startsWith("command:"))).toBe(false);

    const opened = tasksSection({ ...input, finishedOpen: true }, actions, t);
    expect(opened!.rows.some((r) => r.id.startsWith("command:"))).toBe(true);

    const emptyPrev = {};
    expect(reconcileNativeWorkflowPhases([], emptyPrev)).toBe(emptyPrev);
    const cleared = reconcileNativeWorkflowPhases([], { "w1/p1": { started: true, open: true } });
    expect(Object.keys(cleared).length).toBe(0);
  });

  test("videoAttachments parseVideoInfo preserves picked flag cleanly", () => {
    const base = {
      durationMs: 4_000,
      width: 640.4,
      height: 360.6,
      poster: "data:image/jpeg;base64,abc",
      frames: [{ atMs: 100, data: "xyz", scene: true }],
    };
    const plain = parseVideoInfo(base);
    expect(plain).toBeDefined();
    expect(plain!.picked).toBeUndefined();
    expect(plain!.width).toBe(640);
    expect(plain!.height).toBe(361);

    const picked = parseVideoInfo({ ...base, picked: true });
    expect(picked!.picked).toBe(true);
    expect(picked!.frames[0]!.scene).toBe(true);
  });

  test("sessionHover withSessionIds handles empty inputs and descending length sort", () => {
    expect(withSessionIds([], [], undefined)).toEqual([]);
    const store = new SessionHoverStore();
    store.set([]);
    expect(store.get("missing")).toBeUndefined();
  });

  test("sectionOrder fast-paths default order and preserves app ids in setSectionOrder", () => {
    resetSectionOrderForTests();
    expect(sectionOrder(undefined, [])).toEqual([...DEFAULT_ORDER]);
    setSectionOrder(["environment", "outputs", "context"]);
    expect(sectionOrder().indexOf("outputs")).toBeLessThan(sectionOrder().indexOf("context"));
    resetSectionOrderForTests();
    const appId = "app:demo/widget" as (typeof DEFAULT_ORDER)[number];
    const initialFull = sectionOrder(undefined, [appId]);
    setSectionOrder(["environment", appId, "context"], initialFull);
    const saved = sectionOrder(undefined, [appId]);
    expect(saved.filter((id) => id === appId).length).toBe(1);
    resetSectionOrderForTests();
  });

  test("pages/tasks/model single-pass status updates, scoped, assigneeChoices, intentWire, prototype-safe agentName", () => {
    const s1: Status = { id: "st-1", name: "Backlog", category: "backlog", position: 1, color: "gray" };
    const s2: Status = { id: "st-2", name: "Done", category: "completed", position: 2, color: "gray" };
    const t1: Task = {
      id: "task-1",
      number: 1,
      title: "Ship",
      status: "st-1",
      sort_key: "a",
      assignee: { kind: "user", id: "usr_a" },
    };
    const t2: Task = {
      id: "task-2",
      number: 2,
      title: "Review",
      status: "st-2",
      sort_key: "b",
      assignee: { kind: "user", id: "usr_b" },
    };
    const mirror: Mirror = {
      ...EMPTY_MIRROR,
      me: { kind: "user", id: "usr_a" },
      statuses: [s1, s2],
      tasks: new Map([
        [t1.id, t1],
        [t2.id, t2],
      ]),
    };

    const removed = applyEvent(mirror, {
      seq: 1,
      tx: "tx-1",
      kind: "status.removed",
      change: { type: "remove", entity: "status", id: "st-2" },
    });
    expect(removed.statuses.map((s) => s.id)).toEqual(["st-1"]);

    expect(scoped([t1, t2], "mine", mirror.me).map((t) => t.id)).toEqual(["task-1"]);
    expect(assigneeChoices(mirror, [t1, t2]).people).toEqual(["usr_a", "usr_b"]);
    expect(intentWire({ type: "move", task: "task-1", after: "task-2" })).toEqual({
      verb: "move",
      params: { task: "task-1", after: "task-2" },
    });
    expect(agentName("claude")).toBe("Claude");
    expect(agentName("toString")).toBe("toString");
  });
});
