// l10n-allow-file: developer profiling CLI types, not shipped UI.

export const ALL_HOTSPOT_SCENARIOS = [
  "transcript-fling",
  "streaming-reply",
  "composer-typing",
  "rail-hover-scrub",
  "chat-find",
] as const;

export type HotspotScenarioName = (typeof ALL_HOTSPOT_SCENARIOS)[number];

export const HOTSPOT_SORT_KEYS = ["self_ms", "total_ms", "layouts", "recalcs", "samples"] as const;
export type HotspotSortKey = (typeof HOTSPOT_SORT_KEYS)[number];

export type CdpCallFrame = {
  functionName: string;
  scriptId?: string;
  url: string;
  lineNumber: number;
  columnNumber: number;
};

export type CdpProfileNode = {
  id: number;
  callFrame: CdpCallFrame;
  hitCount?: number;
  children?: number[];
};

export type CdpCpuProfile = {
  nodes: CdpProfileNode[];
  startTime?: number;
  endTime?: number;
  samples?: number[];
  timeDeltas?: number[];
};

export type CdpPerformanceMetric = {
  name: string;
  value: number;
};

export type TimelineTraceEvent = {
  name: string;
  ph: string;
  dur?: number;
  tid?: number;
  args?: {
    beginData?: {
      stackTrace?: {
        functionName?: string;
        url?: string;
        lineNumber?: number;
        columnNumber?: number;
      }[];
    };
  };
};

export type ResolvedLocation = {
  file: string;
  line: number;
  column: number;
  isAppCode: boolean;
};

export type HotspotEntry = {
  scenario: string;
  fn: string;
  file: string;
  line: number;
  column: number;
  isAppCode: boolean;
  self_ms: number;
  total_ms: number;
  samples: number;
  layouts: number;
  layout_ms: number;
  recalcs: number;
  recalc_ms: number;
};

export type ScenarioMetrics = {
  wall_ms: number;
  script_ms: number;
  task_ms: number;
  layouts: number;
  layout_ms: number;
  recalcs: number;
  recalc_ms: number;
  heap_delta_mb: number;
  nodes_delta: number;
  cpu_samples: number;
  cpu_sampled_ms: number;
};

export type ScenarioProfileReport = {
  scenario: string;
  metrics: ScenarioMetrics;
  hotspots: HotspotEntry[];
};

export type HotspotProfilerReport = {
  schemaVersion: 1;
  timestamp: string;
  mode: "prod" | "dev" | "dist";
  turns: number;
  durationMs: number;
  scenarios: ScenarioProfileReport[];
};

export type HotspotQueryOptions = {
  scenarios?: readonly string[];
  top: number;
  sort: HotspotSortKey;
  filter?: string;
  exclude?: readonly string[];
  includeVendor: boolean;
};

export type HotspotDiffEntry = {
  scenario: string;
  fn: string;
  file: string;
  line: number;
  before_self_ms: number;
  after_self_ms: number;
  delta_self_ms: number;
  before_total_ms: number;
  after_total_ms: number;
  delta_total_ms: number;
  before_layouts: number;
  after_layouts: number;
  delta_layouts: number;
  before_recalcs: number;
  after_recalcs: number;
  delta_recalcs: number;
};

export type ScenarioMetricsDiff = {
  scenario: string;
  before: ScenarioMetrics;
  after: ScenarioMetrics;
  delta_script_ms: number;
  delta_layout_ms: number;
  delta_layouts: number;
  delta_recalc_ms: number;
  delta_recalcs: number;
  delta_heap_mb: number;
};

export type HotspotComparisonReport = {
  scenarios: ScenarioMetricsDiff[];
  hotspots: HotspotDiffEntry[];
};
