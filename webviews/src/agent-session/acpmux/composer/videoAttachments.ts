// An attached video's poster, length and key frames (Leo, 2026-10-25: "also why dont we have
// previews of videos we should"). The page cannot decode video (CSP plays no local file; reading
// bytes froze the composer), so the host reads it with AVFoundation off its main thread
// (`video.info`, AgentPaneVideoInfo.swift), only for a known path in a chat on this Mac. The answer
// goes on the chip (`ComposerAttachment.video`): the tile draws poster and length, and the key frames
// go to the prompt (videoPrompt.ts). No send waits for a read (Leo, 2026-11-10: "it's 99% of the
// time fine for it to just to be a path and stuff, so idk why it's so slow"): a chip sent before its
// read answered, or whose read failed, goes as its path alone, in the box its header gave
// (videoShape.ts). useVideoInfo answers the count of reads out within VIDEO_INFO_DEADLINE_MS.
//
// Frames the agent sees (Leo, 2026-11-01: "i feel like cmux-next should give u better tools
// to deal with this kind of thing"): the answer's probes pick times (videoFramePick.ts: scene
// changes, even spacing between) and the host decodes them at 1280 px (`video.frames`). They
// replace the answer's four even frames within the same deadline; past it, or from an older host,
// the four stay.
import { useCallback, useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import type { ComposerAttachment } from "../attachments";
import { callChipHost } from "../chips/host";
import { parseVideoTranscript } from "./videoTranscript";
import { fitFrames, MAX_FRAMES as MAX_PICKED, parseProbes, pickFrameTimes } from "./videoFramePick";

/// One frame for the agent: time, base64 JPEG, and whether a scene starts there.
export type VideoFrame = { atMs: number; data: string; scene?: true };

/// The host's answer for a video (AgentPaneVideoInfo.Info). `poster` is a JPEG `data:` URL of at
/// most 320 px; `frames` are base64 JPEGs of at most 1024 px with times, until the picked frames
/// (`video.frames`, 1280 px) replace them (`picked`).
export type VideoInfo = {
  durationMs: number;
  width: number;
  height: number;
  poster: string;
  frames: VideoFrame[];
  picked?: true;
};

/// The movies the host reads (AgentPaneReplyPaths.videoExtensions).
const VIDEO_PATH = /\.(mov|mp4|m4v)$/i;
/// Most of the answer's own frames a chip keeps, whatever the host says.
const MAX_FRAMES = 8;
/// How long a send waits for a video's read before going without frames.
export const VIDEO_INFO_DEADLINE_MS = 5_000;

/// Whether `attachment` is a video sent as its path: a link chip whose name is a movie's. The +
/// menu's chooser gives no type, so the name decides.
export function isVideoAttachment(attachment: ComposerAttachment): attachment is ComposerAttachment & { path: string } {
  return attachment.kind === "link" && typeof attachment.path === "string" && isVideoName(attachment.path);
}

/// Whether `name` is a movie the host reads: a loading or failed chip still gets the video tile's
/// square, not a file chip's name strip.
export function isVideoName(name: string): boolean {
  return VIDEO_PATH.test(name);
}

const positive = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value) && value > 0;

/// Checks the host's `video.info` answer (or a chip's video carried with a sent prompt, picked
/// frames and scene marks kept); undefined otherwise (refusal, older host).
export function parseVideoInfo(value: unknown): VideoInfo | undefined {
  const raw = value as Partial<Record<keyof VideoInfo, unknown>> | null | undefined;
  if (!raw || !positive(raw.durationMs) || !positive(raw.width) || !positive(raw.height)) return undefined;
  if (typeof raw.poster !== "string" || !raw.poster.startsWith("data:image/jpeg;base64,")) return undefined;
  const picked = raw.picked === true;
  const maxFrames = picked ? MAX_PICKED : MAX_FRAMES;
  const frames: VideoFrame[] = [];
  if (Array.isArray(raw.frames)) {
    for (let i = 0; i < raw.frames.length && frames.length < maxFrames; i += 1) {
      const frame = raw.frames[i];
      if (!frame || typeof frame !== "object") continue;
      const { atMs, data, scene } = frame as { atMs?: unknown; data?: unknown; scene?: unknown };
      if (typeof atMs === "number" && Number.isFinite(atMs) && atMs >= 0 && typeof data === "string" && data) {
        frames.push(picked && scene === true ? { atMs, data, scene: true as const } : { atMs, data });
      }
    }
  }
  const info: VideoInfo = {
    durationMs: raw.durationMs,
    width: Math.round(raw.width),
    height: Math.round(raw.height),
    poster: raw.poster,
    frames,
  };
  if (picked) info.picked = true;
  return info;
}

