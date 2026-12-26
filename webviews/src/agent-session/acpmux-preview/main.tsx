// desktop.css first, as in the bundle: it defines the popup surface (--surface-popup) and type scale.
import "../../pages/shared/desktop.css";
import "../../ui/glass/glass.css";
import "../../ui/wave.css";
import "../../ui/popupSurface.css";
import "../../ui/ghost.css";
import "../../theme/messages.css";
import "../shared/styles.css";
import "../acpmux/styles.css";
import "../acpmux/diffTokens.css";
import "../acpmux/conversation/conversation.css";
import "../acpmux/chips/chips.css";
import "../acpmux/chips/linkCard.css";
import "../acpmux/chips/linkCursor.css";
import "../acpmux/previewCard/previewCard.css";
import "../acpmux/contextCard.css";
import "../acpmux/changes/changes.css";
import "../acpmux/composerControls.css";
import "../acpmux/composerStates.css";
import "../acpmux/composerLocation.css";
import "../acpmux/composerLook.css";
import "../acpmux/composerV2.css";
import "../acpmux/bottomStack.css";
import "../acpmux/composerAttachments.css";
import "../acpmux/composerFooterShared.css";
import "../acpmux/markdownField.css";
import "../acpmux/modelPicker.css";
import "../acpmux/turnChanges/turnChanges.css";
import "../acpmux/summary/summary.css";
import "../acpmux/subagents/subagents.css";
import "../acpmux/header/header.css";
import "../acpmux/queue/queue.css";
import "../acpmux/conversation/SubsessionCallCard.css";
import "../acpmux/conversation/DispatchCard.css";
import "../acpmux/conversation/AgentMessageRow.css";
import "../../markdown-task-checkbox.css";
import "./styles.css";
import { createRoot } from "react-dom/client";
import { devHostParams, installDevHost } from "../../dev-host/host";
import paneStrings from "../acpmux/generated/strings.json";

// Strings the shipped pane loads from locales/<code>.js (acpmux/i18n.ts); install before importing the pane.
globalThis.__cmuxPaneStrings ??= paneStrings;

// When opened with `#endpoint=ws://127.0.0.1:...&token=...&session=...` (used by `bun run slim-ui`
// in both `--dev` and headless fast-check modes), install the browser dev-host shim BEFORE importing
// the pane modules (same order as `acpmux/dev.tsx`) so `pageHostClient()` and `AcpmuxDirectClient`
// initialize cleanly on the first handshake.
const devHost = devHostParams(window.location.hash);
if (devHost) installDevHost(devHost);

const search = new URLSearchParams(window.location.search);
const hideChrome = search.get("chrome") === "0" || search.get("slim") === "1";
const dark = search.get("theme") !== "light";

const [{ AcpmuxDirectClient, nextFrame }, { commitInFrame }, { UiProvider }] = await Promise.all([
  import("../acpmux/direct"),
  import("../acpmux/frameCommit"),
  import("../../ui/UiProvider"),
]);

AcpmuxDirectClient.scheduleFrame = nextFrame;
AcpmuxDirectClient.commitInFrame = commitInFrame;

document.documentElement.lang = "en";
document.documentElement.dataset.cmuxWebviewKind = "acpmux-agent-session-preview";
const container = document.getElementById("root")!;

if (devHost && hideChrome) {
  // Slim chrome-free path used by headless `bun run slim-ui`: skips loading `fixtures.ts` altogether.
  const [{ AcpmuxApp }, { applyAgentTheme }] = await Promise.all([import("../acpmux/App"), import("../shared/theme")]);
  applyAgentTheme(
    dark
      ? {
          isDark: true,
          pageBackground: "#171717",
          surfaceBackground: "#202020",
          surfaceElevatedBackground: "#292929",
          inputBackground: "#111",
          border: "#3a3a3a",
          borderStrong: "#555",
          text: "#f2f2f2",
          mutedText: "#a1a1a1",
          softText: "#c4c4c4",
          accent: "#7c9cff",
          accentSoft: "#263866",
          danger: "#d55",
          shadow: "#0008",
        }
      : {
          isDark: false,
          pageBackground: "#f6f6f6",
          surfaceBackground: "#fff",
          surfaceElevatedBackground: "#fff",
          inputBackground: "#fafafa",
          border: "#ddd",
          borderStrong: "#bbb",
          text: "#202020",
          mutedText: "#6b6b6b",
          softText: "#484848",
          accent: "#315dcc",
          accentSoft: "#e8efff",
          danger: "#d55",
          shadow: "#0002",
        },
  );
  createRoot(container).render(
    <UiProvider container={container} popupHost={null}>
      <div style={{ width: "100%", height: "100%", overflow: "hidden", background: "var(--agent-page-bg)" }}>
        <AcpmuxApp />
      </div>
    </UiProvider>,
  );
} else {
  const { PreviewApp } = await import("./PreviewApp");
  createRoot(container).render(
    <UiProvider container={container} popupHost={null}>
      <PreviewApp directHost={Boolean(devHost)} />
    </UiProvider>,
  );
}
