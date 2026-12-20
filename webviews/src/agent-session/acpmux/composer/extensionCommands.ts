// Extension slash commands (`cmux.composer.command/1`) in the composer's `/` menu. The daemon
// decides which there are (cmux-tui-core apps/composer.rs, `apps.composer.list`, through the page
// host's `cmux.apps.panels.composer`); this file only reads its answer, lists it again when the
// installed apps change (`cmux.apps.panels.changed`: an install, a hide, a save of a local
// extension's manifest), and puts the rows after cmux's and the agent's own.
import { useMemo, useSyncExternalStore } from "react";
import type { PageClient } from "../../../pages/shared/pageClient";
import { appPanelsDevClient } from "../../../apps/scene/panelsClient";
import { pageHostClient } from "../pageHostClient";
import type { SlashCommand } from "../slashCommands";

const EMPTY: readonly SlashCommand[] = [];

/// The commands in an `apps.composer.list` reply; an entry with no name or no text is dropped.
export function extensionCommandsFrom(reply: unknown): SlashCommand[] {
  const commands = (reply as { commands?: unknown } | null)?.commands;
  if (!Array.isArray(commands)) return [];
  const out: SlashCommand[] = [];
  for (const entry of commands) {
    if (!entry || typeof entry !== "object") continue;
    const { name, insert, description, hint, extension } = entry as Record<string, unknown>;
    if (typeof name !== "string" || !name || typeof insert !== "string" || !insert) continue;
    out.push({
      name,
      insert,
      description: typeof description === "string" ? description : "",
      ...(typeof hint === "string" && hint && { hint }),
      ...(typeof extension === "string" && extension && { extension }),
      source: "extension",
    });
  }
  return out;
}

/// `commands` with the extension commands after them; a name cmux or the agent already has stays
/// theirs, so one `/name` never means two things.
export function withExtensionCommands(
  commands: readonly SlashCommand[],
  extension: readonly SlashCommand[],
): SlashCommand[] {
  if (!extension.length) return commands as SlashCommand[];
  const taken = new Set(commands.map((command) => command.name.toLowerCase()));
  return [...commands, ...extension.filter((command) => !taken.has(command.name.toLowerCase()))];
}

/// `commands` with cmux's built-in tool rows (toolMentions.ts) after them, always: a tool row writes
/// `@computer-use `, never runs `/computer-use`, so an agent command of the same name means nothing
/// else and both rows stay (CMUX-682).
export function withToolCommands(commands: readonly SlashCommand[], tools: readonly SlashCommand[]): SlashCommand[] {
  return tools.length ? [...commands, ...tools] : (commands as SlashCommand[]);
}

/// All composer places use one list and one change subscription per page client.
export class ComposerContributions {
  private reply: unknown = null;
  private readonly listeners = new Set<() => void>();
  private reading = 0;
  private watch = 0;
  private active = false;
  private stopWatch?: () => void;

  constructor(private readonly client: PageClient | null) {}

  getSnapshot = (): unknown => this.reply;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.start();
    return () => {
      this.listeners.delete(listener);
      if (!this.listeners.size) this.stop();
    };
  };

  start(): void {
    if (this.active || !this.client) return;
    this.active = true;
    const watch = ++this.watch;
    void this.client
      .subscribe("cmux.apps.panels.changed", () => void this.refresh())
      .then((stop) => {
        if (!this.active || watch !== this.watch) stop();
        else {
          this.stopWatch = stop;
          void this.refresh();
        }
      })
      .catch(() => undefined);
    void this.refresh();
  }

  stop(): void {
    this.active = false;
    ++this.reading;
    this.stopWatch?.();
    this.stopWatch = undefined;
    this.reply = null;
  }

  async refresh(): Promise<void> {
    if (!this.active || !this.client) return;
    const reading = ++this.reading;
    const next = await this.client.call("cmux.apps.panels.composer", {}).catch(() => null);
    if (!this.active || reading !== this.reading || sameJsonValue(next, this.reply)) return;
    this.reply = next;
    for (const listener of this.listeners) listener();
  }
}

const pageOwners = new WeakMap<PageClient, ComposerContributions>();
const offline = new ComposerContributions(null);

