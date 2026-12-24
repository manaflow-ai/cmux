import { afterAll, beforeAll, expect, spyOn, test } from "bun:test";
import { JSDOM } from "jsdom";
import { pickedStartMachine } from "./lastNewChatPlace";
import type { AcpmuxSnapshot } from "./model";
import { parseDefaultMachine } from "./peerStateEvents";
import { settleReact } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = new Map(["window", "document"].map((key) => [key, Object.getOwnPropertyDescriptor(scope, key)]));
beforeAll(() => Object.assign(scope, { window: dom.window, document: dom.window.document }));
afterAll(async () => {
  await settleReact();
  for (const [key, descriptor] of saved) {
    if (descriptor) Object.defineProperty(scope, key, descriptor);
    else delete scope[key];
  }
  dom.window.close();
});

type Peer = { name: string; state: string; lastSeen?: number | null; error?: string | null };
async function fixture(origin: string | undefined, supported = true, holdPeers = false) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const requests: string[] = [];
  const snapshots: AcpmuxSnapshot[] = [];
  let peers: Peer[] = [{ name: "studio-mac", state: "connecting", lastSeen: null, error: null }];
  let peersDefaultMachine: unknown = undefined;
  let status: Record<string, unknown>[] = [
    { name: "studio-mac", transport: "ssh", connected: true, state: "connected", lastSeen: 99 },
  ];
  let statusDefaultMachine: unknown = undefined;
  // A held read answers only once released, with what the daemon says then (`hold`, `release`).
  const gates: Record<string, { open: Promise<void>; release: () => void } | undefined> = {};
  const hold = (method: string) => {
    let release = () => {};
    const open = new Promise<void>((resolve) => (release = resolve));
    gates[method] = { open, release };
    return release;
  };
  const release = (method: string) => {
    gates[method]?.release();
    gates[method] = undefined;
  };
  /// Later reads of `method` answer at once; the ones already held stay held.
  const free = (method: string) => {
    gates[method] = undefined;
  };
  if (holdPeers) hold("_acpmux/peers");
  let socket: InstanceType<typeof MockAcpmuxSocket>;
  let onSnapshot: ((snapshot: AcpmuxSnapshot) => void) | undefined;
  const openSocket = () => {
    socket = new MockAcpmuxSocket(() => Promise.resolve());
    const daemon = socket as unknown as { answer(method: string, params: Record<string, unknown>): Promise<unknown> };
    const answer = daemon.answer.bind(daemon);
    daemon.answer = async (method, params) => {
      requests.push(method);
      if (method === "initialize")
        return { protocolVersion: 1, _meta: { acpmux: { origin, features: supported ? ["peerStateEvents"] : [] } } };
      if (method === "_acpmux/status") {
        // The daemon answers with what it knew when the read reached it.
        const said = status;
        const saidDefault = statusDefaultMachine;
        await gates[method]?.open;
        return saidDefault === undefined ? { peers: said } : { peers: said, defaultMachine: saidDefault };
      }
      if (method === "_acpmux/peers") {
        await gates[method]?.open;
        return peersDefaultMachine === undefined ? { peers } : { peers, defaultMachine: peersDefaultMachine };
      }
      return answer(method, params);
    };
    return socket as unknown as WebSocket;
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      snapshots.push(snapshot);
      onSnapshot?.(snapshot);
    },
    undefined,
    openSocket,
  );
  const notify = (value: Record<string, unknown>) =>
    socket.onmessage?.({
      data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/peer_state_changed", params: value }),
    });
  const f = {
    client,
    socket: () => socket,
    waitForState: (state: string | undefined) =>
      new Promise<void>((resolve) => {
        if (snapshots.length > 0 && snapshots.at(-1)!.peerStates?.["studio-mac"] === state) return resolve();
        onSnapshot = (snapshot) => {
          if (snapshot.peerStates?.["studio-mac"] === state) {
            onSnapshot = undefined;
            resolve();
          }
        };
      }),
    requests,
    snapshots,
    notify,
    latest: () => snapshots.at(-1)!,
    peers: (value: Peer[]) => {
      peers = value;
    },
    status: (value: Record<string, unknown>[]) => {
      status = value;
    },
    setPeersDefaultMachine: (value: unknown) => {
      peersDefaultMachine = value;
    },
    setStatusDefaultMachine: (value: unknown) => {
      statusDefaultMachine = value;
    },
    releasePeers: () => release("_acpmux/peers"),
    hold,
    release,
    free,
    peerConnected: () => (client as unknown as { peerConnected: Record<string, boolean> }).peerConnected,
    peerStatus: () => (client as unknown as { peerStatus: Record<string, Record<string, unknown>> }).peerStatus,
    /// What the client holds now, drawn or not.
    peerStates: () => (client as unknown as { peerStates: Record<string, string> }).peerStates,
    /// The client's own `_acpmux/peers` read, awaited (what a lag notice or a reconnect starts).
    readSnapshot: () => (client as unknown as { refreshPeerStates(): Promise<boolean> }).refreshPeerStates(),
    readSnapshotAndEmit: () =>
      (client as unknown as { refreshPeerStatesAndEmit(): Promise<void> }).refreshPeerStatesAndEmit(),
  };
  // The initial snapshot lands after the first frame: settle it, unless the test holds it.
  if (origin === "local" && supported && !holdPeers) await f.waitForState("connecting");
  return f;
}

