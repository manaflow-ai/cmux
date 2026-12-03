import { createContext } from "react";

/** A host-handled tap (`.opens(...)`): a recent chat by its chat key, or a Recently Closed item. */
export type SceneOpenTarget = { chat: string } | { closed: string };
/** The embedding host handles `.opens(...)` taps where it has cmux's native path. */
export type SceneHost = { open?(target: SceneOpenTarget): void };

/** A node's `opens` prop, when it names one chat or one closed item. */
export function sceneOpenTarget(value: unknown): SceneOpenTarget | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { chat, closed } = value as Record<string, unknown>;
  if (typeof chat === "string" && chat) return { chat };
  if (typeof closed === "string" && closed) return { closed };
  return undefined;
}
export const SceneHostContext = createContext<SceneHost | undefined>(undefined);
