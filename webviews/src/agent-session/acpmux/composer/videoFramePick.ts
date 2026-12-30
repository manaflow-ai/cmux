// Which moments of an attached video the agent sees (Leo, 2026-11-01: "i feel like cmux-next should
// give u better tools to deal with this kind of thing"). Four frames at even times missed what
// happened between them, so the host now also answers small gray probes of the video
// (`video.info`'s `probes`, AgentPaneVideoInfo.swift), this file picks the times from them, and the
// host decodes those frames large enough to read on-screen text (`video.frames`). The pick is plain
// logic, so it lives here and is tested on Linux. AVFoundation's decoding stays in the host.
//
// The pick: the opening frame, then each scene change (a probe that differs from the one before it
// in more than CUT of its cells), the largest first, never two closer than a share of the video;
// then the largest gaps left, filled at their middles, so a video with no cuts gets even spacing.

/// A probe: the video at `atMs` drawn as a small grid of gray cells (one byte each).
export type VideoProbe = { atMs: number; cells: Uint8Array };

/// A picked time, and whether a scene starts there.
export type FramePick = { atMs: number; scene: boolean };

/// The most frames a video gives the agent.
export const MAX_FRAMES = 16;
/// A cell counts as changed when its gray moved more than this (of 255).
const CELL_STEP = 24;
/// A probe starts a scene when more than this share of its cells changed.
const CUT = 0.3;

/// How many frames a video of `durationMs` gives: one a second up to 8, then one per two seconds
/// up to MAX_FRAMES (a 16 s clip: 8; a minute: 16; a 3 s clip: 3).
export function frameCount(durationMs: number): number {
  const seconds = durationMs / 1000;
  if (!Number.isFinite(seconds) || seconds <= 0) return 0;
  return Math.min(MAX_FRAMES, Math.max(Math.min(8, Math.ceil(seconds)), Math.round(seconds / 2)));
}

/// The share of cells that changed from `a` to `b` (0 for probes of different sizes).
export function change(a: Uint8Array, b: Uint8Array): number {
  const len = a.length;
  if (!len || len !== b.length) return 0;
  let changed = 0;
  for (let index = 0; index < len; index += 1) {
    const diff = a[index]! - b[index]!;
    if (diff > CELL_STEP || diff < -CELL_STEP) changed += 1;
  }
  return changed / len;
}

/// `count` even times over `durationMs`: the middle of each of `count` equal parts.
export function evenTimes(durationMs: number, count: number): number[] {
  if (!(durationMs > 0) || !(count > 0)) return [];
  const total = Math.floor(count);
  const out: number[] = [];
  for (let index = 0; index < total; index += 1) {
    out.push(Math.round((durationMs * (index + 0.5)) / count));
  }
  return out;
}

function minDistanceToPicks(picks: readonly FramePick[], atMs: number): number {
  let nearest = Infinity;
  for (let i = 0; i < picks.length; i += 1) {
    const dist = Math.abs(picks[i]!.atMs - atMs);
    if (dist < nearest) nearest = dist;
  }
  return nearest;
}

function isFarFromPicks(picks: readonly FramePick[], atMs: number, minGap: number): boolean {
  for (let i = 0; i < picks.length; i += 1) {
    if (Math.abs(picks[i]!.atMs - atMs) < minGap) return false;
  }
  return true;
}