const note = (state: string, extra: Record<string, unknown> = {}) => ({
  peer: "studio-mac",
  state,
  lastSeen: null,
  error: null,
  at: 1,
  ...extra,
});

test("a local app snapshots after watch, then closed controls receive the daemon's exact states", async () => {
  const f = await fixture("local");
  try {
    expect(f.requests.indexOf("_acpmux/peers")).toBeGreaterThan(f.requests.indexOf("_acpmux/watch"));
    expect(f.latest().peerStates?.["studio-mac"]).toBe("connecting");
    for (const state of ["degraded", "connected", "reconnecting", "offline"]) {
      f.notify(note(state));
      expect(f.latest().peerStates?.["studio-mac"]).toBe(state);
      expect(f.latest().peerConnected?.["studio-mac"]).toBe(state === "connected");
    }
    f.notify(note("offline", { error: "removed" }));
    expect(f.latest().peerStates?.["studio-mac"]).toBe("offline");
  } finally {
    f.client.close();
  }
});

test("identical lag replay is idempotent and the next state still reaches the client", async () => {
  const f = await fixture("local");
  try {
    const offline = note("offline", { lastSeen: 10, error: "lost" });
    f.notify(offline);
    expect(f.latest().peerStates?.["studio-mac"]).toBe("offline");
    const emitted = f.snapshots.length;
    f.notify({ ...offline, at: 2 });
    expect(f.snapshots).toHaveLength(emitted);
    f.notify(note("connected"));
    expect(f.latest().peerStates?.["studio-mac"]).toBe("connected");
  } finally {
    f.client.close();
  }
});

test("a status read in flight cannot erase a newer live state and never polls the event snapshot", async () => {
  const f = await fixture("local");
  try {
    const refreshed = f.client.refreshPeers();
    f.notify(note("offline", { error: "removed" }));
    await refreshed;
    expect(f.latest().peerStates?.["studio-mac"]).toBe("offline");
    await f.client.refreshPeers();
    expect(f.requests.filter((method) => method === "_acpmux/peers")).toHaveLength(1);
  } finally {
    f.client.close();
  }
});

test("a lag notice reads the peer snapshot again, so a dropped disconnect is not lost", async () => {
  const f = await fixture("local");
  try {
    f.notify(note("connected"));
    expect(f.latest().peerStates?.["studio-mac"]).toBe("connected");
    // The daemon dropped the offline notice and said so with `_acpmux/lagged`.
    f.peers([{ name: "studio-mac", state: "offline", lastSeen: 5, error: "lost" }]);
    const offline = f.waitForState("offline");
    f.socket().onmessage?.({
      data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/lagged", params: { dropped: 3 } }),
    });
    await offline;
    expect(f.latest().peerConnected?.["studio-mac"]).toBe(false);
    expect(f.requests.filter((method) => method === "_acpmux/peers")).toHaveLength(2);
  } finally {
    f.client.close();
  }
});

test("a list_changed lag reads nothing again: the pager already laid the notices over the list", async () => {
  const f = await fixture("local");
  try {
    const before = f.requests.length;
    // acpmux sends this after a list reply a `session_changed` notice overtook; nothing was dropped.
    for (let i = 0; i < 3; i++)
      f.socket().onmessage?.({
        data: JSON.stringify({
          jsonrpc: "2.0",
          method: "_acpmux/lagged",
          params: { watch: true, dropped: 0, reason: "list_changed" },
        }),
      });
    // A read of our own, answered after any read the lags started.
    await f.readSnapshot();
    expect(f.requests.slice(before)).toEqual(["_acpmux/peers"]);
  } finally {
    f.client.close();
  }
});

