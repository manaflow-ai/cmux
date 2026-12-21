export type InvariantViolationKind =
  | "hit-test-occluded"
  | "layout-shift"
  | "forced-sync-layout"
  | "console-error"
  | "page-error"
  | "broken-media"
  | "i18n-leak";

export type InvariantViolation = {
  kind: InvariantViolationKind;
  scenario: string;
  selector?: string;
  message: string;
  details?: Record<string, unknown>;
};

export type HitTestPointSample = {
  label: string;
  x: number;
  y: number;
  /** CSS-like descriptor of each element returned by document.elementsFromPoint(x, y), top-most first. */
  stack: Array<{
    tag: string;
    id?: string;
    classes: string[];
    zIndex?: string;
    withinTarget: boolean;
  }>;
};

export type LayoutShiftEntrySample = {
  value: number;
  hadRecentInput: boolean;
  startTime: number;
  sources?: string[];
};

export type AnchorRectDelta = {
  selector: string;
  transition: string;
  beforeTop: number;
  afterTop: number;
  beforeHeight: number;
  afterHeight: number;
};

export type ScrollFslEvent = {
  frame: number;
  writeKind: string;
  readKind: string;
  target: string;
};

export type RuntimeEvent = {
  kind: "console-error" | "page-error";
  text: string;
};

export type MediaAuditEntry = {
  tag: "img" | "svg";
  selector: string;
  visible: boolean;
  complete?: boolean;
  naturalWidth?: number;
  width: number;
  height: number;
};

export type VisibleTextSample = {
  selector: string;
  text: string;
};

export type ScenarioResult = {
  name: string;
  passed: boolean;
  durationMs: number;
  violations: InvariantViolation[];
  metrics: Record<string, number | string | boolean>;
};

export type VerifierReport = {
  passed: boolean;
  browserLaunchMs: number;
  serverStartMs: number;
  totalMs: number;
  concurrency: number;
  scenarios: ScenarioResult[];
};
