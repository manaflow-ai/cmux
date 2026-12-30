// l10n-allow-file: test fixtures, not shipped UI.
// Leo, 2026-11-21: "workspace switch, opening a recent workspace, chat switch and restart reach a
// settled page (zero layout shift after first paint, streaming included) within 2x of a derived
// bound." The turn checkpoints and the process registry each stored the new chat's empty state in
// an effect on a chat switch, though the render already read it, so each rendered the whole pane a
// second time before the switch's first frame (bench/settled-page.bench.ts, chat_switch).
import { afterAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { ProcessSource } from "../src/agent-session/acpmux/session-info/processes";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { useProcessRegistry } = await import("../src/agent-session/acpmux/session-info/processes");
const { useTurnCheckpoints } = await import("../src/agent-session/acpmux/changes/useTurnCheckpoints");
const { useSessionInfo } = await import("../src/agent-session/acpmux/session-info/useSessionInfo");
const { useOpenedState } = await import("../src/agent-session/acpmux/transcript/openFade");
const { useSessionScopedState } = await import("../src/agent-session/acpmux/useSessionScopedState");
const { setHeaderState } = await import("../src/agent-session/acpmux/header/headerState");
const { resetSessionInfoState } = await import("../src/agent-session/acpmux/session-info/sessionInfoState");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("a chat switch renders the process registry once", async () => {
  const replies: ((reply: unknown) => void)[] = [];
  const source: ProcessSource = {
    listProcesses: () => new Promise((resolve) => replies.push(resolve)),
    watchProcesses: () => () => {},
  };
  let renders = 0;
  let count = -1;
  function View({ sessionId }: { sessionId: string }) {
    renders += 1;
    count = useProcessRegistry(source, sessionId, true).processes.length;
    return null;
  }
  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<View sessionId="chat-a" />));
    await act(async () =>
      replies.shift()!({
        processes: [{ id: "chat-a/1", sessionId: "chat-a", command: "sleep", state: "running", startedAt: 1 }],
      }),
    );
    expect(count).toBe(1);
    const before = renders;
    await act(async () => root.render(<View sessionId="chat-b" />));
    // The switch's own render; chat B's listing has not answered.
    expect(renders - before).toBe(1);
    expect(count).toBe(0);
  } finally {
    await act(async () => root.unmount());
  }
});

test("a chat switch renders the turn checkpoints once, and a visit back reads its turns again", async () => {
  const reads: string[] = [];
  const read = async ({ rowId }: { rowId: string }) => {
    reads.push(rowId);
    return new Promise<unknown>(() => {});
  };
  let renders = 0;
  let checkpoints: ReturnType<typeof useTurnCheckpoints> | undefined;
  function View({ sessionId }: { sessionId: string }) {
    renders += 1;
    checkpoints = useTurnCheckpoints(read, sessionId);
    return null;
  }
  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<View sessionId="switch-a" />));
    await act(async () => checkpoints!.request("turn-1"));
    expect(checkpoints!.get("turn-1")).toEqual({ state: "loading" });
    const before = renders;
    await act(async () => root.render(<View sessionId="switch-b" />));
    expect(renders - before).toBe(1);
    expect(checkpoints!.get("turn-1")).toBeUndefined();
    // Back on chat A, the read left unanswered is not drawn as loading: the turn is asked again.
    await act(async () => root.render(<View sessionId="switch-a" />));
    expect(checkpoints!.get("turn-1")).toBeUndefined();
    await act(async () => checkpoints!.request("turn-1"));
    expect(reads).toEqual(["turn-1", "turn-1"]);
    expect(checkpoints!.get("turn-1")).toEqual({ state: "loading" });
  } finally {
    await act(async () => root.unmount());
  }
});

test("a chat switch renders useSessionInfo once when unasked and unsuppressed", async () => {
  resetSessionInfoState();
  setHeaderState({ inspector: true });
  let renders = 0;
  function View({ sessionId }: { sessionId: string }) {
    renders += 1;
    useSessionInfo({
      snapshot: { sessionId, rows: [], queue: [], catalog: [], sessions: [] } as never,
      shell: null,
    });
    return null;
  }
  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<View sessionId="si-chat-a" />));
    const before = renders;
    await act(async () => root.render(<View sessionId="si-chat-b" />));
    expect(renders - before).toBe(1);
    const beforeBack = renders;
    await act(async () => root.render(<View sessionId="si-chat-a" />));
    expect(renders - beforeBack).toBe(1);
  } finally {
    await act(async () => root.unmount());
    resetSessionInfoState();
  }
});