test("a watch lag that dropped notices still reads the list and the peer snapshot again", async () => {
  const f = await fixture("local");
  try {
    const before = f.requests.length;
    f.socket().onmessage?.({
      data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/lagged", params: { watch: true, dropped: 2 } }),
    });
    await f.readSnapshot();
    const after = f.requests.slice(before);
    expect(after).toContain("_acpmux/watch");
    expect(after.filter((method) => method === "_acpmux/peers")).toHaveLength(2);
  } finally {
    f.client.close();
  }
});

test("a restarting peer in the snapshot stays restarting, so the picker never offers it as ready", async () => {
  const { environmentReady, knownMachines } = await import("./environments");
  const f = await fixture("local");
  try {
    f.notify(note("connected"));
    f.peers([{ name: "studio-mac", state: "restarting", lastSeen: 5, error: null }]);
    const restarting = f.waitForState("restarting");
    f.socket().onmessage?.({
      data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/lagged", params: { dropped: 1 } }),
    });
    await restarting;
    const latest = f.latest();
    expect(latest.peerConnected?.["studio-mac"]).toBe(false);
    const peers = {
      kinds: { "studio-mac": "ssh" as const },
      connected: latest.peerConnected,
      states: latest.peerStates,
    };
    const [machine] = knownMachines(["studio-mac"], [], peers.kinds, [], peers.connected, peers.states);
    expect(machine).toMatchObject({ state: "restarting", connected: false });
    expect(environmentReady(machine!)).toBe(false);
  } finally {
    f.client.close();
  }
});

test("a peer the status lists but the snapshot omits is not offered as ready", async () => {
  const { environmentReady, knownMachines } = await import("./environments");
  const f = await fixture("local");
  try {
    f.notify(note("offline", { lastSeen: 42, error: "lost" }));
    // Removed between the `_acpmux/status` read and the `_acpmux/peers` read (or an invalid row).
    f.peers([]);
    const omitted = f.waitForState(undefined);
    f.socket().onmessage?.({
      data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/lagged", params: { dropped: 1 } }),
    });
    await omitted;
    const latest = f.latest();
    expect(latest.peerConnected?.["studio-mac"]).toBe(false);
    const peers = {
      kinds: { "studio-mac": "ssh" as const },
      connected: latest.peerConnected,
      states: latest.peerStates,
    };
    const [machine] = knownMachines(["studio-mac"], [], peers.kinds, [], peers.connected, peers.states);
    expect(environmentReady(machine!)).toBe(false);
    // The offline banner (chatUnavailable) still reads what the status read last said of it.
    const status = (f.client as unknown as { peerStatus: Record<string, unknown> }).peerStatus["studio-mac"];
    expect(status).toMatchObject({ connected: false, lastSeen: 42, error: "lost" });
    expect(status).not.toHaveProperty("state");
  } finally {
    f.client.close();
  }
});

test("the first frame does not wait on the peer snapshot", async () => {
  // A held `_acpmux/peers` would hold `connect` if the snapshot sat on the first frame's path,
  // after the one round trip #27755 keeps it to.
  const f = await fixture("local", true, true);
  try {
    expect(f.requests).toContain("_acpmux/peers");
    expect(f.latest().peerStates?.["studio-mac"]).toBe("connected");
    const snapshot = f.waitForState("connecting");
    f.releasePeers();
    await snapshot;
  } finally {
    f.client.close();
  }
});

test("a later status read replaces a restarting state no note has updated since", async () => {
  // A failed restart goes restarting -> reconnecting, both `reconnecting` on the wire, so the daemon
  // sends no note; the next `_acpmux/status` read is what says so.
  const f = await fixture("local");
  try {
    f.peers([{ name: "studio-mac", state: "restarting", lastSeen: 5, error: null }]);
    const restarting = f.waitForState("restarting");
    f.socket().onmessage?.({
      data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/lagged", params: { dropped: 1 } }),
    });
    await restarting;
    f.status([
      { name: "studio-mac", transport: "ssh", connected: false, state: "reconnecting", lastSeen: 5, attempts: 1 },
    ]);
    await f.client.refreshPeers();
    expect(f.latest().peerStates?.["studio-mac"]).toBe("reconnecting");
    expect(f.latest().peerConnected?.["studio-mac"]).toBe(false);
  } finally {
    f.client.close();
  }
});

