import { createRoot, type Root } from "react-dom/client";
import type { MachineInfo, ThreadInfo } from "@cloud-ts/protocol";
import { CloudClient } from "@cloud-ts/client";
import { get, token } from "./api/http.ts";
import { App } from "./app.tsx";
import { setStore, Store } from "./store.ts";

// First paint does not wait for anything: the store starts from this browser's copy of the
// lists, the shell renders, and the socket and the list requests fill in behind it.

type Kept = { store?: Store; root?: Root };
const kept = ((window as unknown as { __cloudTs?: Kept }).__cloudTs ??= {});

if (!kept.store) {
  const t = token();
  if (new URLSearchParams(location.search).has("token")) history.replaceState(null, "", location.pathname);
  const client = new CloudClient({ baseUrl: location.origin, token: t ?? undefined });
  const live = client.live((m) => s.receive(m), (state) => {
    if (state === "closed") s.disconnected();
  });
  const s: Store = new Store(
    {
      get connected() { return live.connected; },
      send: (m) => live.send(m),
      createThread: (req) => client.createThread(req),
      lists: async () => {
        const [threads, machines] = await Promise.all([get<{ threads: ThreadInfo[] }>("/v1/threads"), get<{ machines: MachineInfo[] }>("/v1/machines")]);
        if (!threads.ok || !machines.ok) return (!threads.ok && threads.unauthorized) || (!machines.ok && machines.unauthorized) ? { unauthorized: true } : null;
        return { threads: threads.data.threads, machines: machines.data.machines };
      },
    },
    localStorage,
  );
  kept.store = s;
}
setStore(kept.store);

// A hot reload re-runs this module: the store, its socket and the React root are kept.
kept.root ??= createRoot(document.getElementById("root")!);
kept.root.render(<App />);
if (!(kept as { started?: boolean }).started) {
  (kept as { started?: boolean }).started = true;
  kept.store.start();
}
