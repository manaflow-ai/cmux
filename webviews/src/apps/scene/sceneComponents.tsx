// The finished components' variants and states, and the Stat and Chart nodes (RFD 0009 slice 4).
// The contract is the Rust design check's table (cmux-tui src/cli/ext/design_components.rs); the
// AppKit twin is AppSceneComponentState.swift with AppSceneStatNSView and AppSceneChartNSView.
import type { ReactNode } from "react";
import { Spinner } from "../../agent-session/acpmux/conversation/icons";
import { SceneSymbol } from "./SceneSymbol";
import { sceneColor, sceneText } from "./sceneStyle";
import {
  CHART_HEIGHT,
  CHART_LINE_WIDTH,
  chartGeometry,
  chartValues,
  type SceneComponentState,
  type SceneComponentVariant,
  statDeltaColor,
  TREND_MARK,
} from "./sceneComponentLogic";

/** A state in place of a component: a 16 pt glyph (the spinner, a warning triangle in warning, a
 * tray in tertiary) and an optional one-line message in secondary. */
export function SceneComponentStateView({
  state,
  message,
  title,
}: {
  state: SceneComponentState;
  message: unknown;
  /** An EmptyState keeps its title under the state's glyph. */
  title?: unknown;
}) {
  const text = sceneText(message);
  const heading = sceneText(title);
  return (
    <>
      {state === "loading" ? (
        <Spinner loading size={16} />
      ) : (
        <SceneSymbol
          symbol={state === "error" ? "exclamationmark.triangle" : "tray"}
          size={16}
          color={sceneColor(state === "error" ? "warning" : "tertiary")}
        />
      )}
      {heading ? <strong>{heading}</strong> : null}
      {text ? <span className="cmux-app-scene-state-message">{text}</span> : null}
    </>
  );
}

/** A Stat: the value in the numeral role, a caption under it and an optional delta with its trend. */
export function SceneStat({ props }: { props: Record<string, unknown> }): ReactNode {
  const label = sceneText(props.label);
  const delta = sceneText(props.delta);
  const trend = props.trend === "up" || props.trend === "down" || props.trend === "flat" ? props.trend : undefined;
  const tone = statDeltaColor(trend, props.goodTrend);
  return (
    <>
      <span className="cmux-app-scene-stat-value">{sceneText(props.value)}</span>
      {label || delta ? (
        <span className="cmux-app-scene-stat-caption">
          {label ? <span className="cmux-app-scene-stat-label">{label}</span> : null}
          {delta ? (
            <span className="cmux-app-scene-stat-delta" style={{ color: sceneColor(tone) }}>
              {trend && TREND_MARK[trend] ? `${TREND_MARK[trend]}\u2009${delta}` : delta}
            </span>
          ) : null}
        </span>
      ) : null}
    </>
  );
}

/** The width the chart's SVG coordinates use; it scales to the node's width. */
const CHART_VIEW_WIDTH = 100;

/** A Chart: a sparkline or bars from its values, in `color` (accent by default; secondary when
 * subtle), the line thicker with a soft fill under it when prominent. */
export function SceneChart({ props, variant }: { props: Record<string, unknown>; variant: SceneComponentVariant }) {
  const values = chartValues(props.values);
  const kind = props.kind === "bar" ? "bar" : "line";
  const color = sceneColor(variant === "subtle" ? "secondary" : props.color) ?? sceneColor("accent");
  if (!values.length) return null;
  const geometry = chartGeometry(values, kind, CHART_VIEW_WIDTH, CHART_HEIGHT);
  return (
    <svg
      className="cmux-app-scene-chart-marks"
      viewBox={`0 0 ${CHART_VIEW_WIDTH} ${CHART_HEIGHT}`}
      preserveAspectRatio="none"
      style={{ color }}
    >
      <title>{`${kind} chart of ${values.length} values`}</title>
      {geometry.kind === "bar" ? (
        geometry.bars.map((bar, i) => <rect key={i} {...bar} fill="currentColor" />)
      ) : (
        <>
          {variant === "prominent" ? (
            <polygon
              points={`0,${CHART_HEIGHT} ${geometry.points.map(([x, y]) => `${x},${y}`).join(" ")} ${CHART_VIEW_WIDTH},${CHART_HEIGHT}`}
              fill="currentColor"
              fillOpacity={0.14}
            />
          ) : null}
          <polyline
            points={geometry.points.map(([x, y]) => `${x},${y}`).join(" ")}
            fill="none"
            stroke="currentColor"
            strokeWidth={variant === "prominent" ? 2 : CHART_LINE_WIDTH}
            strokeLinejoin="round"
            strokeLinecap="round"
            vectorEffect="non-scaling-stroke"
          />
        </>
      )}
    </svg>
  );
}
