// The real Settings page over the in-memory mock host, for bench/settings-frame-time.bench.ts:
// section switches, scrolling and toggles, timed to the painted frame. `#load=N` has the host send
// its lists again N times a second with the rooms list changed (a busy app: sessions and
// workspaces coming and going), the push the page takes while the app works.
import "../../src/pages/shared/desktop";
import "../../src/ui/ui.css";
import "../../src/pages/settings/page.css";
import "../../src/pages/settings/tailwind.css";
import { createRoot } from "react-dom/client";
import strings from "../../src/pages/settings/generated/strings.json";
import { SettingsPage } from "../../src/pages/settings/components/SettingsPage";
import { createMockClient } from "../../src/pages/settings/mockProvider";
import { SettingsStore } from "../../src/pages/settings/store";
import { installCatalog, setLocale } from "../../src/pages/settings/strings";

declare global {
  interface Window {
    benchReady: boolean;
    /** Starts (or, with 0, stops) the host's pushes: `perSecond` pushes of the lists with `rooms` rooms. */
    benchHostLoad(perSecond: number, rooms: number): void;
  }
}

const params = new URLSearchParams(location.hash.slice(1));
installCatalog(strings as Record<string, Record<string, string>>);
setLocale("en");
document.documentElement.dataset.settingsLook = "refined";
const { client, provider } = createMockClient();
location.hash = `#/settings/${params.get("section") ?? "general"}`;
const store = new SettingsStore(client);
createRoot(document.getElementById("root")!).render(<SettingsPage store={store} />);

let timer: ReturnType<typeof setInterval> | undefined;
let tick = 0;
window.benchHostLoad = (perSecond, rooms) => {
  if (timer) clearInterval(timer);
  timer = undefined;
  if (perSecond <= 0) return;
  timer = setInterval(() => {
    tick++;
    const base = provider.host;
    const list = Array.from({ length: rooms }, (_, at) => ({
      id: `room-${at}`,
      title: `Room ${at}${at === tick % rooms ? ` (${tick})` : ""}`,
      subtitle: `${(at * 7 + tick) % 13} sessions`,
      active: at === 0,
    }));
    provider.setHost({ ...base, rooms: list });
  }, 1000 / perSecond);
};
void store.start().then(() => {
  window.benchReady = true;
});