test("useSessionInfo clears asked state immediately on switch and stays unasked on return", async () => {
  resetSessionInfoState();
  setHeaderState({ inspector: true });
  const observed: { sessionId: string; shown: boolean | undefined; asked: boolean | undefined }[] = [];
  let toggle: (() => void) | undefined;
  function View({ sessionId }: { sessionId: string }) {
    const info = useSessionInfo({
      snapshot: { sessionId, rows: [], queue: [], catalog: [], sessions: [] } as never,
      shell: null,
    });
    toggle = info.toggle;
    const panelProps =
      info.panel && typeof info.panel === "object" && "props" in info.panel
        ? (info.panel.props as { asked?: boolean })
        : undefined;
    observed.push({ sessionId, shown: info.shown, asked: panelProps?.asked });
    return null;
  }
  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<View sessionId="si-open-a" />));
    await act(async () => toggle?.());
    expect(observed.at(-1)).toEqual({ sessionId: "si-open-a", shown: true, asked: true });
    observed.length = 0;
    await act(async () => root.render(<View sessionId="si-open-b" />));
    // First render of chat B already sees unasked/closed state (no 1-frame flash).
    expect(observed[0]).toEqual({ sessionId: "si-open-b", shown: false, asked: false });
    observed.length = 0;
    await act(async () => root.render(<View sessionId="si-open-a" />));
    // Returning to chat A starts unasked (asked=false) so saved open state never pops over a switched chat.
    expect(observed[0]?.sessionId).toBe("si-open-a");
    expect(observed[0]?.asked).toBe(false);
  } finally {
    await act(async () => root.unmount());
    setHeaderState({ inspector: false });
    resetSessionInfoState();
  }
});

test("useOpenedState computes the new chat fade state on pass 1 with zero render-phase retries", async () => {
  let renders = 0;
  const seen: { sessionId: string; open: number; cold: boolean }[] = [];
  let clearCold: ((open: number) => void) | undefined;
  function View({ sessionId }: { sessionId: string }) {
    renders += 1;
    const { opened, coldOpenShown } = useOpenedState({
      shownSessionId: sessionId,
      drewKeptTail: false,
      chatRead: false,
      freshView: false,
      rows: [],
      forkSwitching: false,
    });
    clearCold = coldOpenShown;
    seen.push({ sessionId, open: opened.open, cold: opened.cold });
    return null;
  }
  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<View sessionId="open-a" />));
    expect(seen.at(-1)).toEqual({ sessionId: "open-a", open: 0, cold: false });
    const before = renders;
    seen.length = 0;
    await act(async () => root.render(<View sessionId="open-b" />));
    expect(renders - before).toBe(1);
    expect(seen).toEqual([{ sessionId: "open-b", open: 1, cold: true }]);
    await act(async () => clearCold?.(1));
    expect(seen.at(-1)).toEqual({ sessionId: "open-b", open: 1, cold: false });
    const beforeReturn = renders;
    seen.length = 0;
    await act(async () => root.render(<View sessionId="open-a" />));
    expect(renders - beforeReturn).toBe(1);
    expect(seen).toEqual([{ sessionId: "open-a", open: 2, cold: true }]);
  } finally {
    await act(async () => root.unmount());
  }
});

test("useSessionScopedState renders once on idle switch, resets on frame 1 when active, and stays reset on return", async () => {
  let renders = 0;
  const seen: { sessionId: string; value: boolean }[] = [];
  const setters = new Set<unknown>();
  let setFlag: ((next: boolean | ((prev: boolean) => boolean)) => void) | undefined;
  function View({ sessionId }: { sessionId: string }) {
    renders += 1;
    const [value, setValue] = useSessionScopedState(sessionId, false);
    setters.add(setValue);
    setFlag = setValue;
    seen.push({ sessionId, value });
    return null;
  }
  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<View sessionId="scoped-a" />));
    const beforeIdle = renders;
    await act(async () => root.render(<View sessionId="scoped-b" />));
    expect(renders - beforeIdle).toBe(1);
    expect(seen.at(-1)).toEqual({ sessionId: "scoped-b", value: false });

    // Activate on chat B via functional updater.
    await act(async () => setFlag?.((prev) => !prev));
    expect(seen.at(-1)).toEqual({ sessionId: "scoped-b", value: true });

    // Switching to chat C immediately reads false on the very first render (no 1-frame stale bleed).
    seen.length = 0;
    await act(async () => root.render(<View sessionId="scoped-c" />));
    expect(seen[0]).toEqual({ sessionId: "scoped-c", value: false });

    // Returning to chat B starts cleanly at false (stale entry cleared on commit), in 1 render.
    const beforeReturn = renders;
    seen.length = 0;
    await act(async () => root.render(<View sessionId="scoped-b" />));
    expect(renders - beforeReturn).toBe(1);
    expect(seen).toEqual([{ sessionId: "scoped-b", value: false }]);
    // Setter identity is stable across all renders and switches.
    expect(setters.size).toBe(1);
  } finally {
    await act(async () => root.unmount());
  }
});
