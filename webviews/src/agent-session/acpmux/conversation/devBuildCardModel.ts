// A dev build link (the cmux hq opener's `http://127.0.0.1:17320/<tag>`) and its card's state.
// Stub: the card is not drawn yet.
export type DevBuildLink = { tag: string; url: string; label: string; pullRequest?: number };
export type DevBuildState = { status: string; button: string; progress?: number; busy: boolean; dot?: "ready" | "failed" };

export function devBuildTag(_raw: string): string | undefined {
  return undefined;
}

export function devBuildLink(_text: string): DevBuildLink | undefined {
  return undefined;
}

export function parseDevBuilds(_value: unknown): Map<string, DevBuildState | null> {
  return new Map();
}
