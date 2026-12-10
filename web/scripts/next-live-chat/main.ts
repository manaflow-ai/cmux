// cmux.com/next's chat demo: the app's real agent pane (acpmux/mountModel.ts, the page CmuxNextAgentPane
// ships), built by scripts/cmux-next/build-agent-pane-web.sh with this entry in place of acpmux/main.tsx,
// as the web host's is (scripts/cmux-next/build-web-host.sh). No daemon: a scripted host answers the
// page's requests and pushes the snapshots of one recorded-shape turn (trajectory.ts), as the preview
// page's MockBridge does. The theme is the app's for GitHub Dark Default over a window backdrop
// (AgentPaneTheme.values and WebTheme's payload, through the gallery's TypeScript port of both).
import { setNativeHost } from "../agent-session/acpmux/native";
import { mountAcpmux } from "../agent-session/acpmux/mountModel";
import type { AcpmuxSnapshot } from "../agent-session/acpmux/model";
import { agentPaneTheme, themeTokens, webThemePayload } from "../gallery/theme/web";
import { deriveAppTheme } from "../theme/appTheme";
import { Trajectory } from "./trajectory";

const THEME = {
  name: "GitHub Dark Default",
  background: "#0d1116",
  foreground: "#e6edf3",
  palette: [
    "#484f58", "#ff7b72", "#3fb950", "#d29922", "#58a6ff", "#bc8cff", "#39c5cf", "#b1bac4",
    "#6e7681", "#ffa198", "#56d364", "#e3b341", "#79c0ff", "#d2a8ff", "#56d4dd", "#ffffff",
  ],
  selectionBackground: "#264f78",
  selectionForeground: "#ffffff",
};

type Bridge = { receive(snapshot: AcpmuxSnapshot): void; applyTheme(theme: unknown): void };
const bridge = () => (window as unknown as { cmuxAcpmuxBridge?: Bridge }).cmuxAcpmuxBridge;

const tokens = themeTokens(THEME);
const paneTheme = agentPaneTheme(tokens, matchMedia("(prefers-reduced-motion: reduce)").matches, true);
const web = (window as unknown as { cmuxTheme?: { apply(payload: unknown): void } }).cmuxTheme;
web?.apply(webThemePayload(tokens, deriveAppTheme(THEME), true));

const trajectory = new Trajectory((snapshot) => bridge()?.receive(snapshot));

setNativeHost(async (method) => {
  if (method === "ready" || method === "handshake") {
    queueMicrotask(() => {
      bridge()?.applyTheme(paneTheme);
      trajectory.emit();
      if (parent !== window) parent.postMessage({ cmuxChatDemo: "ready" }, location.origin);
    });
    return { protocolVersion: 1, transport: "preview", account: { name: "You", detail: "Max" } };
  }
  return null;
});

mountAcpmux();

// The parent page (cmux.com/next's live demo) runs the turn: `play` from the start, `reset` to the empty chat.
addEventListener("message", (event) => {
  if (event.source !== parent || event.origin !== location.origin) return;
  const action = (event.data as { cmuxChatDemo?: string } | null)?.cmuxChatDemo;
  if (action === "play") trajectory.play((state) => parent.postMessage({ cmuxChatDemo: state }, location.origin));
  if (action === "reset") trajectory.reset();
  if (action === "end") trajectory.end();
});
const query = new URLSearchParams(location.search);
if (query.has("autoplay")) trajectory.play();
if (query.has("end")) trajectory.end();