/// Reads out now, by chip id (one token per read), so a chip draws its busy tile wherever it shows;
/// a read ending clears only its own token. `info` is the video's read (tile spins until the poster
/// comes); `probes` the key frames and probes after it (`video.probes`, when the answer says `more`);
/// `frames` the picked frames (`video.frames`); `transcript` the speech (`video.transcript`,
/// videoTranscript.ts). The send waits for these too, but they draw nothing.
type Kind = "info" | "probes" | "frames" | "transcript";
let busy: Readonly<Record<Kind, ReadonlyMap<string, symbol>>> = {
  info: new Map(),
  frames: new Map(),
  transcript: new Map(),
  probes: new Map(),
};
const EMPTY_SCENES: ReadonlySet<number> = new Set();
const EMPTY_ATTACHMENTS: readonly ComposerAttachment[] = [];
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

function setBusy(kind: Kind, id: string, token: symbol, on: boolean) {
  const reading = busy[kind];
  if (on ? reading.get(id) === token : reading.get(id) !== token) return;
  const next = new Map(reading);
  if (on) next.set(id, token);
  else next.delete(id);
  busy = { ...busy, [kind]: next };
  notifyListeners();
}
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const busyNow = () => busy;

/// Whether chip `id`'s video is being read.
export function useVideoReading(id: string): boolean {
  const getSnapshot = useCallback(() => busy.info.has(id), [id]);
  return useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
}

/// Chips whose poster is still coming, by chip id (one token per read): from the read's start to its
/// answer or refusal, past the send's deadline too, since a late answer still draws. The tile shows
/// one loading look throughout (VideoAttachmentTile.tsx), never a neutral square between (Leo,
/// 2026-11-08: "it is bad that there are 2+ loading states it goes from themed opaque (which is
/// frequently ugly) into unthemed then to loaded").
let drawing: ReadonlyMap<string, symbol> = new Map();
function setDrawing(id: string, token: symbol, on: boolean) {
  if (on ? drawing.get(id) === token : drawing.get(id) !== token) return;
  const next = new Map(drawing);
  if (on) next.set(id, token);
  else next.delete(id);
  drawing = next;
  notifyListeners();
}
/// Whether chip `id`'s poster is still on its way.
export function useVideoPosterLoading(id: string | undefined): boolean {
  const getSnapshot = useCallback(() => id !== undefined && drawing.has(id), [id]);
  return useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
}

/// A read out now: the chip object it was asked for (the answer goes on that chip only; picked
/// frames and transcript on the chip holding `video`), and its deadline while the send waits.
type Read = {
  kind: Kind;
  chip: ComposerAttachment & { path: string };
  video?: VideoInfo;
  deadline?: ReturnType<typeof setTimeout>;
};

/// The send stops waiting for read `token`; a later answer may still land.
function settle(reads: Map<symbol, Read>, token: symbol) {
  const read = reads.get(token);
  if (!read?.deadline) return;
  clearTimeout(read.deadline);
  read.deadline = undefined;
  setBusy(read.kind, read.chip.id, token, false);
}

/// Read `token` is over: its answer, whenever it comes, goes nowhere.
function drop(reads: Map<symbol, Read>, token: symbol) {
  const read = reads.get(token);
  settle(reads, token);
  if (read?.kind === "info") setDrawing(read.chip.id, token, false);
  reads.delete(token);
}

/// The host's answer a chip's video came from: a video with picked frames is still that answer, so
/// a transcript asked of it is neither dropped nor asked twice.
const pickedFrom = new WeakMap<VideoInfo, VideoInfo>();
export function answerOf(video: VideoInfo): VideoInfo {
  return pickedFrom.get(video) ?? video;
}

/// How far a decoded frame's time may be from the time asked (AgentPaneVideoInfo.pickedTolerance).
const SCENE_TOLERANCE_MS = 100;