/// The times to show a video of `durationMs` at, in order, from its `probes` (any order); even
/// times when there are fewer than two probes.
export function pickFrameTimes(
  durationMs: number,
  probes: readonly VideoProbe[],
  count = frameCount(durationMs),
): FramePick[] {
  const want = Math.min(count, MAX_FRAMES);
  if (!(durationMs > 0) || want <= 0) return [];
  const sorted: VideoProbe[] = [];
  let alreadySorted = true;
  let prevAt = -Infinity;
  for (let i = 0; i < probes.length; i += 1) {
    const probe = probes[i]!;
    if (probe.atMs >= 0 && probe.atMs <= durationMs && probe.cells.length > 0) {
      if (probe.atMs < prevAt) alreadySorted = false;
      prevAt = probe.atMs;
      sorted.push(probe);
    }
  }
  if (!alreadySorted) sorted.sort((a, b) => a.atMs - b.atMs);
  if (sorted.length < 2) {
    const even = evenTimes(durationMs, want);
    const out: FramePick[] = [];
    for (let i = 0; i < even.length; i += 1) out.push({ atMs: even[i]!, scene: false });
    return out;
  }
  const minGap = durationMs / (want * 2);
  // The opening frame, whatever the first probe's time.
  const picks: FramePick[] = [{ atMs: 0, scene: false }];
  const cuts: { atMs: number; score: number; tier: number }[] = [];
  for (let i = 1; i < sorted.length; i += 1) {
    const score = change(sorted[i - 1]!.cells, sorted[i]!.cells);
    if (score > CUT) {
      cuts.push({ atMs: sorted[i]!.atMs, score, tier: Math.round(score * 10) });
    }
  }
  // The largest cut next (scores within a tenth tie), of ties the farthest from what is picked, so
  // a video that flickers throughout is still seen throughout.
  while (picks.length < want && cuts.length > 0) {
    let best: { atMs: number; score: number; tier: number } | undefined;
    let bestNearest = -1;
    for (let i = 0; i < cuts.length; i += 1) {
      const cut = cuts[i]!;
      if (!isFarFromPicks(picks, cut.atMs, minGap)) continue;
      if (!best) {
        best = cut;
        bestNearest = -1;
      } else if (cut.tier > best.tier) {
        best = cut;
        bestNearest = -1;
      } else if (cut.tier === best.tier) {
        if (bestNearest < 0) bestNearest = minDistanceToPicks(picks, best.atMs);
        const cutNearest = minDistanceToPicks(picks, cut.atMs);
        if (cutNearest > bestNearest) {
          best = cut;
          bestNearest = cutNearest;
        }
      }
    }
    if (!best) break;
    picks.push({ atMs: best.atMs, scene: true });
  }
  // The largest gaps left (the video's ends included) get a frame at their middles.
  if (picks.length < want) {
    const pickTimes: number[] = [];
    const pickedSet = new Set<number>();
    for (let i = 0; i < picks.length; i += 1) {
      const t = picks[i]!.atMs;
      pickTimes.push(t);
      pickedSet.add(t);
    }
    if (pickTimes.length > 1) pickTimes.sort((a, b) => a - b);
    const times: number[] = [0];
    for (let i = 0; i < pickTimes.length; i += 1) times.push(pickTimes[i]!);
    times.push(durationMs);
    while (picks.length < want) {
      let widest = 0;
      let widestSpan = times[1]! - times[0]!;
      for (let index = 2; index < times.length; index += 1) {
        const span = times[index]! - times[index - 1]!;
        if (span > widestSpan) {
          widestSpan = span;
          widest = index - 1;
        }
      }
      const atMs = Math.round((times[widest]! + times[widest + 1]!) / 2);
      if (pickedSet.has(atMs)) break;
      pickedSet.add(atMs);
      picks.push({ atMs, scene: false });
      if (atMs >= times[widest]! && atMs <= times[widest + 1]!) {
        times.splice(widest + 1, 0, atMs);
      } else {
        let pos = times.length - 1;
        while (pos > 1 && times[pos - 1]! > atMs) pos -= 1;
        times.splice(pos, 0, atMs);
      }
    }
  }
  return picks.sort((a, b) => a.atMs - b.atMs);
}

/// The most base64 the frames of one video carry in a prompt: 16 frames of a 1280 px screen
/// recording (about 200 KB each) fit, and three such videos still fit the prompt's 12 MiB
/// (promptBudget.ts), which drops whole videos' frames past it.
export const FRAME_BYTES = 4 * 1024 * 1024;

/// `frames` within `budget` base64 characters: while over, the frame closest in time to its
/// neighbours goes (never the first), so what is left stays spread over the video.
export function fitFrames<Frame extends { atMs: number; data: string }>(
  frames: readonly Frame[],
  budget = FRAME_BYTES,
): Frame[] {
  const len = frames.length;
  if (len === 0) return [];
  if (len === 1) return frames[0]!.data.length <= budget ? [frames[0]!] : [];
  let alreadySorted = true;
  let total = frames[0]!.data.length;
  const kept: Frame[] = [frames[0]!];
  for (let i = 1; i < len; i += 1) {
    const frame = frames[i]!;
    if (frame.atMs < frames[i - 1]!.atMs) alreadySorted = false;
    total += frame.data.length;
    kept.push(frame);
  }
  if (!alreadySorted) kept.sort((a, b) => a.atMs - b.atMs);
  while (total > budget && kept.length > 1) {
    let drop = 1;
    let tightest = Infinity;
    for (let index = 1; index < kept.length; index += 1) {
      const before = kept[index]!.atMs - kept[index - 1]!.atMs;
      const after = index + 1 < kept.length ? kept[index + 1]!.atMs - kept[index]!.atMs : before;
      if (before + after < tightest) {
        tightest = before + after;
        drop = index;
      }
    }
    total -= kept[drop]!.data.length;
    kept.splice(drop, 1);
  }
  return total > budget ? [] : kept;
}

/// The probes of a `video.info` answer, checked: each `{atMs, cells}` with `cells` base64 of one
/// byte per cell, all of one size. Undefined for an answer without them (an older host).
export function parseProbes(value: unknown): VideoProbe[] | undefined {
  const raw = (value as { probes?: unknown } | null | undefined)?.probes;
  if (!Array.isArray(raw)) return undefined;
  const probes: VideoProbe[] = [];
  let expectedSize: number | undefined;
  for (let i = 0; i < raw.length; i += 1) {
    const probe = raw[i];
    if (probe == null) continue;
    const { atMs, cells } = probe as { atMs?: unknown; cells?: unknown };
    if (typeof atMs !== "number" || !Number.isFinite(atMs) || atMs < 0 || typeof cells !== "string") continue;
    let binary: string;
    try {
      binary = atob(cells);
    } catch {
      continue;
    }
    const len = binary.length;
    if (len === 0 || len > 4096) continue;
    if (expectedSize === undefined) {
      expectedSize = len;
    } else if (len !== expectedSize) {
      continue;
    }
    const bytes = new Uint8Array(len);
    for (let j = 0; j < len; j += 1) bytes[j] = binary.charCodeAt(j);
    probes.push({ atMs, cells: bytes });
    if (probes.length === 256) break;
  }
  return probes;
}
