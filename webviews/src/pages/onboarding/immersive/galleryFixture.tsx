// l10n-allow-file: gallery fixtures, not shipped UI.
// The immersive walk's cards on fixtures (ImmersiveOnboarding.gallery.tsx): each stage as a new person
// sees it, over a dark backdrop that stands in for the app window behind the overlay. The Tour's strips
// sit above and below the real app window, so their shots draw a stand-in window beside the strip.
import type { CSSProperties } from "react";
import { agentBrandSpec } from "../../../agent-session/shared/agentBrand";
import type { PageClient } from "../../shared/pageClient";
import { ImmersiveOnboardingRoot, type ImmersivePayload } from "./ImmersiveOnboarding";

export interface ImmersiveGalleryProps {
  /** Which card: the stage index the host sends (2 Agents, 3 Permissions, 6 the last card, 7 iPhone, 8 Plans, 9 Cloud). */
  stageIndex: number;
  /** `tourTop` / `tourBottom`: the Tour's HUD strips instead of a card. */
  surface?: "overlay" | "tourTop" | "tourBottom";
  beat?: number;
  agents?: "none" | "rows";
  cloud?: boolean;
}

const client: PageClient = {
  call: async () => ({}) as never,
  subscribe: async () => () => {},
  handle: () => () => {},
} as unknown as PageClient;

