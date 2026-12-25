export type VisualProofTheme = "dark" | "light" | "tinted";

export type ShotAction =
  | { type: "hover"; selector: string }
  | { type: "click"; selector: string }
  | { type: "fill"; selector: string; value: string }
  | { type: "type"; selector: string; text: string }
  | { type: "press"; key: string; selector?: string }
  | { type: "scroll"; selector?: string; x?: number; y?: number }
  | { type: "waitForSelector"; selector: string; timeoutMs?: number }
  | { type: "waitMs"; ms: number };

export type VisualProofViolationKind =
  | "horizontal-overflow"
  | "clipped-text"
  | "element-overlap"
  | "contrast-fail"
  | "css-var-mismatch"
  | "hit-test-occluded"
  | "layout-shift"
  | "forced-sync-layout"
  | "console-error"
  | "page-error"
  | "broken-media"
  | "i18n-leak";

export type VisualProofViolation = {
  kind: VisualProofViolationKind;
  selector?: string;
  message: string;
  details?: Record<string, unknown>;
};

export type RectBox = {
  x: number;
  y: number;
  width: number;
  height: number;
};

export type SelectorGeometry = {
  selector: string;
  found: boolean;
  count: number;
  visible: boolean;
  rect: RectBox | null;
  text?: string;
};

export type ClippedTextSample = {
  selector: string;
  text: string;
  scrollWidth: number;
  clientWidth: number;
  scrollHeight: number;
  clientHeight: number;
  overflowX: string;
  overflowY: string;
  textOverflow: string;
  allowClip: boolean;
};

export type ContrastSample = {
  selector: string;
  text: string;
  color: string;
  backgroundColor: string;
  fontSizePx: number;
  fontWeight: number;
};

export type OverlapRectSample = {
  selector: string;
  label: string;
  rect: RectBox;
};

export type FrameBudgetTelemetry = {
  cdpMetricsBefore: Record<string, number>;
  cdpMetricsAfter: Record<string, number>;
  layoutCountDelta: number;
  recalcStyleCountDelta: number;
  layoutDurationDeltaMs: number;
  recalcStyleDurationDeltaMs: number;
  scriptDurationDeltaMs: number;
  jsHeapUsedBytes: number;
  domNodes: number;
  frameCount: number;
  frameDeltaP50Ms: number;
  frameDeltaP95Ms: number;
  frameDeltaMaxMs: number;
  framesOver8_33ms: number;
  framesOver16_67ms: number;
  forcedSyncLayouts: number;
  clsScore: number;
  displayRefreshHz?: number;
  vsyncPeriodMs?: number;
  mainThreadWorkPerFrameMs?: number;
};

export type PixelDiffSummary = {
  beforePath: string;
  diffOutPath?: string;
  width: number;
  height: number;
  dimensionMismatch: boolean;
  beforeDimensions: { width: number; height: number };
  afterDimensions: { width: number; height: number };
  totalPixels: number;
  changedPixels: number;
  changedPercent: number;
  diffBounds: RectBox | null;
};

export type ShotTimings = {
  contextCreateMs: number;
  navigateMs: number;
  interactMs: number;
  screenshotMs: number;
  geometryMs: number;
  telemetryMs: number;
  diffMs: number;
  totalMs: number;
};

export type VisualProofShotRequest = {
  url?: string;
  gallery?: string;
  htmlPath?: string;
  html?: string;
  outPath?: string;
  includeBase64?: boolean;
  width?: number;
  height?: number;
  deviceScaleFactor?: number;
  fullPage?: boolean;
  clipSelector?: string;
  theme?: VisualProofTheme;
  waitUntil?: "load" | "domcontentloaded" | "networkidle" | "commit";
  waitForSelector?: string;
  selectors?: string[];
  hitTestSelectors?: string[];
  noOverlapSelectors?: string[];
  cssVars?: string[];
  expectedCssVars?: Record<string, string>;
  checkOverflow?: boolean;
  checkClippedText?: boolean;
  checkContrast?: boolean;
  minContrastRatio?: number;
  checkRuntimeHygiene?: boolean;
  actions?: ShotAction[];
  telemetry?: boolean;
  telemetryFrames?: number;
  telemetryScrollSelector?: string;
  beforePath?: string;
  diffOutPath?: string;
  diffThreshold?: number;
  timeoutMs?: number;
};

export type VisualProofShotResponse = {
  ok: boolean;
  target: string;
  resolvedUrl: string;
  viewport: {
    width: number;
    height: number;
    deviceScaleFactor: number;
  };
  theme: VisualProofTheme;
  screenshot: {
    outPath?: string;
    width: number;
    height: number;
    bytes: number;
    sha256: string;
    base64?: string;
  };
  geometry: {
    documentWidth: number;
    documentHeight: number;
    viewportWidth: number;
    viewportHeight: number;
    horizontalOverflowPx: number;
    selectors: SelectorGeometry[];
    cssVars: Record<string, string>;
  };
  violations: VisualProofViolation[];
  telemetry?: FrameBudgetTelemetry;
  diff?: PixelDiffSummary;
  timings: ShotTimings;
  daemon: {
    pid: number;
    browserPid: number | null;
    shotIndex: number;
    warm: boolean;
  };
};

export type DaemonStatus = {
  running: boolean;
  pid: number;
  browserPid: number | null;
  endpoint: string;
  socketPath?: string;
  port?: number;
  startedAt: string;
  uptimeMs: number;
  browserLaunchMs: number;
  shotsServed: number;
  activeContexts: number;
  maxConcurrentContexts: number;
  maxShotsBeforeRecycle: number;
  recycledCount: number;
  avgShotMs: number;
  lastShotMs: number | null;
  rssBytes: number;
  idleTimeoutMs: number;
  viteUrl: string | null;
  ownedVite: boolean;
};

export type VisualProofDaemonOptions = {
  socketPath?: string;
  host?: string;
  port?: number;
  idleTimeoutMs?: number;
  maxConcurrentContexts?: number;
  maxShotsBeforeRecycle?: number;
  maxMemoryMb?: number;
  viteUrl?: string;
  warmGallery?: boolean;
  galleryPort?: number;
  webviewsRoot?: string;
  stateFilePath?: string;
  env?: Record<string, string | undefined>;
  platform?: string;
};
