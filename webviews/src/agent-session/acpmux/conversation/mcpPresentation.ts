// Presentation-only reductions. Original calls remain available to Find, copy and export.
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { isCompletedPlumbingTool } from "../hiddenTools";
import { losesNumbers, parseJSONValue } from "./toolResult";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

// Only the harness's successful discovery operation is noise; never hide a server's similarly
// named user operation, a pending permission, a failed discovery, or an error returned as success.
// The turn summary's count uses the same predicate (hiddenTools.ts), so the two never disagree.
export const isToolDiscoveryNoise = (tool: Tool | undefined): boolean => isCompletedPlumbingTool(tool);

// Rendering and first-layout accounting share this projection. Transcript snapshots remain
// intact for Find/copy/export; Find may explicitly reveal the original calls. Cache by the
// immutable items array so geometry's repeated edge checks never rescan the tool run.
const visibleItems = new WeakMap<readonly AcpmuxActivity[], AcpmuxActivity[]>();
export function visibleToolItems(items: AcpmuxActivity[] | undefined, revealing = false): AcpmuxActivity[] | undefined {
  if (!items || revealing) return items;
  const kept = visibleItems.get(items);
  if (kept) return kept;
  let projected: AcpmuxActivity[] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (isToolDiscoveryNoise(item.tool)) {
      if (!projected) projected = items.slice(0, i);
    } else if (projected) {
      projected.push(item);
    }
  }
  const result = projected ?? items;
  visibleItems.set(items, result);
  return result;
}

/// Whether an activity row has calls and every one is hidden discovery: it draws no step, so a
/// turn's shaping treats it as no work (no "Worked for" fold of nothing), as `visibleToolItems` does.
export function hidesEveryCall(row: AcpmuxRow): boolean {
  return row.kind === "activity" && Boolean(row.items?.length) && !visibleToolItems(row.items)?.length;
}

