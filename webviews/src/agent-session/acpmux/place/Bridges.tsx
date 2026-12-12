import { useT, type StringKey, type Translate } from "../i18n";
import { intl } from "../../../ui/intl";
import { bridgeFraction, bridgesOfStep, type MoveBridge, type MoveStep, type MoveView } from "./placeModel";

const BYTE_UNITS = ["byte", "kilobyte", "megabyte", "gigabyte", "terabyte"] as const;

/// `bytes` in the largest unit that keeps it at or above 1, in the page's language ("1.2 GB").
function byteParts(bytes: number): { value: number; unit: (typeof BYTE_UNITS)[number] } {
  let value = Math.max(0, bytes);
  let index = 0;
  while (value >= 1000 && index < BYTE_UNITS.length - 1) {
    value /= 1000;
    index += 1;
  }
  return { value, unit: BYTE_UNITS[index] ?? "byte" };
}

export function bytesText(bytes: number, perSecond = false): string {
  const { value, unit } = byteParts(bytes);
  return intl
    .NumberFormat(undefined, {
      style: "unit",
      unit: perSecond ? `${unit}-per-second` : unit,
      unitDisplay: "short",
      maximumFractionDigits: value < 10 ? 1 : 0,
    })
    .format(value);
}

function secondsText(ms: number): string {
  const value = Math.max(0, ms) / 1000;
  return intl
    .NumberFormat(undefined, {
      style: "unit",
      unit: "second",
      unitDisplay: "narrow",
      maximumFractionDigits: value < 10 ? 1 : 0,
    })
    .format(value);
}

/// What a bridge has counted, in words ("120 of 400 files", "1.2 GB of 4 GB").
export function bridgeCount(bridge: MoveBridge, t: Translate): string | undefined {
  if (!bridge.unit || !bridge.total) return undefined;
  const done = bridge.done ?? 0;
  if (bridge.unit === "bytes") return t("place.bridge.of", { done: bytesText(done), total: bytesText(bridge.total) });
  const n = intl.NumberFormat();
  if (bridge.unit === "files") return t("place.bridge.files", { done: n.format(done), total: n.format(bridge.total) });
  return t("place.bridge.of", { done: n.format(done), total: n.format(bridge.total) });
}

function Bridge({ bridge, t }: { bridge: MoveBridge; t: Translate }) {
  const count = bridgeCount(bridge, t);
  const fraction = bridgeFraction(bridge);
  const name = t(`place.bridge.${bridge.phase}` as StringKey);
  return (
    <li data-state={bridge.state} data-testid="move-bridge">
      <span className="acpmux-move-mark" aria-hidden="true" />
      <span className="acpmux-move-bridge-name">{name}</span>
      {count && <span className="acpmux-move-bridge-count">{count}</span>}
      {bridge.state === "running" && bridge.rate !== undefined && (
        <span className="acpmux-move-bridge-rate">{bytesText(bridge.rate, true)}</span>
      )}
      {bridge.state === "done" && <span className="acpmux-move-bridge-rate">{secondsText(bridge.ms)}</span>}
      {bridge.state === "running" && fraction !== undefined && (
        <progress
          className="acpmux-move-bridge-bar"
          aria-label={count ? `${name}: ${count}` : name}
          max={1}
          value={fraction}
        />
      )}
    </li>
  );
}

/// The bridging steps of `step` (the running one by default): the folder copy's phases, each with
/// what it counted, how fast or how long it took, and a bar while it runs. Nothing when the copy
/// has not reported (Rust's `place::bridge`, fed by the app from `cmux link seed push`'s lines).
export function Bridges({ move, step }: { move: MoveView; step?: MoveStep }) {
  const t = useT();
  const bridges = bridgesOfStep(move, step);
  if (bridges.length === 0) return null;
  return (
    <ol className="acpmux-move-bridges" aria-label={t("place.bridge.label")}>
      {bridges.map((bridge) => (
        <Bridge key={`${bridge.step}-${bridge.phase}`} bridge={bridge} t={t} />
      ))}
    </ol>
  );
}