test("an older snapshot that lands after a newer status read never brings back its state", async () => {
  const f = await fixture("local");
  try {
    f.peers([{ name: "studio-mac", state: "restarting", lastSeen: 5, error: null }]);
    f.hold("_acpmux/peers");
    const snapshot = f.readSnapshot();
    // Started after the snapshot and answered first: the restart failed meanwhile.
    f.status([{ name: "studio-mac", transport: "ssh", connected: false, state: "reconnecting", lastSeen: 5 }]);
    await f.client.refreshPeers();
    f.release("_acpmux/peers");
    await snapshot;
    expect(f.peerStates()["studio-mac"]).toBe("reconnecting");
  } finally {
    f.client.close();
  }
});

test("an older status read that lands after a newer snapshot never erases it", async () => {
  const f = await fixture("local");
  try {
    f.hold("_acpmux/status");
    const status = f.client.refreshPeers();
    // Started after the status read and answered first.
    f.peers([{ name: "studio-mac", state: "restarting", lastSeen: 5, error: null }]);
    await f.readSnapshot();
    f.status([{ name: "studio-mac", transport: "ssh", connected: false, state: "reconnecting", lastSeen: 5 }]);
    f.release("_acpmux/status");
    await status;
    expect(f.peerStates()["studio-mac"]).toBe("restarting");
  } finally {
    f.client.close();
  }
});

test("an older status read that lands after a newer one never overwrites it", async () => {
  const f = await fixture("local");
  try {
    f.status([{ name: "studio-mac", transport: "ssh", connected: false, state: "offline", lastSeen: 1 }]);
    const resume = f.hold("_acpmux/status");
    const older = f.client.refreshPeers();
    f.free("_acpmux/status");
    // Asked later, answered first: the machine came back.
    f.status([{ name: "studio-mac", transport: "ssh", connected: true, state: "connected", lastSeen: 50 }]);
    await f.client.refreshPeers();
    resume();
    await older;
    expect(f.peerStates()["studio-mac"]).toBe("connected");
    expect(f.peerConnected()["studio-mac"]).toBe(true);
    expect(f.peerStatus()["studio-mac"]).toMatchObject({ connected: true, state: "connected", lastSeen: 50 });
  } finally {
    f.client.close();
  }
});

for (const [origin, supported] of [
  ["peer", true],
  ["remote", true],
  [undefined, true],
  ["local", false],
] as const)
  test(`origin=${origin}, feature=${supported} retains its status snapshot without a peer-event subscription`, async () => {
    const f = await fixture(origin, supported);
    try {
      f.notify(note("offline"));
      expect(f.latest().peerStates?.["studio-mac"]).toBe("connected");
      expect(f.requests).not.toContain("_acpmux/peers");
    } finally {
      f.client.close();
    }
  });

test("reconnect reads a fresh snapshot and ignores late notifications from the old socket", async () => {
  const f = await fixture("local");
  let reconnect: (() => void) | undefined;
  const timer = spyOn(dom.window, "setTimeout").mockImplementation((run) => {
    if (typeof run === "function") reconnect = () => run();
    return 1;
  });
  try {
    const old = f.socket();
    f.notify(note("offline", { error: "removed" }));
    f.peers([{ name: "studio-mac", state: "connected", lastSeen: null, error: null }]);
    old.onclose?.();
    const connected = f.waitForState("connected");
    expect(reconnect).toBeDefined();
    reconnect!();
    await connected;
    expect(f.requests.filter((method) => method === "_acpmux/peers")).toHaveLength(2);
    const emitted = f.snapshots.length;
    old.onmessage?.({
      data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/peer_state_changed", params: note("offline") }),
    });
    expect(f.latest().peerStates?.["studio-mac"]).toBe("connected");
    expect(f.snapshots).toHaveLength(emitted);
  } finally {
    timer.mockRestore();
    f.client.close();
  }
});