/// An agent's mark as the host sends it (ImmersiveOnboardingPageProvider.dataURI): the brand's
/// silhouette tinted white at 0.92, as a data URI.
function markURI(id: string): string | null {
  const spec = agentBrandSpec(id);
  if (!spec || spec.wordmark) return null;
  const art = spec.small ?? spec;
  const paths = art.paths
    .filter((path) => path.monoOpacity !== 0)
    .map((path) =>
      path.strokeWidth === undefined
        ? `<path d="${path.d}"${path.evenOdd ? ' fill-rule="evenodd"' : ""}/>`
        : `<path d="${path.d}" fill="none" stroke="white" stroke-width="${path.strokeWidth}"/>`,
    )
    .join("");
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="${art.viewBox.join(" ")}" fill="white" fill-opacity="0.92">${paths}</svg>`;
  return `data:image/svg+xml,${encodeURIComponent(svg)}`;
}

/// The agents acpmux's shared detection lists (config/launchers.rs), in each state a row can show.
const AGENTS: ImmersivePayload["agents"] = [
  { id: "claude", name: "Claude Code", installed: true, signedIn: true },
  { id: "codex", name: "Codex", installed: true, signedIn: false },
  { id: "antigravity", name: "Antigravity", installed: true, signedIn: false },
  { id: "opencode", name: "OpenCode", installed: false, signedIn: false },
  { id: "pi", name: "Pi", installed: false, signedIn: false },
].map((agent) => ({ ...agent, icon: markURI(agent.id) }));

const QR_PIXEL =
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

function payload(props: ImmersiveGalleryProps): ImmersivePayload {
  const beat = props.beat ?? 1;
  const flags = { pricingWall: true, mobileQR: true, cloud: props.cloud ?? true };
  return {
    immersive: true,
    surface: props.surface ?? "overlay",
    stage: String(props.stageIndex),
    stageIndex: props.stageIndex,
    isExpandingFromSplash: false,
    beat,
    tourCounter: `${beat} / 4`,
    tourTitle:
      [
        "Watch your agent work.",
        "Build your workspace with shortcuts.",
        "Browser Use & Computer Use.",
        "Get notified when an agent finishes.",
      ][beat - 1] ?? "",
    // The base build's payload still carries the Tour subtitle; a fixture made for both builds sends it.
    ...({
      tourSubtitle:
        "Background workspaces ping you when a task completes. Click checkout-api or press ⇧⌘U to view its finished reply.",
    } as object),
    tourInteractiveComplete: true,
    tourAutoAdvance: false,
    isCurrentBeatGated: false,
    nudgeToken: 0,
    isMuted: false,
    showDevBar: false,
    devToolsAllowed: false,
    seenStageIndices: [0, 1, 2, 3, 7, props.stageIndex],
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 1000, height: 600 },
    memberName: "EXPLORER",
    detectedAgentCount: props.agents === "rows" ? 3 : 0,
    agentsLoaded: true,
    agents: props.agents === "rows" ? AGENTS : [],
    launchAtLogin: false,
    accessibilityGranted: false,
    screenRecordingGranted: false,
    allPermissionsGranted: false,
    workStyle: "gui",
    density: "default",
    densities: [],
    backgrounds: [],
    cues: [],
    featureFlags: flags,
    mobileQRDataURI: QR_PIXEL,
    mobileQRURL: "https://cmux.com/ios",
    isSignedInToCmux: false,
  } as ImmersivePayload;
}

const backdrop: CSSProperties = {
  position: "relative",
  minHeight: "100vh",
  background:
    "radial-gradient(120% 90% at 50% 20%, #2a3140 0%, #12151c 70%)" /* colour-allow: gallery backdrop for the dark overlay */,
};

const tone = {
  window: "#1b1e25" /* colour-allow: gallery stand-in for the app window */,
  sidebar: "#15171d" /* colour-allow: gallery stand-in for the sidebar */,
  line: "rgba(255,255,255,0.08)" /* colour-allow: gallery stand-in divider */,
  text: "rgba(255,255,255,0.82)" /* colour-allow: gallery stand-in text */,
  dim: "rgba(255,255,255,0.45)" /* colour-allow: gallery stand-in secondary text */,
  bubble: "rgba(255,255,255,0.06)" /* colour-allow: gallery stand-in message */,
  done: "#34c759" /* colour-allow: gallery stand-in finished badge */,
};

const WORKSPACES = [
  { name: "checkout-api", detail: "Finished: tests pass", done: true },
  { name: "docs-site", detail: "Writing the changelog" },
  { name: "mobile-app", detail: "Waiting for you" },
];

/// The app window the Tour's strips frame: a sidebar of workspaces and the selected chat.
function AppStandIn() {
  const row: CSSProperties = { padding: "8px 12px", borderRadius: 8, display: "flex", gap: 8, alignItems: "center" };
  return (
    <div
      style={{
        flex: 1,
        display: "flex",
        margin: "0 24px",
        borderRadius: 12,
        overflow: "hidden",
        background: tone.window,
        border: `1px solid ${tone.line}`,
        minHeight: 0,
      }}
    >
      <div
        style={{
          width: 230,
          background: tone.sidebar,
          borderRight: `1px solid ${tone.line}`,
          padding: 10,
          display: "flex",
          flexDirection: "column",
          gap: 4,
        }}
      >
        {WORKSPACES.map((ws, i) => (
          <div key={ws.name} style={{ ...row, background: i === 0 ? tone.bubble : undefined }}>
            <span style={{ width: 8, height: 8, borderRadius: 4, background: ws.done ? tone.done : tone.dim }} />
            <div>
              <div style={{ color: tone.text, fontSize: 13, fontWeight: 600 }}>{ws.name}</div>
              <div style={{ color: tone.dim, fontSize: 11 }}>{ws.detail}</div>
            </div>
          </div>
        ))}
      </div>
      <div
        style={{
          flex: 1,
          padding: 24,
          display: "flex",
          flexDirection: "column",
          gap: 12,
          fontSize: 13,
          color: tone.text,
        }}
      >
        <div style={{ alignSelf: "flex-end", background: tone.bubble, borderRadius: 10, padding: "8px 12px" }}>
          Fix the failing checkout tests
        </div>
        <div style={{ color: tone.dim }}>Read 4 files · Ran the test suite</div>
        <div>The tax rounding used floats; it now uses cents. All 128 checkout tests pass.</div>
      </div>
    </div>
  );
}

export function ImmersiveGallery(props: ImmersiveGalleryProps) {
  const root = <ImmersiveOnboardingRoot client={client} initial={payload(props)} />;
  if (props.surface === "tourTop" || props.surface === "tourBottom") {
    const strip = <div style={{ height: props.surface === "tourTop" ? 130 : 150, flexShrink: 0 }}>{root}</div>;
    return (
      <div style={{ ...backdrop, height: "100vh", display: "flex", flexDirection: "column" }}>
        {props.surface === "tourTop" ? strip : null}
        <AppStandIn />
        {props.surface === "tourBottom" ? strip : null}
      </div>
    );
  }
  return <div style={backdrop}>{root}</div>;
}
