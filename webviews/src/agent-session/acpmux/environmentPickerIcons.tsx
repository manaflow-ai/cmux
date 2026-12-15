import "./environmentIcon.css";
import { DeviceGlyphShapes } from "../../ui/DeviceGlyph";
import { DEVICE_GLYPH_VIEWBOX } from "../../ui/deviceGlyphPaths";
import { type DeviceKind, useDeviceKind } from "../../ui/deviceKinds";
import { type EnvironmentKind, type SavedEnvironment } from "./environments";
import { machineColor } from "./machineColor";
import { MacBookGlyph } from "./MacBookGlyph";

/// The control's look: icon and short name, icon alone, or bordered chip (gallery variants).
export type EnvironmentFaceStyle = "label" | "icon" | "chip";

/// Which rows the list holds (ComposerContext `stripLayout`).
export type EnvironmentRows = "combined" | "where" | "machines" | "run";
/// How Cloud machine rows read while they are the list kept from the last launch.
export type LastSeenLook = "dimmed-header" | "row-note" | "banner";
/// The cloud toggle's second lines (gallery arm copying ChatGPT Work; none ship).
export type RunRowDetails = { local: string; cloud: string };

/// The New Tab page's saved environments.
export type SavedEnvironmentRows = {
  environments: readonly SavedEnvironment[];
  /// The picked one's id: it, not a machine, is the current row.
  current?: string;
  onPick(id: string): void;
  /// A machine was picked instead: no saved environment is.
  onClear(): void;
  onCreate(): void;
  onEdit(id: string): void;
};

/// One place a started chat can move (Move to…); `local` is this Mac.
export interface MoveTarget {
  readonly id: string;
  readonly label: string;
  readonly kind: "local" | "cloud";
  /// Why a move there would refuse now: the row is greyed with it.
  readonly reason?: string;
}

/// The device glyph for `kind`: an SSH machine draws what its daemon reports (`reported`), else a
/// terminal glyph. This Mac always draws the MacBook (#65784). Cloud keeps its own icon (none here).
export function environmentDevice(kind: EnvironmentKind, reported: DeviceKind | undefined): DeviceKind | undefined {
  if (kind === "cloud") return undefined;
  if (kind === "local") return "macbook";
  return reported;
}

/// A machine's icon by kind. Other machines draw in their own color (machineColor).
export function EnvironmentIcon({ kind, name, peer }: { kind: EnvironmentKind; name?: string; peer?: string }) {
  // Only an SSH machine reads its kind; this Mac and an unnamed SSH icon read none ("").
  const device = environmentDevice(kind, useDeviceKind(kind === "ssh" ? (peer ?? name ?? "") : ""));
  return (
    <svg
      className={`acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon${kind === "local" ? " acpmux-macbook-icon" : ""}${device ? " acpmux-device-icon" : ""}`}
      data-kind={kind}
      data-device={device}
      style={name && kind !== "local" ? { color: machineColor(name) } : undefined}
      width={14}
      height={14}
      viewBox={device ? DEVICE_GLYPH_VIEWBOX : "0 0 16 16"}
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      {device === "macbook" ? (
        <MacBookGlyph />
      ) : device ? (
        <DeviceGlyphShapes kind={device} />
      ) : kind === "ssh" ? (
        <>
          <rect x="2" y="3" width="12" height="10" rx="1.5" />
          <path d="m4.75 6.5 2 1.75-2 1.75M8.5 10h2.75" />
        </>
      ) : (
        <path d="M4.6 12.5h7a2.6 2.6 0 0 0 .4-5.17A3.6 3.6 0 0 0 5.1 6.2 3.15 3.15 0 0 0 4.6 12.5Z" />
      )}
    </svg>
  );
}

/// Which machine (the machine chip): a server, like Codex desktop's chip.
export function ServerIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon"
      data-kind="server"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <rect x="3" y="2.5" width="10" height="7" rx="1.2" />
      <path d="M5.5 6h5M2.5 12h1M5.5 12h1M8.5 12h1M11.5 12h1" />
    </svg>
  );
}

/// Other devices (Where menu row and, when picked, the Where control): a laptop with a phone beside it.
export function DevicesIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon"
      data-kind="devices"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M10 10.5H2.5A1 1 0 0 1 1.5 9.5V4A1 1 0 0 1 2.5 3h7.75a1 1 0 0 1 1 1v1.5M.75 12.5H10" />
      <rect x="11.75" y="7" width="3.5" height="6" rx=".8" />
    </svg>
  );
}
