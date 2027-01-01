// Retry's model menu (RetryModelMenu.tsx): a harness's models in the composer model menu's order
// (Leo 2026-10-20: "why is this still unstyled", the list showed Opus 5.5, Sonnet 5.5 and Haiku 5.5
// twice and every old release in one column). The harness's reported menu comes
// first, else each family's newest; every other model folds under More models (relevantModels.ts),
// as the composer's picker folds them. A model the harness offers twice is one row: the same id,
// the alias the harness named as a release beside that release (`release`, modelCatalogData.ts
// foldAliases), or two rows of the same name. What a bare alias runs is never guessed: only the
// harness says it (Claude Code's `haiku` changes with its version).
import { relevantModelSections } from "../relevantModels";

/** A model Retry can move the chat to; `release` names the release an alias runs, when known. */
export type RetryModel = { id: string; name: string; release?: string; family?: string; unavailable?: string };

/** The rows shown at once (`latest`) and the ones folded under More models (`more`), each in order. */
export type RetrySections = { latest: RetryModel[]; more: RetryModel[] };

const CLAUDE_PREFIX_RE = /^claude\s+/i;
const WS_RUN_RE = /\s+/g;

/** "Claude Opus 5.5" and "Opus 5.5" are one name. */
const nameKey = (name: string) => name.replace(CLAUDE_PREFIX_RE, "").replace(WS_RUN_RE, " ").trim().toLowerCase();

/** Each model once, in list order. Of two rows for the same model the first stays, unless the second
 *  is `current`, so the model the chat runs is always the checked row. */
export function uniqueRetryModels(models: readonly RetryModel[], current: string | undefined): RetryModel[] {
  const kept: RetryModel[] = [];
  const byId = new Map<string, number>();
  const byRelease = new Map<string, number>();
  const byName = new Map<string, number>();
  const keptKeys: Array<{ id: string; release: string; name: string }> = [];

  for (let m = 0; m < models.length; m += 1) {
    const model = models[m]!;
    const release = model.release ?? model.id;
    const name = nameKey(model.name);
    let index = -1;
    const i1 = byId.get(model.id);
    if (i1 !== undefined) index = i1;
    const i2 = byRelease.get(release);
    if (i2 !== undefined && (index < 0 || i2 < index)) index = i2;
    const i3 = byName.get(name);
    if (i3 !== undefined && (index < 0 || i3 < index)) index = i3;

    if (index < 0) {
      const slot = kept.length;
      kept.push(model);
      keptKeys.push({ id: model.id, release, name });
      byId.set(model.id, slot);
      byRelease.set(release, slot);
      byName.set(name, slot);
    } else if (model.id === current && kept[index]!.id !== current) {
      const prev = keptKeys[index]!;
      if (byId.get(prev.id) === index) byId.delete(prev.id);
      if (byRelease.get(prev.release) === index) byRelease.delete(prev.release);
      if (byName.get(prev.name) === index) byName.delete(prev.name);
      kept[index] = model;
      keptKeys[index] = { id: model.id, release, name };
      const curId = byId.get(model.id);
      if (curId === undefined || curId > index) byId.set(model.id, index);
      const curRel = byRelease.get(release);
      if (curRel === undefined || curRel > index) byRelease.set(release, index);
      const curName = byName.get(name);
      if (curName === undefined || curName > index) byName.set(name, index);
    }
  }
  return kept;
}

/**
 * Splits `models` into the rows shown at once and the ones under More models, one row per model.
 * `top` is the same harness-reported menu the composer uses. Without a report, both menus
 * show the newest available family members. With a report the running model keeps its row; without
 * one a running older model stays under More models.
 */
export function retryModelSections(
  models: readonly RetryModel[],
  current: string | undefined,
  _harness = "",
  top?: readonly string[],
): RetrySections {
  const hasCurrent = typeof current === "string" && current.length > 0;
  const available: RetryModel[] = [];
  for (let i = 0; i < models.length; i += 1) {
    const model = models[i]!;
    if (!model.unavailable || (hasCurrent && (model.id === current || model.release === current))) {
      available.push(model);
    }
  }
  const unique = uniqueRetryModels(available, current);
  // A running model can be temporarily unavailable to the probe while still being the only
  // valid checked choice for this turn. Treat just that row as available for grouping; App.tsx
  // filters unavailable alternatives before constructing this list.
  let clonedCurrent = false;
  let currentIdCount = 0;
  for (let i = 0; i < unique.length; i += 1) {
    const model = unique[i]!;
    if (model.id === current) currentIdCount += 1;
    if (hasCurrent && (model.id === current || model.release === current) && model.unavailable) clonedCurrent = true;
  }
  let candidates: RetryModel[] = unique;
  if (clonedCurrent) {
    candidates = [];
    for (let i = 0; i < unique.length; i += 1) {
      const model = unique[i]!;
      candidates.push(
        hasCurrent && (model.id === current || model.release === current) && model.unavailable
          ? { ...model, unavailable: undefined }
          : model,
      );
    }
  }
  // A deduplicated row still represents each provider/alias identity the harness reported.
  let mappedTop: string[] | undefined;
  if (top) {
    const availByIdOrRelease = new Map<string, RetryModel>();
    for (const model of available) {
      if (!availByIdOrRelease.has(model.id)) availByIdOrRelease.set(model.id, model);
      if (model.release !== undefined && !availByIdOrRelease.has(model.release)) {
        availByIdOrRelease.set(model.release, model);
      }
    }
    const uniqueById = new Map<string, number>();
    const uniqueByRelease = new Map<string, number>();
    const uniqueByName = new Map<string, number>();
    for (let i = 0; i < unique.length; i += 1) {
      const model = unique[i]!;
      const rel = model.release ?? model.id;
      const key = nameKey(model.name);
      if (!uniqueById.has(model.id)) uniqueById.set(model.id, i);
      if (!uniqueByRelease.has(rel)) uniqueByRelease.set(rel, i);
      if (!uniqueByName.has(key)) uniqueByName.set(key, i);
    }
    mappedTop = [];
    for (const id of top) {
      const reported = availByIdOrRelease.get(id);
      if (!reported) continue;
      let best = -1;
      const i1 = uniqueById.get(reported.id);
      if (i1 !== undefined) best = i1;
      const i2 = uniqueByRelease.get(reported.release ?? reported.id);
      if (i2 !== undefined && (best < 0 || i2 < best)) best = i2;
      const i3 = uniqueByName.get(nameKey(reported.name));
      if (i3 !== undefined && (best < 0 || i3 < best)) best = i3;
      if (best >= 0) mappedTop.push(unique[best]!.id);
    }
  }
  const { shown, more } = relevantModelSections(candidates, mappedTop, current);
  if (!clonedCurrent && currentIdCount <= 1) return { latest: shown, more };
  const original = new Map<string, RetryModel>();
  for (let i = 0; i < unique.length; i += 1) {
    const model = unique[i]!;
    original.set(model.id, model);
  }
  const latestOut: RetryModel[] = [];
  for (let i = 0; i < shown.length; i += 1) {
    const model = shown[i]!;
    latestOut.push(original.get(model.id) ?? model);
  }
  const moreOut: RetryModel[] = [];
  for (let i = 0; i < more.length; i += 1) {
    const model = more[i]!;
    moreOut.push(original.get(model.id) ?? model);
  }
  return { latest: latestOut, more: moreOut };
}
