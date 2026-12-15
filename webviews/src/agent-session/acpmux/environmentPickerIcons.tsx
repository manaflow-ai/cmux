import "./environmentIcon.css";
import { DeviceGlyphShapes } from "../../ui/DeviceGlyph";
import { DEVICE_GLYPH_VIEWBOX } from "../../ui/deviceGlyphPaths";
import { useDeviceKind } from "../../ui/deviceKinds";
import {
  environmentDevice,
  type EnvironmentFaceStyle,
  type EnvironmentRows,
  type LastSeenLook,
  type MoveTarget,
  type RunRowDetails,
  type SavedEnvironmentRows,
} from "./environmentPickerDevice";
import type { EnvironmentKind } from "./environments";
import { machineColor } from "./machineColor";
import { MacBookGlyph } from "./MacBookGlyph";

export type { EnvironmentFaceStyle, EnvironmentRows, LastSeenLook, MoveTarget, RunRowDetails, SavedEnvironmentRows };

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
