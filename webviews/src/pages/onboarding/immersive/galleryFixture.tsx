// l10n-allow-file: gallery fixtures, not shipped UI.
// The immersive walk's cards on fixtures (ImmersiveOnboarding.gallery.tsx): each stage as a new person
// sees it, over a dark backdrop that stands in for the app window behind the overlay.
import type { CSSProperties } from "react";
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

const AGENTS: ImmersivePayload["agents"] = [
  { id: "claude", name: "Claude", installed: true, signedIn: true },
  { id: "codex", name: "Codex", installed: true, signedIn: false },
  { id: "opencode", name: "OpenCode", installed: false, signedIn: false },
];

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
    detectedAgentCount: props.agents === "rows" ? 2 : 0,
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

export function ImmersiveGallery(props: ImmersiveGalleryProps) {
  return (
    <div style={backdrop}>
      <ImmersiveOnboardingRoot client={client} initial={payload(props)} />
    </div>
  );
}