/// The answer with its frames replaced by `picked` (decoded at the page's times, scene starts
/// marked); the answer itself when none came.
export function withPickedFrames(
  video: VideoInfo,
  answer: unknown,
  scenes: ReadonlySet<number> = EMPTY_SCENES,
): VideoInfo {
  const raw = (answer as { frames?: unknown } | null | undefined)?.frames;
  const frames: VideoFrame[] = [];
  if (Array.isArray(raw)) {
    for (let i = 0; i < raw.length && frames.length < MAX_PICKED; i += 1) {
      const frame = raw[i];
      if (!frame || typeof frame !== "object") continue;
      const { atMs, data } = frame as { atMs?: unknown; data?: unknown };
      if (typeof atMs === "number" && Number.isFinite(atMs) && atMs >= 0 && typeof data === "string" && data) {
        // The host answers each frame at its decoded time, within SCENE_TOLERANCE_MS of the one asked.
        let isScene = false;
        for (const at of scenes) {
          if (Math.abs(at - atMs) <= SCENE_TOLERANCE_MS) {
            isScene = true;
            break;
          }
        }
        frames.push(isScene ? { atMs, data, scene: true as const } : { atMs, data });
      }
    }
  }
  const fitted = fitFrames(frames);
  if (!fitted.length) return video;
  const next: VideoInfo = { ...video, frames: fitted, picked: true };
  pickedFrom.set(next, answerOf(video));
  return next;
}

/// The poster's answer (`video.info` with `more`) plus the key frames that follow (`video.probes`);
/// still that answer for a transcript. The answer itself when none came.
export function withKeyFrames(video: VideoInfo, answer: unknown): VideoInfo {
  const raw = (answer as { frames?: unknown } | null | undefined)?.frames;
  const next = parseVideoInfo({ ...video, picked: undefined, frames: raw });
  if (!next?.frames.length) return video;
  pickedFrom.set(next, answerOf(video));
  return next;
}

/// Whether read `read` may still land: its chip (for picked frames or transcript, the chip holding
/// the answer, or that video) is staged.
function stillStaged(read: Read, staged: ReadonlySet<ComposerAttachment>) {
  if (read.kind === "info") return staged.has(read.chip);
  for (const chip of staged)
    if (chip.id === read.chip.id && chip.video && (chip.video === read.video || answerOf(chip.video) === read.video))
      return true;
  return false;
}

/// Reads the video of each staged video chip lacking one, while `enabled` (chat on this Mac), and
/// puts it on the chip; then the frames picked from its probes (`video.frames`) replace the answer's,
/// and the speech goes on as `transcript` (`video.transcript`). Answers how many staged chips are
/// still being read, for the send's wait (useSendWhenAttached): frames and transcript are waited for
/// only within VIDEO_INFO_DEADLINE_MS of attach; later ones still land on an unsent chip. An answer
/// lands only on the chip object it was asked for, while staged and the chat on this Mac: removing
/// the chip (or re-adding it as a new object), the chat turning remote, another chat's chips, or
/// unmounting ends it; a refusal or the deadline ends the wait.
function createVideoInfoTracker() {
  const asked = new WeakSet<ComposerAttachment>();
  const picks = new WeakMap<VideoInfo, ReturnType<typeof pickFrameTimes>>();
  const framed = new WeakSet<VideoInfo>();
  const heard = new WeakSet<VideoInfo>();
  const partial = new WeakSet<VideoInfo>();
  const probed = new WeakSet<VideoInfo>();
  const since = new Map<string, number>();
  const left = (id: string) => (since.get(id) ?? Date.now()) + VIDEO_INFO_DEADLINE_MS - Date.now();
  return {
    asked,
    picks,
    framed,
    heard,
    partial,
    probed,
    since,
    left,
    countPending(
      attachments: readonly ComposerAttachment[],
      enabled: boolean,
      shown: ReturnType<typeof busyNow>,
    ): number {
      let pendingCount = 0;
      for (let i = 0; i < attachments.length; i += 1) {
        const chip = attachments[i]!;
        if (
          shown.info.has(chip.id) ||
          shown.probes.has(chip.id) ||
          shown.frames.has(chip.id) ||
          shown.transcript.has(chip.id)
        ) {
          pendingCount += 1;
          continue;
        }
        if (!enabled || !isVideoAttachment(chip)) continue;
        if (!chip.video) {
          if (!asked.has(chip)) pendingCount += 1;
          continue;
        }
        if (left(chip.id) <= 0) continue;
        const framing = !chip.video.picked && Boolean(picks.get(chip.video)?.length) && !framed.has(chip.video);
        const hearing = !chip.transcript && !heard.has(answerOf(chip.video));
        const probing = partial.has(chip.video) && !probed.has(chip.video);
        if (probing || framing || hearing) pendingCount += 1;
      }
      return pendingCount;
    },
  };
}

