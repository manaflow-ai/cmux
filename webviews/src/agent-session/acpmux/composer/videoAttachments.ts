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
import { useEffect, useLayoutEffect, useRef, useSyncExternalStore } from "react";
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
  const frames = (Array.isArray(raw.frames) ? raw.frames : []).flatMap((frame: unknown): VideoFrame[] => {
    const { atMs, data, scene } = (frame ?? {}) as { atMs?: unknown; data?: unknown; scene?: unknown };
    return typeof atMs === "number" && Number.isFinite(atMs) && atMs >= 0 && typeof data === "string" && data
      ? [{ atMs, data, ...(picked && scene === true ? { scene: true as const } : {}) }]
      : [];
  });
  return {
    durationMs: raw.durationMs,
    width: Math.round(raw.width),
    height: Math.round(raw.height),
    poster: raw.poster,
    frames: frames.slice(0, picked ? MAX_PICKED : MAX_FRAMES),
    ...(picked ? { picked: true as const } : {}),
  };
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
const listeners = new Set<() => void>();
function setBusy(kind: Kind, id: string, token: symbol, on: boolean) {
  const reading = busy[kind];
  if (on ? reading.get(id) === token : reading.get(id) !== token) return;
  const next = new Map(reading);
  if (on) next.set(id, token);
  else next.delete(id);
  busy = { ...busy, [kind]: next };
  for (const listener of listeners) listener();
}
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => listeners.delete(listener);
};
const busyNow = () => busy;

/// Whether chip `id`'s video is being read.
export function useVideoReading(id: string): boolean {
  return useSyncExternalStore(subscribe, busyNow, busyNow).info.has(id);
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
  for (const listener of listeners) listener();
}
const drawingNow = () => drawing;

