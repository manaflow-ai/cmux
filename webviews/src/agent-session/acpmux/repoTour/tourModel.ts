// A repo tour (wow #8, hq docs/strategy/2026-11-08-wow-ideas.md): to TOUR_PROMPT the
// agent answers with one closed ```cmux-tour fence (a JSON object), which the transcript draws as a
// TourCard: what the project is, its main modules as path chips, how to run it, and three first
// tasks, each with Start (chat.tour.start: a new worktree and a chat with the task).
//
// The tour is cached per repository head by the agent itself: it saves the fence under the git
// common folder, which every worktree of the repository shares, by HEAD's sha. A second tour at the
// same commit, in any worktree, prints the saved one instead of reading the repository again.
import { TOUR_ASK, TOUR_FENCE } from "./tourPrompt";

export { TOUR_ASK, TOUR_FENCE, TOUR_PROMPT } from "./tourPrompt";

export type TourModule = { path: string; about: string };
export type TourCommand = { command: string; about?: string };
export type TourTask = { title: string; prompt: string };
export type Tour = {
  head?: string;
  summary: string;
  modules: TourModule[];
  run: TourCommand[];
  tasks: TourTask[];
};

const MAX_MODULES = 8;
const MAX_COMMANDS = 4;
const MAX_TASKS = 3;
const TOUR_ASK_PREFIX = `${TOUR_ASK}\n`;
const TOUR_ASK_FIRST = TOUR_ASK.charCodeAt(0);
const TOUR_FENCE_TOKEN = `\`\`\`${TOUR_FENCE}`;

const text = (value: unknown): string | undefined => {
  if (typeof value !== "string" || value.length === 0) return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
};

function isTourFence(lang: string): boolean {
  if (lang === TOUR_FENCE) return true;
  const len = lang.length;
  if (len < 9) return false;
  const first = lang.charCodeAt(0);
  const last = lang.charCodeAt(len - 1);
  if (first > 32 && first < 128 && last > 32 && last < 128) {
    if (len !== 9) return false;
    return (
      (first | 32) === 99 &&
      (lang.charCodeAt(1) | 32) === 109 &&
      (lang.charCodeAt(2) | 32) === 117 &&
      (lang.charCodeAt(3) | 32) === 120 &&
      lang.charCodeAt(4) === 45 &&
      (lang.charCodeAt(5) | 32) === 116 &&
      (lang.charCodeAt(6) | 32) === 111 &&
      (lang.charCodeAt(7) | 32) === 117 &&
      (last | 32) === 114
    );
  }
  let start = 0;
  let end = len;
  while (start < end) {
    const c = lang.charCodeAt(start);
    if (c === 32 || (c >= 9 && c <= 13)) start += 1;
    else if (c > 127) return lang.trim().toLowerCase() === TOUR_FENCE;
    else break;
  }
  while (end > start) {
    const c = lang.charCodeAt(end - 1);
    if (c === 32 || (c >= 9 && c <= 13)) end -= 1;
    else if (c > 127) return lang.trim().toLowerCase() === TOUR_FENCE;
    else break;
  }
  if (end - start !== 9) return false;
  return (
    (lang.charCodeAt(start) | 32) === 99 &&
    (lang.charCodeAt(start + 1) | 32) === 109 &&
    (lang.charCodeAt(start + 2) | 32) === 117 &&
    (lang.charCodeAt(start + 3) | 32) === 120 &&
    lang.charCodeAt(start + 4) === 45 &&
    (lang.charCodeAt(start + 5) | 32) === 116 &&
    (lang.charCodeAt(start + 6) | 32) === 111 &&
    (lang.charCodeAt(start + 7) | 32) === 117 &&
    (lang.charCodeAt(start + 8) | 32) === 114
  );
}

function isHexSha(value: string): boolean {
  const len = value.length;
  if (len < 7 || len > 64) return false;
  for (let i = 0; i < len; i += 1) {
    const c = value.charCodeAt(i);
    if (!((c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102))) return false;
  }
  return true;
}

/// A module's path as the chips take it (chips/paths.ts): from the folder, `./`-led, so a bare
/// `src/app` still chips; an absolute or `~/` path stays as written.
export function chipPath(path: string): string {
  const c0 = path.charCodeAt(0);
  if (c0 === 47) return path;
  if (c0 === 126 && path.charCodeAt(1) === 47) return path;
  if (c0 === 46) {
    const c1 = path.charCodeAt(1);
    if (c1 === 47 || (c1 === 46 && path.charCodeAt(2) === 47)) return path;
  }
  return `./${path}`;
}

/// The tour in a closed fence's code, or nothing when it is not one: a reply that is not the
/// promised JSON draws as the code it is.
export function parseTour(lang: string, code: string): Tour | undefined {
  if (!isTourFence(lang)) return undefined;
  let value: unknown;
  try {
    value = JSON.parse(code);
  } catch {
    return undefined;
  }
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  const summary = text(raw.summary);
  if (!summary) return undefined;
  const modules: TourModule[] = [];
  if (Array.isArray(raw.modules)) {
    for (let i = 0; i < raw.modules.length && modules.length < MAX_MODULES; i += 1) {
      const item = raw.modules[i];
      if (!item || typeof item !== "object") continue;
      const rec = item as Record<string, unknown>;
      const path = text(rec.path);
      if (path) modules.push({ path: chipPath(path), about: text(rec.about) ?? "" });
    }
  }
  const run: TourCommand[] = [];
  if (Array.isArray(raw.run)) {
    for (let i = 0; i < raw.run.length && run.length < MAX_COMMANDS; i += 1) {
      const item = raw.run[i];
      if (!item || typeof item !== "object") continue;
      const rec = item as Record<string, unknown>;
      const command = text(rec.command);
      if (!command) continue;
      const about = text(rec.about);
      run.push(about ? { command, about } : { command });
    }
  }
  const tasks: TourTask[] = [];
  if (Array.isArray(raw.tasks)) {
    for (let i = 0; i < raw.tasks.length && tasks.length < MAX_TASKS; i += 1) {
      const item = raw.tasks[i];
      if (!item || typeof item !== "object") continue;
      const rec = item as Record<string, unknown>;
      const title = text(rec.title);
      if (!title) continue;
      const prompt = text(rec.prompt);
      if (prompt) tasks.push({ title, prompt });
    }
  }
  const head = text(raw.head);
  return head && isHexSha(head) ? { head, summary, modules, run, tasks } : { summary, modules, run, tasks };
}

/// A sent tour prompt's bubble shows its first line only: the rest is instructions to the agent.
export function tourBubbleText(text: string): string | undefined {
  if (text.length < TOUR_ASK_PREFIX.length || text.charCodeAt(0) !== TOUR_ASK_FIRST) return undefined;
  return text.startsWith(TOUR_ASK_PREFIX) && text.includes(TOUR_FENCE_TOKEN) ? TOUR_ASK : undefined;
}
