import { callChipHost } from "../chips/host";

/// Faces the header shows before "+N".
export const PRESENCE_STACK = 3;

/// Bounds on cached host-inlined avatar data URLs (count and total UTF-16 chars, ~16 MiB max)
/// so long multi-participant sessions never pin unbounded base64 image strings.
export const MAX_INLINED_FACES = 128;
export const MAX_INLINED_FACE_CHARS = 8_000_000;

/// An https picture the page could not load itself, as the host loaded it (`data:`), or null when the
/// host would not, in LRU order (oldest first).
const inlined = new Map<string, string | null>();
let inlinedChars = 0;
const inlining = new Map<string, Promise<string | null>>();

function rememberInlined(src: string, shown: string | null): void {
  if (shown && shown.length > MAX_INLINED_FACE_CHARS) return;
  const prev = inlined.get(src);
  if (prev !== undefined) {
    inlined.delete(src);
    if (prev) inlinedChars -= prev.length;
  }
  inlined.set(src, shown);
  if (shown) inlinedChars += shown.length;
  while (inlined.size > 1 && (inlined.size > MAX_INLINED_FACES || inlinedChars > MAX_INLINED_FACE_CHARS)) {
    const [oldestSrc, oldestVal] = inlined.entries().next().value!;
    inlined.delete(oldestSrc);
    if (oldestVal) inlinedChars -= oldestVal.length;
  }
}

/// Reads an already-cached inlined avatar (`data:` URL or null) without triggering a fetch or side effect.
export function peekInlinedFaceImage(src: string): string | null | undefined {
  return inlined.get(src);
}

/// Asks the host for an https picture as an inline image (the chip host's `image.load`, `auto`: the
/// host applies the person's remote-image setting and spends no click). A page without a host (the
/// guest page) answers nothing.
export function inlineFaceImage(src: string): Promise<string | null> {
  const known = inlined.get(src);
  if (known !== undefined) {
    inlined.delete(src);
    inlined.set(src, known);
    return Promise.resolve(known);
  }
  let asked = inlining.get(src);
  if (!asked) {
    asked = callChipHost("image.load", { src, auto: true })
      .then((reply) => {
        const data = (reply as { src?: unknown } | undefined)?.src;
        const shown = typeof data === "string" && data.startsWith("data:image/") ? data : null;
        rememberInlined(src, shown);
        return shown;
      })
      .finally(() => {
        inlining.delete(src);
      });
    inlining.set(src, asked);
  }
  return asked;
}

/// Current occupancy of the inlined avatar cache, for tests.
export function inlinedFacesStats(): { entries: number; chars: number } {
  return { entries: inlined.size, chars: inlinedChars };
}

/// Clears the inlined avatar cache (tests).
export function resetInlinedFacesForTest(): void {
  inlined.clear();
  inlinedChars = 0;
  inlining.clear();
}