function contributions(client: PageClient | null): ComposerContributions {
  if (!client) return offline;
  const existing = pageOwners.get(client);
  if (existing) return existing;
  const owner = new ComposerContributions(client);
  pageOwners.set(client, owner);
  return owner;
}

export function useComposerContribution<T>(
  read: (reply: unknown) => T,
  empty: T,
  injectedClient?: PageClient | null,
): T {
  const client = injectedClient === undefined ? (pageHostClient() ?? appPanelsDevClient()) : injectedClient;
  const owner = contributions(client);
  const reply = useSyncExternalStore(owner.subscribe, owner.getSnapshot, owner.getSnapshot);
  return useMemo(() => (reply == null ? empty : read(reply)), [reply, read, empty]);
}

export function useExtensionCommands(injectedClient?: PageClient | null): readonly SlashCommand[] {
  return useComposerContribution<readonly SlashCommand[]>(extensionCommandsFrom, EMPTY, injectedClient);
}

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  if (value === null) return null;
  const t = typeof value;
  if (t !== "object" && t !== "bigint") return value;
  let current = value;
  const toJSON = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJSON === "function") current = toJSON.call(current, key);
  if (typeof current === "object" && current !== null) {
    if (current instanceof Number) return Number(current);
    if (current instanceof String) return String(current);
    if (current instanceof Boolean) return current.valueOf();
  }
  return current;
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray && (isOmittedJsonProp(a) || isOmittedJsonProp(b))) {
    return isOmittedJsonProp(a) && isOmittedJsonProp(b);
  }
  const aNullish = a === null || (typeof a === "number" && !Number.isFinite(a)) || (inArray && isOmittedJsonProp(a));
  const bNullish = b === null || (typeof b === "number" && !Number.isFinite(b)) || (inArray && isOmittedJsonProp(b));
  if (aNullish || bNullish) return aNullish && bNullish;
  if (typeof a !== "object" || typeof b !== "object") return false;
  const aIsArr = Array.isArray(a);
  if (aIsArr !== Array.isArray(b)) return false;
  if (aIsArr) {
    const arrA = a as readonly unknown[];
    const arrB = b as readonly unknown[];
    if (arrA.length !== arrB.length) return false;
    for (let i = 0; i < arrA.length; i += 1) {
      const rawA = arrA[i];
      const rawB = arrB[i];
      if (rawA === rawB && (rawA === null || (typeof rawA !== "object" && typeof rawA !== "bigint"))) continue;
      if (!sameNormalizedJsonValue(normalizeJsonValue(rawA, String(i)), normalizeJsonValue(rawB, String(i)), true)) {
        return false;
      }
    }
    return true;
  }
  const objA = a as Record<string, unknown>;
  const objB = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in objA) {
    if (!Object.hasOwn(objA, key)) continue;
    const rawA = objA[key];
    const tA = typeof rawA;
    if (rawA === null || tA === "string" || tA === "number" || tA === "boolean") {
      aCount += 1;
      if (!Object.hasOwn(objB, key)) return false;
      const rawB = objB[key];
      if (rawA === rawB) continue;
      const vb = normalizeJsonValue(rawB, key);
      if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(rawA, vb, false)) return false;
      continue;
    }
    const va = normalizeJsonValue(rawA, key);
    if (isOmittedJsonProp(va)) continue;
    aCount += 1;
    if (!Object.hasOwn(objB, key)) return false;
    const vb = normalizeJsonValue(objB[key], key);
    if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(va, vb, false)) return false;
  }
  let bCount = 0;
  for (const key in objB) {
    if (!Object.hasOwn(objB, key)) continue;
    const rawB = objB[key];
    const tB = typeof rawB;
    if (rawB === null || tB === "string" || tB === "number" || tB === "boolean") {
      bCount += 1;
    } else {
      const vb = normalizeJsonValue(rawB, key);
      if (typeof vb === "bigint") throw new TypeError("Do not know how to serialize a BigInt");
      if (!isOmittedJsonProp(vb)) bCount += 1;
    }
  }
  return aCount === bCount;
}

function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}
