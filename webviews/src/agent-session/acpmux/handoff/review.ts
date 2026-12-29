import { utf8Encoder } from "../../../ui/utf8";
import type { Enforcement } from "./protocol";
import { formatHandoff, handoffStrings, type HandoffStrings } from "./strings";
export type HandoffReviewInput = {
  capsule: string;
  checkpoint: { reference: string; confirmed: boolean };
  approvedMemoryReferences: string[];
  revision?: number;
};
const reviewUtf8 = utf8Encoder;

function hasControlCharacters(value: string): boolean {
  for (let index = 0; index < value.length; index += 1) {
    const code = value.charCodeAt(index);
    if (code < 32 || code === 127) return true;
  }
  return false;
}

function parseMemoryReferences(memoryReferences: string): string[] {
  const seen = new Set<string>();
  const references: string[] = [];
  const len = memoryReferences.length;
  let lineStart = 0;
  for (let i = 0; i <= len; i += 1) {
    if (i < len && memoryReferences.charCodeAt(i) !== 10) continue;
    let lineEnd = i;
    if (lineEnd > lineStart && memoryReferences.charCodeAt(lineEnd - 1) === 13) lineEnd -= 1;
    const trimmed = memoryReferences.slice(lineStart, lineEnd).trim();
    lineStart = i + 1;
    if (!trimmed || seen.has(trimmed)) continue;
    seen.add(trimmed);
    references.push(trimmed);
  }
  return references;
}

export function reviewedContinuation(
  capsule: string,
  checkpointReference: string,
  checkpointConfirmed: boolean,
  memoryReferences: string,
  maxBytes = 65536,
  strings: HandoffStrings = handoffStrings(),
): HandoffReviewInput {
  const reference = checkpointReference.trim();
  if (!capsule.trim()) throw new Error(strings.reviewContext);
  if (capsule.length > maxBytes || (capsule.length * 3 > maxBytes && reviewUtf8.encode(capsule).byteLength > maxBytes))
    throw new Error(formatHandoff(strings.tooLarge, String(maxBytes)));
  if (!reference || !checkpointConfirmed) throw new Error(strings.saveCheckpoint);
  if (reference.length > 2048 || hasControlCharacters(reference)) throw new Error(strings.checkpointSingle);
  const references = parseMemoryReferences(memoryReferences);
  if (references.length > 32) throw new Error(strings.memoryLimit);
  for (let i = 0; i < references.length; i += 1) {
    const item = references[i]!;
    if (item.length > 2048 || hasControlCharacters(item)) throw new Error(strings.memoryLimit);
  }
  return { capsule, checkpoint: { reference, confirmed: true }, approvedMemoryReferences: references };
}

export function sessionEnforcement(value: unknown): Enforcement | undefined {
  if (!value || typeof value !== "object") return undefined;
  const report = value as Record<string, unknown>;
  return report.label === "native_policy" &&
    report.isolation === "unverified" &&
    typeof report.policy === "string" &&
    !!report.policy.trim() &&
    (report.detail === null || typeof report.detail === "string")
    ? (report as Enforcement)
    : undefined;
}
