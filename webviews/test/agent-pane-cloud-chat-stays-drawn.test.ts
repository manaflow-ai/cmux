// l10n-allow-file: test fixtures, not shipped UI.
// cmux#66204: a Cloud chat flickered and went blank (its whole history gone, the composer still
// shown) when its machine paused and came back. Its link drops with the pause; the page connects
// again, and a VM that has just resumed can answer before it lists the chat again. The open took
// a tab-bound chat the machine does not list (`sessionMustExist`, cmux#54011) as missing and
// cleared every row it drew, then drew nothing until the chat was listed. A drawn chat keeps
// its rows through a pause, a reconnect and a late list; live records append to them.
import { beforeEach, expect, test } from "bun:test";
import { AcpmuxDirectClient, type CarriedChat } from "../src/agent-session/acpmux/direct";
import { resetKeptTailsForTests } from "../src/agent-session/acpmux/tailCache";

beforeEach(() => resetKeptTailsForTests());

const CHAT = "0190a000-0000-7000-8000-0000000000d7";
const START = Date.UTC(2026, 10, 11, 23, 0, 0);
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

const user = (seq: number, text: string) => ({
  sessionId: CHAT,
  seq,
  at: START + seq * 1000,
  dir: "mux",
  kind: "user_message",
  msg: { text },
});
const chunk = (seq: number, text: string, messageId: string, segment?: string) => ({
  sessionId: CHAT,
  seq,
  at: START + seq * 1000,
  dir: "in",
  kind: "agent_message_chunk",
  msg: {
    method: "session/update",
    params: {
      sessionId: CHAT,
      update: { sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text } },
      ...(segment ? { _meta: { acpmux: { segment } } } : {}),
    },
  },
});

/// A daemon holding one session (`createdAt` names which), whose log is `history`. Records what
/// each attach asked and how each socket can be dropped.
function fakeDaemon(history: Record<string, any>[], createdAt: number) {
  // `attachFrom`: the first seq an attach with no cursor answers (a page that starts mid-chat); the
  // records before it come with an older page (`_acpmux/events` `beforeSeq`).
  const state = {
    history,
    createdAt,
    attachFrom: 0,
    listed: true,
    origin: "local" as string,
    attaches: [] as Record<string, unknown>[],
    sockets: [] as any[],
  };
  const session = () => ({
    sessionId: CHAT,
    cwd: "/home/dev/x",
    title: "x",
    harness: "claude",
    family: "claude",
    status: "ready",
    turnCount: 1,
    updatedAt: START,
    createdAt: state.createdAt,
  });
  const lastSeq = () => Number(state.history.at(-1)?.seq ?? 0);
  const answer = (method: string, params: any) => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: state.origin, extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: state.listed ? [session()] : [] };
      case "_acpmux/attach": {
        state.attaches.push(params ?? {});
        const after = Math.max(Number(params?.afterSeq ?? 0), state.attachFrom - 1);
        return {
          session: session(),
          lastSeq: lastSeq(),
          events: state.history.filter((event) => event.seq > after),
          // Older records left than the page holds.
          hasMore: state.history.some((event) => event.seq <= after && event.seq < state.attachFrom),
        };
      }
      case "_acpmux/events": {
        if (typeof params?.beforeSeq === "number") {
          if (params.promptIndex) return { events: [], hasMore: false, lastSeq: lastSeq() };
          return { events: state.history.filter((event) => event.seq < params.beforeSeq), hasMore: false };
        }
        const after = Number(params?.afterSeq ?? 0);
        return { events: state.history.filter((event) => event.seq > after), hasMore: false, lastSeq: lastSeq() };
      }
      default:
        return null;
    }
  };
  const open = () => {
    const socket: any = {
      readyState: 1,
      send(raw: string) {
        const message = JSON.parse(raw);
        if (message.id !== undefined)
          queueMicrotask(() =>
            socket.onmessage?.({
              data: JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params) }),
            }),
          );
      },
      close() {},
    };
    state.sockets.push(socket);
    queueMicrotask(() => socket.onopen?.());
    return socket as WebSocket;
  };
  const drop = () => {
    const socket = state.sockets.at(-1);
    socket.readyState = 3;
    socket.onclose?.({ code: 4000, reason: "", wasClean: false });
  };
  /// A record streamed live to the connected page.
  const push = (event: Record<string, any>) => {
    state.history.push(event);
    state.sockets
      .at(-1)
      ?.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }) });
  };
  return { state, open, drop, push };
}

/// Connects as App.tsx does: a lost client's chat goes to the client connected next.
async function page(daemon: ReturnType<typeof fakeDaemon>) {
  let rows: any[] = [];
  const drawn: number[] = [];
  let carried: CarriedChat | undefined;
  let client: AcpmuxDirectClient | undefined;
  let lost: Promise<void> = Promise.resolve();
  const host = {
    protocolVersion: 1,
    transport: "acpmux-websocket",
    endpoint: "ws://127.0.0.1:1/",
    token: "t",
    sessionId: CHAT,
  } as const;
  const connect = async () => {
    client = await AcpmuxDirectClient.connect(
      host,
      (snapshot: any) => {
        rows = snapshot.rows ?? rows;
        drawn.push(rows.length);
      },
      () => {
        carried = client?.takeCarried() ?? carried;
        lost = connect();
      },
      daemon.open,
      undefined,
      undefined,
      carried,
    );
    carried = undefined;
    await tick();
  };
  await connect();
  return {
    rows: () => rows,
    drawn,
    older: async () => {
      await client!.loadOlder();
      await tick();
    },
    text: () => rows.filter((row) => row.kind === "user" || row.kind === "assistant").map((row) => row.text),
    reconnected: async () => {
      await lost;
      await tick();
    },
  };
}

const drawnChat = () => [user(1, "first prompt"), chunk(2, "first reply", "m1", "t1.1"), user(3, "second prompt")];

for (const origin of ["local", "remote"])
  test(`a ${origin} chat that is not listed yet after its link comes back keeps every drawn row`, async () => {
    const daemon = fakeDaemon(drawnChat(), 1000);
    daemon.state.origin = origin;
    const pane = await page(daemon);
    expect(pane.text()).toEqual(["first prompt", "first reply", "second prompt"]);
    const before = pane.drawn.length;
    // The machine pauses (the link drops) and resumes, answering before it lists the chat again.
    daemon.state.listed = false;
    daemon.drop();
    await pane.reconnected();
    expect(pane.text()).toEqual(["first prompt", "first reply", "second prompt"]);
    // No frame in between drew the chat empty.
    expect(pane.drawn.slice(before).filter((count) => count === 0)).toEqual([]);
  });

test("a drawn chat keeps its rows when the page's kept tail is gone too", async () => {
  const daemon = fakeDaemon(drawnChat(), 1000);
  const pane = await page(daemon);
  const before = pane.drawn.length;
  daemon.state.listed = false;
  daemon.drop();
  // The page's kept tails were evicted (20 chats) while it was away: only the carried rows remain.
  resetKeptTailsForTests();
  await pane.reconnected();
  expect(pane.text()).toEqual(["first prompt", "first reply", "second prompt"]);
  expect(pane.drawn.slice(before).filter((count) => count === 0)).toEqual([]);
});
