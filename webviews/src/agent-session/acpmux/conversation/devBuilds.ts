// The dev build cards' live state, pushed by the app. Stub.
import type { DevBuildState } from "./devBuildCardModel";

export function setDevBuilds(_value: unknown): void {}
export function devBuild(_tag: string): DevBuildState | undefined {
  return undefined;
}
export function resetDevBuilds(): void {}
export function watchDevBuild(_tag: string): () => void {
  return () => {};
}
