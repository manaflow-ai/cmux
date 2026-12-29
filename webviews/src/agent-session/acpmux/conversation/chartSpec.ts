import { createStringLru } from "./jsonParseCache";
// A ```chart fence: a small JSON chart an agent can write without learning Vega-Lite, compiled here
// to a Vega-Lite spec and drawn by the same no-eval Vega path as a ```vega-lite fence (DiagramBlock.tsx).
// hq docs/design/next-rich-output.md, Leo 2026-11-14: "with graphs, charts, bars, whatever, like just
// tools that the LLM can maybe get if they want optionally".
//
//   {"type": "bar", "title": "Sales", "data": [{"month": "Jan", "sales": 3, "cost": 2}], "x": "month", "y": ["sales", "cost"]}
//   {"type": "line", "labels": ["Mon", "Tue"], "series": [{"name": "p50", "values": [12, 14]}]}
//
// type: bar, line, area, pie, scatter (default bar). x: the category or x field (default the first
// field). y: one field or a list (default every other numeric field); a list draws one series per
// field. series: a field that splits the rows into series. stacked: stack bars or areas. Labels and
// series (the common labels-and-series shape) become rows. Anything else is not a chart and stays code.

type Row = Record<string, unknown>;
export type ChartType = "bar" | "line" | "area" | "pie" | "scatter";
const TYPES: ReadonlySet<string> = new Set(["bar", "line", "area", "pie", "scatter"]);
const MAX_ROWS = 5000;
const ISO_DATE = /^\d{4}-\d{2}(?:-\d{2})?(?:[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?)?$/;

const isRow = (value: unknown): value is Row => typeof value === "object" && value !== null && !Array.isArray(value);
const text = (value: unknown) => (typeof value === "string" && value.trim() ? value.trim() : undefined);
function numeric(rows: readonly Row[], field: string): boolean {
  let hasNumber = false;
  for (let i = 0; i < rows.length; i += 1) {
    const value = rows[i]![field];
    if (typeof value === "number") hasNumber = true;
    else if (value != null) return false;
  }
  return hasNumber;
}

/// The rows a chart's `data`, or its `labels` and `series` (or `datasets`), name; undefined when neither does.
function chartRows(chart: Row): Row[] | undefined {
  if (Array.isArray(chart.data)) return chart.data.every(isRow) ? (chart.data as Row[]) : undefined;
  const series = Array.isArray(chart.series)
    ? chart.series
    : Array.isArray(chart.datasets)
      ? chart.datasets
      : undefined;
  if (!Array.isArray(chart.labels) || !series?.every(isRow)) return undefined;
  const labels = chart.labels as unknown[];
  const names: string[] = [];
  const valueLists: (readonly unknown[])[] = [];
  for (let at = 0; at < series.length; at += 1) {
    const entry = series[at]!;
    names.push(text(entry.name) ?? text(entry.label) ?? `series ${at + 1}`);
    valueLists.push(Array.isArray(entry.values) ? entry.values : Array.isArray(entry.data) ? entry.data : []);
  }
  const out: Row[] = [];
  for (let index = 0; index < labels.length; index += 1) {
    const row: Row = { label: labels[index] };
    for (let at = 0; at < series.length; at += 1) row[names[at]!] = valueLists[at]![index];
    out.push(row);
  }
  return out;
}

const chartSpecCache = createStringLru<string | undefined>(128);

/// The Vega-Lite spec (JSON text) a ```chart fence's source draws as, or undefined when it is no chart.
export function chartSpec(source: string): string | undefined {
  return chartSpecCache.getOrCompute(source, computeChartSpec);
}

function computeChartSpec(source: string): string | undefined {
  let chart: unknown;
  try {
    chart = JSON.parse(source);
  } catch {
    return undefined;
  }
  if (!isRow(chart)) return undefined;
  const type = (text(chart.type)?.toLowerCase() ?? "bar") as ChartType;
  if (!TYPES.has(type)) return undefined;
  const rows = chartRows(chart);
  if (!rows?.length || rows.length > MAX_ROWS) return undefined;
  const fieldSet = new Set<string>();
  const fields: string[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    for (const key in row) {
      if (Object.prototype.hasOwnProperty.call(row, key) && !fieldSet.has(key)) {
        fieldSet.add(key);
        fields.push(key);
      }
    }
  }
  const series = text(chart.series);
  let x = text(chart.x);
  if (!x) {
    for (let i = 0; i < fields.length; i += 1) {
      if (fields[i] !== series) {
        x = fields[i];
        break;
      }
    }
  }
  if (!x) return undefined;
  const y: string[] = [];
  if (Array.isArray(chart.y)) {
    for (let i = 0; i < chart.y.length; i += 1) {
      const name = text(chart.y[i]);
      if (name) y.push(name);
    }
  } else {
    const singleY = text(chart.y);
    if (singleY) y.push(singleY);
  }
  if (y.length === 0) {
    for (let i = 0; i < fields.length; i += 1) {
      const fieldName = fields[i]!;
      if (fieldName !== x && fieldName !== series && numeric(rows, fieldName)) y.push(fieldName);
    }
    if (y.length === 0) return undefined;
  } else {
    for (let i = 0; i < y.length; i += 1) {
      if (!numeric(rows, y[i]!)) return undefined;
    }
  }

  // Several y fields fold into one value per row and field, a series each.
  const folded = y.length > 1;
  const value = folded ? "value" : y[0]!;
  const color = folded ? "series" : series;
  let allNum = true;
  let allDate = true;
  for (let i = 0; i < rows.length; i += 1) {
    const v = rows[i]![x];
    if (allNum && typeof v !== "number") allNum = false;
    if (allDate && (typeof v !== "string" || !ISO_DATE.test(v))) allDate = false;
    if (!allNum && !allDate) break;
  }
  const xType = allNum
    ? "quantitative"
    : allDate
      ? "temporal"
      : type === "line" || type === "area"
        ? "ordinal"
        : "nominal";
  const title = text(chart.title);
  const stacked = chart.stacked === true;
  const field = (name: string, kind: string, extra: Row = {}) => ({ field: name, type: kind, ...extra });
  const encoding: Row =
    type === "pie"
      ? { theta: field(value, "quantitative", { stack: true }), color: field(x, "nominal", { sort: null }) }
      : {
          x: field(x, type === "scatter" ? (xType === "nominal" ? "nominal" : xType) : xType, {
            ...(xType === "nominal" || xType === "ordinal" ? { sort: null } : {}),
            ...(text(chart.xTitle) ? { title: text(chart.xTitle) } : {}),
          }),
          y: field(value, "quantitative", {
            ...(text(chart.yTitle) ? { title: text(chart.yTitle) } : folded ? { title: null } : {}),
            ...((type === "bar" || type === "area") && color && !stacked ? { stack: null } : {}),
          }),
          ...(color ? { color: field(color, "nominal", { sort: null, title: null }) } : {}),
          ...(type === "bar" && color && !stacked ? { xOffset: field(color, "nominal", { sort: null }) } : {}),
        };
  const mark =
    type === "pie"
      ? { type: "arc", innerRadius: 0 }
      : type === "scatter"
        ? { type: "point", filled: true }
        : type === "line"
          ? { type: "line", point: rows.length <= 40 }
          : type === "area"
            ? { type: "area", opacity: color && !stacked ? 0.5 : 0.85, line: true }
            : { type: "bar", cornerRadiusEnd: 2 };
  const spec: Row = {
    ...(title ? { title } : {}),
    // Fixed sizes: Vega draws into a detached element, so "container" would measure nothing; the chat's
    // `.cv-diagram__chart svg { max-width: 100% }` scales a wide chart down in a narrow pane.
    width: type === "pie" ? 220 : 480,
    height: type === "pie" ? 220 : 240,
    data: { values: rows },
    ...(folded ? { transform: [{ fold: y, as: ["series", "value"] }] } : {}),
    mark,
    encoding,
  };
  return JSON.stringify(spec);
}