const LIFECYCLE_RE = /^(?:waiting|running|pending)(?:\.{3}|…)?$/i;
const QUOTED_LIFECYCLE_RE = /^"(?:waiting|running|pending)(?:\.{3}|…)?"$/i;
const STATUS_LIFECYCLE_RE = /^(?:waiting|running|pending)$/i;
const JSON_START_RE = /^\s*[[{]/;
const CAMEL_SPLIT_RE = /([a-z])([A-Z])/g;
const SEP_RUN_RE = /[_-]+/g;
const PROSE_KEYS = [
  "text",
  "message",
  "detail",
  "reason",
  "error",
  "output",
  "stdout",
  "stderr",
  "content",
  "matches",
  "results",
  "data",
] as const;
const PROSE_KEY_SET: ReadonlySet<string> = new Set(PROSE_KEYS);
const META_KEY_SET: ReadonlySet<string> = new Set(["type", "isError", "mimeType", "_meta"]);
const PATH_KEY_SET: ReadonlySet<string> = new Set(["path", "file", "line"]);
const STATUS_KEY_SET: ReadonlySet<string> = new Set(["status", "state"]);

function humanizeMcpValue(part: unknown, depth: number): string[] {
  if (depth > 8) return [JSON.stringify(part) ?? String(part)];
  if (typeof part === "string") return [part];
  if (part === null || typeof part === "number" || typeof part === "boolean") return [String(part)];
  if (Array.isArray(part)) {
    const out: string[] = [];
    for (const item of part) out.push(...humanizeMcpValue(item, depth + 1));
    return out;
  }
  if (!part || typeof part !== "object") return [];
  const record = part as Record<string, unknown>;
  const lines: string[] = [];
  for (const key of PROSE_KEYS) {
    if (record[key] !== undefined) lines.push(...humanizeMcpValue(record[key], depth + 1));
  }
  const bodyLength = lines.length;
  const path = record.path ?? record.file;
  const hasPathBody = typeof path === "string" && bodyLength > 0;
  for (const key in record) {
    if (!Object.prototype.hasOwnProperty.call(record, key)) continue;
    if (PROSE_KEY_SET.has(key) || META_KEY_SET.has(key)) continue;
    if (hasPathBody && PATH_KEY_SET.has(key)) continue;
    const item = record[key];
    if (STATUS_KEY_SET.has(key) && typeof item === "string" && STATUS_LIFECYCLE_RE.test(item)) continue;
    const label = key.replace(CAMEL_SPLIT_RE, "$1 $2").replace(SEP_RUN_RE, " ");
    for (const line of humanizeMcpValue(item, depth + 1)) lines.push(`${label}: ${line}`);
  }
  if (hasPathBody) {
    const prefix = `${path}${typeof record.line === "number" ? `:${record.line}` : ""}: `;
    for (let i = 0; i < lines.length; i++) lines[i] = prefix + lines[i]!;
  }
  return lines;
}

// A bare lifecycle placeholder isn't output. Restrict this to an exact whole response, so logs
// containing the same words and genuine data are never shortened or discarded.
export function usefulMcpResponse(text: string | undefined): string | undefined {
  const trimmed = text?.trim();
  if (!trimmed || LIFECYCLE_RE.test(trimmed)) return undefined;
  // Preserve the existing result reader's exact numeric IDs and bounded object parsing.
  // A condensed view must never round a value that Raw still represents faithfully.
  if (losesNumbers(text!)) return text;
  let value: unknown;
  try {
    value = JSON_START_RE.test(text!) ? parseJSONValue(text!) : JSON.parse(text!);
    if (value === undefined) return text;
  } catch {
    return text;
  }
  const lines = humanizeMcpValue(value, 0);
  return lines.length ? usefulMcpResponseText(lines.join("\n")) : undefined;
}

function usefulMcpResponseText(text: string): string | undefined {
  return LIFECYCLE_RE.test(text.trim()) ? undefined : text;
}

function isLifecycleMarker(part: unknown, depth = 0): boolean {
  if (typeof part === "string") return LIFECYCLE_RE.test(part.trim());
  if (!part || typeof part !== "object" || depth > 8) return false;
  if (Array.isArray(part)) {
    if (part.length === 0) return false;
    for (let i = 0; i < part.length; i += 1) {
      if (!isLifecycleMarker(part[i], depth + 1)) return false;
    }
    return true;
  }
  const record = part as Record<string, unknown>;
  if (record.isError === true) return false;
  let keyCount = 0;
  let allStatusState = true;
  let allTypeText = true;
  let allContentOrErr = true;
  let allResultOrErr = true;
  let hasContent = false;
  let hasResult = false;
  for (const key in record) {
    if (!Object.hasOwn(record, key)) continue;
    keyCount += 1;
    if (key !== "status" && key !== "state") allStatusState = false;
    if (key !== "type" && key !== "text") allTypeText = false;
    if (key === "content") hasContent = true;
    else if (key !== "isError") allContentOrErr = false;
    if (key === "result") hasResult = true;
    else if (key !== "isError") allResultOrErr = false;
  }
  if (keyCount === 0) return false;
  if (allStatusState) {
    for (const key in record) {
      if (Object.hasOwn(record, key) && !isLifecycleMarker(record[key], depth + 1)) return false;
    }
    return true;
  }
  if (allTypeText && record.type === "text") return isLifecycleMarker(record.text, depth + 1);
  const notError = record.isError === undefined || record.isError === false;
  if (notError) {
    if (allContentOrErr && hasContent) return isLifecycleMarker(record.content, depth + 1);
    if (allResultOrErr && hasResult) return isLifecycleMarker(record.result, depth + 1);
  }
  return false;
}

// A lifecycle marker is never useful output even when a harness wraps it in JSON.
export function isMcpLifecycleOutput(output: string | undefined): boolean {
  const trimmed = output?.trim();
  if (!trimmed) return true;
  if (QUOTED_LIFECYCLE_RE.test(trimmed)) return true;
  // Closed rows need only recognize small lifecycle envelopes. Reuse the output reader's
  // parsing bound; large results remain real output and are rendered only on disclosure.
  const value = parseJSONValue(output!) ?? output!;
  return isLifecycleMarker(value);
}
