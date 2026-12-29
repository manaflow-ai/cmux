import type { DeviceKind } from "../../ui/deviceKinds";
import type { EnvironmentKind, SavedEnvironment } from "./environments";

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
  readonly kind: "local" | "cloud" | "ssh";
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