export function useVideoInfo(
  attachments: readonly ComposerAttachment[],
  setAttachments: (update: (current: ComposerAttachment[]) => ComposerAttachment[]) => void,
  enabled: boolean,
): number {
  /// Chips asked (each object once; a re-added or video-less replacement is new and asked again),
  /// each answer's probes and picked scene times, answers whose frames and speech were asked (once
  /// each), when each chip's read started (frame and transcript waits end at its deadline), and this
  /// composer's reads out.
  const [tracker] = useState(createVideoInfoTracker);
  const out = useRef<Map<symbol, Read> | null>(null);
  const shown = useSyncExternalStore(subscribe, busyNow, busyNow);
  useEffect(() => {
    return () => {
      const reads = out.current;
      if (!reads || reads.size === 0) return;
      // Activity can tear down effects while keeping hook state. Retry only interrupted reads; a settled
      // response has left `reads` and stays marked asked.
      for (const [token, read] of reads) {
        const { kind, chip, video } = read;
        if (!video) tracker.asked.delete(chip);
        else (kind === "frames" ? tracker.framed : kind === "probes" ? tracker.probed : tracker.heard).delete(video);
        drop(reads, token);
      }
    };
  }, [tracker]);
  // Before paint: a chip's read is out (tile in its loading look) in the chip's first frame, never one
  // frame of the square a failed read leaves.
  useLayoutEffect(() => {
    const existingReads = out.current;
    if (existingReads && existingReads.size > 0) {
      const staged = new Set(enabled ? attachments : EMPTY_ATTACHMENTS);
      for (const [token, read] of existingReads) {
        if (stillStaged(read, staged)) continue;
        drop(existingReads, token);
        // Asked again if it comes back (the chat back on this Mac).
        if (read.video)
          (read.kind === "frames" ? tracker.framed : read.kind === "probes" ? tracker.probed : tracker.heard).delete(
            read.video,
          );
        else tracker.asked.delete(read.chip);
      }
    }
    if (!enabled || attachments.length === 0) return;
    const getReads = () => {
      if (!out.current) out.current = new Map<symbol, Read>();
      return out.current;
    };
    for (let i = 0; i < attachments.length; i += 1) {
      const chip = attachments[i]!;
      if (!isVideoAttachment(chip)) continue;
      const video = chip.video;
      // A chip that arrives with its video (rebuilt for Retry or Edit after reload) starts its deadline
      // now, so the send still waits for its speech.
      if (video && !tracker.since.has(chip.id)) tracker.since.set(chip.id, Date.now());
      if (video && tracker.partial.has(video) && !tracker.probed.has(video)) {
        // Poster is on the chip: ask its key frames and probes within what is left of its deadline.
        tracker.probed.add(video);
        const token = Symbol(chip.id);
        const wait = tracker.left(chip.id);
        const read: Read = { kind: "probes", chip, video };
        const reads = getReads();
        if (wait > 0) {
          setBusy("probes", chip.id, token, true);
          read.deadline = setTimeout(() => settle(reads, token), wait);
        }
        reads.set(token, read);
        void callChipHost("video.probes", { src: chip.path }).then(
          (answer) => {
            if (!reads.has(token)) return;
            drop(reads, token);
            const next = withKeyFrames(video, answer);
            if (next === video) return;
            const probes = parseProbes(answer);
            if (probes?.length) tracker.picks.set(next, pickFrameTimes(next.durationMs, probes));
            setAttachments((current) => {
              let updated: ComposerAttachment[] | undefined;
              for (let j = 0; j < current.length; j += 1) {
                const staged = current[j]!;
                if (staged.id === chip.id && staged.video === video) {
                  if (!updated) updated = current.slice();
                  updated[j] = { ...staged, video: next };
                }
              }
              return updated ?? current;
            });
          },
          // A refusal: the video goes with its poster only.
          () => drop(reads, token),
        );
      }
      const times = video ? tracker.picks.get(video) : undefined;
      if (video && times?.length && !video.picked && !tracker.framed.has(video)) {
        // Answer is on the chip: ask its picked frames within what is left of its deadline.
        tracker.framed.add(video);
        const token = Symbol(chip.id);
        const wait = tracker.left(chip.id);
        const read: Read = { kind: "frames", chip, video };
        const reads = getReads();
        if (wait > 0) {
          setBusy("frames", chip.id, token, true);
          read.deadline = setTimeout(() => settle(reads, token), wait);
        }
        reads.set(token, read);
        const scenes = new Set<number>();
        const frameTimes: number[] = [];
        for (let tIdx = 0; tIdx < times.length; tIdx += 1) {
          const pick = times[tIdx]!;
          frameTimes.push(pick.atMs);
          if (pick.scene) scenes.add(pick.atMs);
        }
        void callChipHost("video.frames", { src: chip.path, times: frameTimes }).then(
          (answer) => {
            if (!reads.has(token)) return;
            drop(reads, token);
            const next = withPickedFrames(video, answer, scenes);
            if (next === video) return;
            setAttachments((current) => {
              let updated: ComposerAttachment[] | undefined;
              for (let j = 0; j < current.length; j += 1) {
                const staged = current[j]!;
                if (staged.id === chip.id && staged.video === video) {
                  if (!updated) updated = current.slice();
                  updated[j] = { ...staged, video: next };
                }
              }
              return updated ?? current;
            });
          },
          // An older host, or a refusal: the answer's own frames go.
          () => drop(reads, token),
        );
      }
      if (video) {
        if (!chip.transcript && !tracker.heard.has(answerOf(video))) listen(chip, answerOf(video));
        continue;
      }
      if (tracker.asked.has(chip)) continue;
      tracker.asked.add(chip);
      tracker.since.set(chip.id, Date.now());
      const reads = getReads();
      const token = Symbol(chip.id);
      setBusy("info", chip.id, token, true);
      setDrawing(chip.id, token, true);
      // The send waits no longer than this; a late answer still draws the poster.
      reads.set(token, {
        kind: "info",
        chip,
        deadline: setTimeout(() => settle(reads, token), VIDEO_INFO_DEADLINE_MS),
      });
      void callChipHost("video.info", { src: chip.path }).then(
        (answer) => {
          if (!reads.has(token)) return;
          const video = parseVideoInfo(answer);
          if (video) {
            // Poster first; key frames and probes follow (`video.probes`).
            if ((answer as { more?: unknown } | null | undefined)?.more === true) tracker.partial.add(video);
            const probes = parseProbes(answer);
            if (probes?.length) tracker.picks.set(video, pickFrameTimes(video.durationMs, probes));
            setAttachments((current) => {
              const idx = current.indexOf(chip);
              if (idx < 0) return current;
              const updated = current.slice();
              updated[idx] = { ...chip, video };
              return updated;
            });
          }
          // Same task as the poster landing: the tile goes loading to poster in one render, never via the square.
          drop(reads, token);
        },
        () => {
          // A host refusal leaves a file chip. Finish the read now so Stop/Send and the spinner skip the
          // deadline, and handle the rejected native request.
          drop(reads, token);
        },
      );
    }
    /// Asks for the speech in `chip`'s video; the send waits until the video's deadline.
    function listen(chip: ComposerAttachment & { path: string }, video: VideoInfo) {
      const reads = getReads();
      tracker.heard.add(video);
      const token = Symbol(chip.id);
      const wait = tracker.left(chip.id);
      const read: Read = { kind: "transcript", chip, video };
      if (wait > 0) {
        setBusy("transcript", chip.id, token, true);
        read.deadline = setTimeout(() => settle(reads, token), wait);
      }
      reads.set(token, read);
      void callChipHost("video.transcript", { src: chip.path }).then(
        (answer) => {
          if (!reads.has(token)) return;
          drop(reads, token);
          const transcript = parseVideoTranscript(answer);
          if (!transcript) return;
          setAttachments((current) => {
            let updated: ComposerAttachment[] | undefined;
            for (let j = 0; j < current.length; j += 1) {
              const staged = current[j]!;
              if (staged.id === chip.id && staged.video && answerOf(staged.video) === video) {
                if (!updated) updated = current.slice();
                updated[j] = { ...staged, transcript };
              }
            }
            return updated ?? current;
          });
        },
        () => drop(reads, token),
      );
    }
  }, [attachments, setAttachments, enabled, tracker]);
  // Include reads the effect is about to start: on Activity reveal a parent's setup continuation can
  // send before that effect's store update renders, and a just-answered video is about to be heard.
  return tracker.countPending(attachments, enabled, shown);
}
