// cmux#66587: a Cloud chat's reply offered no Fork, only Try another approach ("it says this because i
// think we're not able to fork sessions"). A Cloud or SSH chat's page talks to the app's wire, which
// serves no `acp.session.fork`; its machine forks it instead and the fork opens beside the chat.
import { afterEach, expect, test } from "bun:test";
import {
  canFork,
  canForkTurn,
  forkRefusal,
  forksOnMachine,
  resetKnownForksAnyTurnForTests,
} from "../src/agent-session/acpmux/conversation/messageMenu";
import { forkOnMachine } from "../src/agent-session/acpmux/pane/forkOnMachine";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

const finished = [{ kind: "turnSummary", seq: 4 }];
const snapshot = (over: Partial<AcpmuxSnapshot>): AcpmuxSnapshot =>
  ({ connection: "connected", isWorking: false, rows: finished, ...over }) as unknown as AcpmuxSnapshot;

afterEach(() => resetKnownForksAnyTurnForTests());

test("a Cloud chat whose machine opens side chats offers Fork under its replies", () => {
  const cloud = snapshot({ sideChatOnMachine: true, summary: { sessionId: "s", family: "claude" } as never });
  expect(forksOnMachine(cloud)).toBe(true);
  expect(canForkTurn(cloud)).toBe(true);
  expect(canFork(cloud)).toBe(true);
  expect(forkRefusal(cloud)).toBeUndefined();
  // Nothing to fork yet still says so; a dropped link still refuses.
  expect(forkRefusal(snapshot({ sideChatOnMachine: true, rows: [] }))).toBe("nothingYet");
  expect(canForkTurn(snapshot({ sideChatOnMachine: true, connection: "disconnected" }))).toBe(false);
  expect(canForkTurn(snapshot({ sideChatOnMachine: true, connection: "connecting (1)" }))).toBe(false);
});

test("a chat whose own acpmux forks keeps its own fork; one with neither offers none", () => {
  expect(forksOnMachine(snapshot({ canFork: true, sideChatOnMachine: true }))).toBe(false);
  expect(canForkTurn(snapshot({ canFork: true }))).toBe(true);
  // A machine whose cmux predates side chats there forks nowhere, as before.
  expect(forksOnMachine(snapshot({}))).toBe(false);
  expect(canForkTurn(snapshot({}))).toBe(false);
  expect(forkRefusal(snapshot({}))).toBe("unavailable");
});

test("Fork on such a chat forks on its machine through the turn and opens the fork beside it", async () => {
  const calls: unknown[] = [];
  const failed: string[] = [];
  const deps = {
    fork: async (boundary: number | "live") => {
      calls.push(["fork", boundary]);
      return { sessionId: "fork-1" };
    },
    open: async (sessionId: string) => void calls.push(["open", sessionId]),
    takeBack: (sessionId: string) => void calls.push(["takeBack", sessionId]),
    failed: () => void failed.push("failed"),
  };
  expect(await forkOnMachine(4, deps)).toBe("fork-1");
  expect(await forkOnMachine("live", deps)).toBe("fork-1");
  expect(calls).toEqual([
    ["fork", 4],
    ["open", "fork-1"],
    ["fork", "live"],
    ["open", "fork-1"],
  ]);
  expect(failed).toEqual([]);
});

test("a refused or empty fork on the machine opens nothing and says the fork failed", async () => {
  const opened: string[] = [];
  const failed: string[] = [];
  const base = {
    open: async (id: string) => void opened.push(id),
    takeBack: () => undefined,
    failed: () => void failed.push("failed"),
  };
  expect(await forkOnMachine(4, { ...base, fork: async () => undefined })).toBeUndefined();
  expect(
    await forkOnMachine(4, {
      ...base,
      fork: async () => {
        throw new Error("agent_session.refused");
      },
    }),
  ).toBeUndefined();
  // Not a turn: asks nothing.
  let asked = false;
  const ask = async () => {
    asked = true;
    return { sessionId: "x" };
  };
  expect(await forkOnMachine(Number.NaN, { ...base, fork: ask })).toBeUndefined();
  expect(await forkOnMachine(0, { ...base, fork: ask })).toBeUndefined();
  expect(asked).toBe(false);
  expect(opened).toEqual([]);
  expect(failed).toEqual(["failed", "failed", "failed", "failed"]);
});

test("a fork the app could not open beside the chat is taken back, and the fork reads failed", async () => {
  const takenBack: string[] = [];
  const failed: string[] = [];
  const answer = await forkOnMachine(4, {
    fork: async () => ({ sessionId: "fork-2" }),
    open: async () => {
      throw new Error("no split");
    },
    takeBack: (id) => void takenBack.push(id),
    failed: () => void failed.push("failed"),
  });
  expect(answer).toBeUndefined();
  expect(takenBack).toEqual(["fork-2"]);
  expect(failed).toEqual(["failed"]);
});
