import { useMemo, useState } from "react";
import { currentCloudPlan, useCloudTeams } from "../cloudMachines";
import { cloudOptionsForSend } from "./cloudOptionsModel";
import { teamDefaultSize } from "./defaultSize";
import type { CloudOptionsPick, CloudOptionsState } from "./types";

/// A new chat's Cloud options, held per chat (App.tsx, with its run mode and environment pick, as
/// chatCloudEnvironment.ts holds the environment): empty until the chat picks, and empty again when `chat` changes
/// (a chat starts here, or another new chat shows), so a pick never rides into a later chat's send. A send keeps the
/// pick: a failed start's Retry names the same team, size and snapshot.
export function useChatCloudOptions(chat: string): {
  pick: CloudOptionsPick;
  forSend(): ReturnType<typeof cloudOptionsForSend>;
} {
  const teams = useCloudTeams();
  const [held, setHeld] = useState<{ chat: string; value: CloudOptionsState }>({ chat, value: {} });
  const value = held.chat === chat ? held.value : EMPTY;
  // Another chat: back to nothing picked in this render, before anything reads the old chat's pick.
  if (held.chat !== chat) setHeld({ chat, value: {} });
  // The same pick object while the chat and its pick stay: the composer's run rows take it, and a new object each
  // render drew the composer again on every pane event.
  const pick = useMemo<CloudOptionsPick>(
    () => ({
      value,
      onChange: (patch) =>
        setHeld((current) => ({
          chat,
          value: mergeCloudOptions(current.chat === chat ? current.value : {}, patch),
        })),
    }),
    [chat, value],
  );
  const forSend = () => {
    const plan = currentCloudPlan();
    // No size picked: the team's own default (Make … the default), which the app does not know; its own it applies.
    const fallback = teamDefaultSize(value.team ?? teams.find((team) => team.active)?.id, plan);
    return cloudOptionsForSend(value, plan, teams, fallback.own ? fallback.size : undefined);
  };
  return { pick, forSend };
}

const EMPTY: CloudOptionsState = {};

/// `patch` over `value`; a field set to undefined is cleared (back to its default).
export function mergeCloudOptions(value: CloudOptionsState, patch: Partial<CloudOptionsState>): CloudOptionsState {
  const next: CloudOptionsState = { ...value, ...patch };
  for (const key of Object.keys(next) as (keyof CloudOptionsState)[]) if (next[key] === undefined) delete next[key];
  return next;
}