test("parseDefaultMachine normalizes string, omitted, null, blank, and reserved values", () => {
  expect(parseDefaultMachine({ peers: [], defaultMachine: "build-box" })).toBe("build-box");
  expect(parseDefaultMachine({ peers: [], defaultMachine: "  build-box  " })).toBe("build-box");
  expect(parseDefaultMachine({ peers: [] })).toBeNull();
  expect(parseDefaultMachine({ peers: [], defaultMachine: null })).toBeNull();
  expect(parseDefaultMachine({ peers: [], defaultMachine: "" })).toBeNull();
  expect(parseDefaultMachine({ peers: [], defaultMachine: "   " })).toBeNull();
  expect(parseDefaultMachine({ peers: [], defaultMachine: 42 })).toBeNull();
  expect(parseDefaultMachine({ peers: [], defaultMachine: "local" })).toBe("local");
  expect(parseDefaultMachine({ peers: [], defaultMachine: "auto" })).toBe("auto");
  expect(parseDefaultMachine({ peers: [], defaultMachine: "auto-build" })).toBe("auto-build");
});

test("defaultMachine from _acpmux/peers lands on snapshot, clears when omitted/null, and ignores stale status", async () => {
  const f = await fixture("local");
  try {
    // Initially omitted on _acpmux/peers -> null on snapshot.
    expect(f.latest().defaultMachine).toBeNull();

    // Peer name from _acpmux/peers propagates directly to snapshot.defaultMachine without status carrying it.
    f.peers([{ name: "studio-mac", state: "connected", lastSeen: null, error: null }]);
    f.setPeersDefaultMachine("studio-mac");
    await f.readSnapshotAndEmit();
    expect(f.latest().defaultMachine).toBe("studio-mac");
    expect(
      pickedStartMachine(undefined, "local", f.latest().peers, f.latest().peerConnected, f.latest().defaultMachine),
    ).toBe("studio-mac");

    // A stale _acpmux/status started earlier must not clobber a newer _acpmux/peers defaultMachine.
    f.setStatusDefaultMachine("old-box");
    const resumeStatus = f.hold("_acpmux/status");
    const staleStatus = f.client.refreshPeers();
    f.setPeersDefaultMachine("studio-mac");
    await f.readSnapshotAndEmit();
    resumeStatus();
    await staleStatus;
    expect(f.latest().defaultMachine).toBe("studio-mac");

    // Reserved keywords parse onto snapshot.defaultMachine, and pickedStartMachine ignores them.
    for (const reserved of ["local", "auto", "auto-build"]) {
      f.setPeersDefaultMachine(reserved);
      await f.readSnapshotAndEmit();
      expect(f.latest().defaultMachine).toBe(reserved);
      expect(
        pickedStartMachine(undefined, "local", f.latest().peers, f.latest().peerConnected, f.latest().defaultMachine),
      ).toBeUndefined();
    }

    // Explicit null or omitted in _acpmux/peers clears snapshot.defaultMachine back to null.
    f.setPeersDefaultMachine(null);
    await f.readSnapshotAndEmit();
    expect(f.latest().defaultMachine).toBeNull();

    f.setPeersDefaultMachine("studio-mac");
    await f.readSnapshotAndEmit();
    expect(f.latest().defaultMachine).toBe("studio-mac");

    f.setPeersDefaultMachine(undefined);
    await f.readSnapshotAndEmit();
    expect(f.latest().defaultMachine).toBeNull();
  } finally {
    f.client.close();
  }
});

test("reconnect resets defaultMachine before the new snapshot lands and stays null if omitted", async () => {
  const f = await fixture("local");
  let reconnect: (() => void) | undefined;
  const timer = spyOn(dom.window, "setTimeout").mockImplementation((run) => {
    if (typeof run === "function") reconnect = () => run();
    return 1;
  });
  try {
    f.setPeersDefaultMachine("studio-mac");
    f.setStatusDefaultMachine("studio-mac");
    await f.readSnapshotAndEmit();
    expect(f.latest().defaultMachine).toBe("studio-mac");

    // On reconnect, the new daemon omits defaultMachine and its reads are held initially.
    const old = f.socket();
    f.setPeersDefaultMachine(undefined);
    f.setStatusDefaultMachine(undefined);
    const resumeStatus = f.hold("_acpmux/status");
    const resumePeers = f.hold("_acpmux/peers");
    old.onclose?.();
    expect(reconnect).toBeDefined();
    reconnect!();
    // Immediately after reconnect starts, the old connection's defaultMachine is already cleared.
    expect((f.client as unknown as { defaultMachine: string | null }).defaultMachine).toBeNull();

    f.peers([{ name: "studio-mac", state: "connected", lastSeen: null, error: null }]);
    resumeStatus();
    resumePeers();
    await f.waitForState("connected");
    expect(f.latest().defaultMachine).toBeNull();
  } finally {
    timer.mockRestore();
    f.client.close();
  }
});