/// Whether chip `id`'s poster is still on its way.
export function useVideoPosterLoading(id: string | undefined): boolean {
  const now = useSyncExternalStore(subscribe, drawingNow, drawingNow);
  return id !== undefined && now.has(id);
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
  scenes: ReadonlySet<number> = new Set(),
): VideoInfo {
  const raw = (answer as { frames?: unknown } | null | undefined)?.frames;
  // The host answers each frame at its decoded time, within SCENE_TOLERANCE_MS of the one asked.
  const startsScene = (atMs: number) => [...scenes].some((at) => Math.abs(at - atMs) <= SCENE_TOLERANCE_MS);
  const frames = (Array.isArray(raw) ? raw : []).flatMap((frame: unknown): VideoFrame[] => {
    const { atMs, data } = (frame ?? {}) as { atMs?: unknown; data?: unknown };
    return typeof atMs === "number" && Number.isFinite(atMs) && atMs >= 0 && typeof data === "string" && data
      ? [{ atMs, data, ...(startsScene(atMs) ? { scene: true as const } : {}) }]
      : [];
  });
  const fitted = fitFrames(frames.slice(0, MAX_PICKED));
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
export function useVideoInfo(
  attachments: readonly ComposerAttachment[],
  setAttachments: (update: (current: ComposerAttachment[]) => ComposerAttachment[]) => void,
  enabled: boolean,
): number {
  /// Chips asked (each object once; a re-added or video-less replacement is new and asked again),
  /// each answer's probes and picked scene times, answers whose frames and speech were asked (once
  /// each), when each chip's read started (frame and transcript waits end at its deadline), and this
  /// composer's reads out.
  const asked = useRef(new WeakSet<ComposerAttachment>());
  const picks = useRef(new WeakMap<VideoInfo, ReturnType<typeof pickFrameTimes>>());
  const framed = useRef(new WeakSet<VideoInfo>());
  const heard = useRef(new WeakSet<VideoInfo>());
  /// Poster answers whose key frames and probes follow (`more`), and those already asked.
  const partial = useRef(new WeakSet<VideoInfo>());
  const probed = useRef(new WeakSet<VideoInfo>());
  const since = useRef(new Map<string, number>());
  const out = useRef(new Map<symbol, Read>());
  const shown = useSyncExternalStore(subscribe, busyNow, busyNow);
  /// What is left of chip `id`'s deadline in ms: all of it for an unseen chip.
  const left = (id: string) => (since.current.get(id) ?? Date.now()) + VIDEO_INFO_DEADLINE_MS - Date.now();
  useEffect(() => {
    const reads = out.current;
    const requested = asked.current;
    const asking = framed.current;
    const listened = heard.current;
    const probing = probed.current;
    return () => {
      // Activity can tear down effects while keeping hook state. Retry only interrupted reads; a settled
      // response has left `reads` and stays marked asked.
      for (const [token, { kind, chip, video }] of reads) {
        if (!video) requested.delete(chip);
        else (kind === "frames" ? asking : kind === "probes" ? probing : listened).delete(video);
        drop(reads, token);
      }
    };
  }, []);
  // Before paint: a chip's read is out (tile in its loading look) in the chip's first frame, never one
  // frame of the square a failed read leaves.
  useLayoutEffect(() => {
    const reads = out.current;
    const staged = new Set(enabled ? attachments : []);
    for (const [token, read] of reads) {
      if (stillStaged(read, staged)) continue;
      drop(reads, token);
      // Asked again if it comes back (the chat back on this Mac).
      if (read.video)
        (read.kind === "frames" ? framed : read.kind === "probes" ? probed : heard).current.delete(read.video);
      else asked.current.delete(read.chip);
    }
    if (!enabled) return;
    for (const chip of attachments) {
      if (!isVideoAttachment(chip)) continue;
      const video = chip.video;
      // A chip that arrives with its video (rebuilt for Retry or Edit after reload) starts its deadline
      // now, so the send still waits for its speech.
      if (video && !since.current.has(chip.id)) since.current.set(chip.id, Date.now());
      if (video && partial.current.has(video) && !probed.current.has(video)) {
        // Poster is on the chip: ask its key frames and probes within what is left of its deadline.
        probed.current.add(video);
        const token = Symbol(chip.id);
        const wait = left(chip.id);
        const read: Read = { kind: "probes", chip, video };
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
            if (probes?.length) picks.current.set(next, pickFrameTimes(next.durationMs, probes));
            setAttachments((current) =>
              current.map((staged) =>
                staged.id === chip.id && staged.video === video ? { ...staged, video: next } : staged,
              ),
            );
          },
          // A refusal: the video goes with its poster only.
          () => drop(reads, token),
        );
      }
      const times = video ? picks.current.get(video) : undefined;
      if (video && times?.length && !video.picked && !framed.current.has(video)) {
        // Answer is on the chip: ask its picked frames within what is left of its deadline.
        framed.current.add(video);
        const token = Symbol(chip.id);
        const wait = left(chip.id);
        const read: Read = { kind: "frames", chip, video };
        if (wait > 0) {
          setBusy("frames", chip.id, token, true);
          read.deadline = setTimeout(() => settle(reads, token), wait);
        }
        reads.set(token, read);
        const scenes = new Set(times.filter((pick) => pick.scene).map((pick) => pick.atMs));
        void callChipHost("video.frames", { src: chip.path, times: times.map((pick) => pick.atMs) }).then(
          (answer) => {
            if (!reads.has(token)) return;
            drop(reads, token);
            const next = withPickedFrames(video, answer, scenes);
            if (next === video) return;
            setAttachments((current) =>
              current.map((staged) =>
                staged.id === chip.id && staged.video === video ? { ...staged, video: next } : staged,
              ),
            );
          },
          // An older host, or a refusal: the answer's own frames go.
          () => drop(reads, token),
        );
      }
      if (video) {
        if (!chip.transcript && !heard.current.has(answerOf(video))) listen(chip, answerOf(video));
        continue;
      }
      if (asked.current.has(chip)) continue;
      asked.current.add(chip);
      since.current.set(chip.id, Date.now());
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
            if ((answer as { more?: unknown } | null | undefined)?.more === true) partial.current.add(video);
            const probes = parseProbes(answer);
            if (probes?.length) picks.current.set(video, pickFrameTimes(video.durationMs, probes));
            setAttachments((current) =>
              current.includes(chip)
                ? current.map((staged) => (staged === chip ? { ...staged, video } : staged))
                : current,
            );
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
      heard.current.add(video);
      const token = Symbol(chip.id);
      const wait = left(chip.id);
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
          setAttachments((current) =>
            current.map((staged) =>
              staged.id === chip.id && staged.video && answerOf(staged.video) === video
                ? { ...staged, transcript }
                : staged,
            ),
          );
        },
        () => drop(reads, token),
      );
    }
  }, [attachments, setAttachments, enabled]);
  // Include reads the effect is about to start: on Activity reveal a parent's setup continuation can
  // send before that effect's store update renders, and a just-answered video is about to be heard.
  return attachments.filter((chip) => {
    if (
      shown.info.has(chip.id) ||
      shown.probes.has(chip.id) ||
      shown.frames.has(chip.id) ||
      shown.transcript.has(chip.id)
    )
      return true;
    if (!enabled || !isVideoAttachment(chip)) return false;
    if (!chip.video) return !asked.current.has(chip);
    if (left(chip.id) <= 0) return false;
    const framing =
      !chip.video.picked && Boolean(picks.current.get(chip.video)?.length) && !framed.current.has(chip.video);
    const hearing = !chip.transcript && !heard.current.has(answerOf(chip.video));
    const probing = partial.current.has(chip.video) && !probed.current.has(chip.video);
    return probing || framing || hearing;
  }).length;
}

// DEBUG-ONLY (never merged): times a granted local video through the page host as the tile's click does.
if (typeof window !== "undefined") {
  const run = async (round: number) => {
    const { loadPlayableMedia } = await import("../chips/replyMediaModel");
    const t0 = performance.now();
    const url = await loadPlayableMedia("/Users/cmux/cmuxclips/clip-b.mov");
    const t1 = performance.now();
    if (!url) {
      void fetch(`cmux-page://cmux.agent/__media/dbg-r${round}-nourl.mov`).catch(() => {});
      return;
    }
    const video = document.createElement("video");
    video.muted = true;
    video.preload = "auto";
    video.style.cssText = "position:fixed;left:0;top:0;width:320px;height:180px;z-index:99999";
    const done = new Promise<string>((resolve) => {
      video.addEventListener("loadeddata", () => resolve("frame"));
      video.addEventListener("error", () => resolve("error"));
      setTimeout(() => resolve("stall"), 16000);
    });
    video.src = url;
    document.body.appendChild(video);
    const how = await done;
    const t2 = performance.now();
    void fetch(
      `cmux-page://cmux.agent/__media/dbg-r${round}-${how}-url${Math.round(t1 - t0)}-frame${Math.round(t2 - t1)}.mov`,
    ).catch(() => {});
    video.remove();
  };
  setTimeout(() => void run(1), 8000);
  setTimeout(() => void run(2), 30000);
}
