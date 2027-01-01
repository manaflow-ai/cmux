// A memoized part of the pane keeps what its parent hands it while that is the same. The pane
// (App.tsx AcpmuxPane) renders on every snapshot it draws (a running command's output alone goes to
// liveToolOutput.ts instead) and builds most of what it hands its header and Session Info inline: new
// callbacks, new option objects, new elements and new lists of the same things. Each made the part
// render again with nothing in it changed (bench/delta-renders.bench.ts: the header and Session Info
// rendered once per output update before liveToolOutput.ts, and still on every other pane render). stableHandlers.ts does this for the composer's `on*` props; this goes through
// every prop, into plain objects, arrays and elements:
//   - a function anywhere in the props is one function per place that calls the latest one there
//     (its presence still counts: a function that comes or goes is a change). An array row's place
//     names its `key` (or `id`), so a row kept from before (an open menu's) runs its own action, not
//     the one that took its index; and `owner` (the chat) changing starts over, so a function kept
//     from one chat never runs another chat's;
//   - a plain object, an array or an element whose parts are all the same as last time is the
//     value given last time, and one with no function in it is itself (data keeps its identity);
//   - anything else (a class instance, a Set, a ref object) compares by identity.
// The functions are for what runs after a render (events, effects, a menu opening): a function the
// part calls while it renders reads what its parent had then, so the part must not take one whose
// result can change without the rest of its props changing (`eager` below).
import { createElement, isValidElement, useState, type ReactElement } from "react";

type Fn = (...args: unknown[]) => unknown;
type Path = readonly (string | number)[];

/// How deep into plain objects, arrays and elements a prop is compared; deeper, by identity.
const MAX_DEPTH = 10;

const isPlainObject = (value: unknown): value is Record<string, unknown> => {
  if (!value || typeof value !== "object") return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
};

/// The value at `path` in `root`, stepping into an element's props.
function valueAt(root: unknown, path: Path): unknown {
  let at = root;
  for (let i = 0; i < path.length; i += 1) {
    if (at === null || at === undefined) return undefined;
    const key = path[i]!;
    if (isValidElement(at)) at = (at.props as Record<string, unknown>)[key as string];
    else at = (at as Record<string | number, unknown>)[key];
  }
  return at;
}

function sameList(a: readonly unknown[], b: readonly unknown[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (!Object.is(a[i], b[i])) return false;
  }
  return true;
}

/// One place in the props: a prop's path, held as a tree of places by step (a field's name, an array
/// row's `rowPlace`), so reading a place on each parent render is a lookup per step: a string key of
/// the whole path, stringified and hashed at every place, was most of a header render's time.
type Place = {
  readonly parent: Place | undefined;
  readonly step: string | number | undefined;
  /// The places one step in, by step.
  kids?: Map<string | number, Place>;
  /// Whether it holds what it was handed last time (`raw`) and what it gave for it (`held`).
  holds: boolean;
  raw?: unknown;
  held?: unknown;
  /// Its caller, when it was handed a function.
  call?: { fn: Fn; call: Fn };
  /// The places inside it last time it was read through, so a place that goes (a keyed row that
  /// left its list, a field no longer handed) takes what it and everything inside it held with it
  /// (review of #37907: 1,000 completed asks stayed held after the list emptied).
  inside?: Set<Place>;
};

const newPlace = (parent: Place | undefined, step: string | number | undefined): Place => ({
  parent,
  step,
  holds: false,
});

export class Stabilizer {
  latest: unknown;
  /// The places as many as the largest props seen.
  private root = newPlace(undefined, undefined);

  /// How many places hold something (tests).
  get size(): number {
    let count = 0;
    const visit = (place: Place) => {
      if (place.holds || place.call || place.inside) count += 1;
      if (place.kids) for (const kid of place.kids.values()) visit(kid);
    };
    visit(this.root);
    return count;
  }

  run(root: Record<string, unknown>): Record<string, unknown> {
    this.latest = root;
    return this.value(root, this.root, 0) as Record<string, unknown>;
  }

  /// `next` as the place at `path` gives it (`value`), read outside `run`.
  stabilize(next: unknown, path: Path): unknown {
    let place = this.root;
    for (let i = 0; i < path.length; i += 1) place = this.kid(place, path[i]!);
    return this.value(next, place, path.length);
  }

  /// The place one step into `place`, made the first time it is read.
  private kid(place: Place, step: string | number): Place {
    let kid = place.kids?.get(step);
    if (!kid) {
      kid = newPlace(place, step);
      if (place.kids === undefined) place.kids = new Map();
      place.kids.set(step, kid);
    }
    return kid;
  }

  /// The caller for the function `fn` at `place`: it runs `fn`, and the newest function handed for
  /// the same place after it. A place names its array rows by their `key` (or `id`) too, so a row
  /// kept from an earlier render (an open menu's) runs its own row's action, never the one that took
  /// its spot; and a caller is never handed to another stabilizer (another chat, `useStableProps`).
  private caller(place: Place, fn: Fn): Fn {
    let entry = place.call;
    if (!entry) {
      const made: { fn: Fn; call: Fn } = { fn, call: (...args: unknown[]) => made.fn(...args) };
      entry = made;
      place.call = entry;
    }
    entry.fn = fn;
    return entry.call;
  }

  /// `seen`: the places of the parent's read, which this place joins.
  private value(next: unknown, place: Place, depth: number, seen?: Set<Place>): unknown {
    seen?.add(place);
    if (typeof next === "function") return this.caller(place, next as Fn);
    if (depth >= MAX_DEPTH) return next;
    const element = isValidElement(next);
    if (!element && !Array.isArray(next) && !isPlainObject(next)) return next;
    // The same object as last time holds the same parts: what it gave then stands.
    if (place.holds && place.raw === next) return place.held;
    const before = place.held;
    const inside = new Set<Place>();
    let made: unknown;
    if (element) {
      const el = next as ReactElement<Record<string, unknown>>;
      const props = this.fields(el.props, place, depth, inside);
      const prior = isValidElement(before) ? (before as ReactElement<Record<string, unknown>>) : undefined;
      made =
        prior && prior.type === el.type && prior.key === el.key && sameFields(prior.props, props)
          ? prior
          : sameFields(el.props, props)
            ? el
            : createElement(el.type, el.key === null ? props : { ...props, key: el.key });
    } else if (Array.isArray(next)) {
      const items: unknown[] = [];
      for (let index = 0; index < next.length; index += 1) {
        const item = next[index];
        items.push(this.read(item, place, rowPlace(item, index), depth + 1, inside));
      }
      made = Array.isArray(before) && sameList(before, items) ? before : sameList(next, items) ? next : items;
    } else {
      const source = next as Record<string, unknown>;
      const fields = this.fields(source, place, depth, inside);
      made = isPlainObject(before) && sameFields(before, fields) ? before : sameFields(source, fields) ? next : fields;
    }
    // What was inside this place before and is not now goes: O(its parts), as reading them was.
    const was = place.inside;
    if (was) for (const kid of was) if (!inside.has(kid)) this.drop(kid);
    place.inside = inside.size ? inside : undefined;
    place.raw = next;
    place.held = made;
    place.holds = true;
    return made;
  }

  /// `next` at the place `step` into `place`. A primitive has no parts to keep: detach any
  /// old object or caller at that place, just as when a field leaves its parent's props.
  private read(next: unknown, place: Place, step: string | number, depth: number, inside: Set<Place>): unknown {
    if (typeof next !== "function" && (next === null || typeof next !== "object")) {
      const kid = place.kids?.get(step);
      if (kid) this.drop(kid);
      return next;
    }
    return this.value(next, this.kid(place, step), depth, inside);
  }

  private fields(
    source: Record<string, unknown>,
    place: Place,
    depth: number,
    inside: Set<Place>,
  ): Record<string, unknown> {
    const out: Record<string, unknown> = {};
    for (const field in source) {
      if (!Object.prototype.hasOwnProperty.call(source, field) || field === "__proto__") continue;
      out[field] = this.read(source[field], place, field, depth + 1, inside);
    }
    return out;
  }

  /// `place` is gone: what it and the places inside it held goes with it.
  private drop(place: Place): void {
    if (place.parent?.kids?.get(place.step!) === place) place.parent.kids.delete(place.step!);
  }
}

/// An array row's place: its index, and its `key` (or `id`) when it has one, so a row's functions
/// stay its own when rows are added, removed or reordered.
function rowPlace(item: unknown, index: number): string | number {
  const named = isPlainObject(item) ? (item.key ?? item.id) : isValidElement(item) ? item.key : undefined;
  return typeof named === "string" || typeof named === "number" ? `${index}:${named}` : index;
}

function sameFields(a: Record<string, unknown>, b: Record<string, unknown>): boolean {
  let countB = 0;
  for (const key in b) {
    if (!Object.prototype.hasOwnProperty.call(b, key)) continue;
    countB += 1;
    if (!Object.prototype.hasOwnProperty.call(a, key) || !Object.is(a[key], b[key])) return false;
  }
  let countA = 0;
  for (const key in a) {
    if (Object.prototype.hasOwnProperty.call(a, key)) countA += 1;
  }
  return countA === countB;
}

/// `props` as a memoized component should get them: the same values while they are the same (see
/// the top of this file). `eager` names function props the component calls while it renders, with
/// the arguments it calls them with: each is called here, on every parent render, and its result is
/// handed over the same way, so the component renders again when that result changes. `owner` is
/// whose props these are (the chat): when it changes every value is new, and the functions handed
/// out before keep calling the old owner's.
function createStabilizerHolder() {
  let held: { owner: unknown; stabilizer: Stabilizer } | undefined;
  return {
    forOwner(owner: unknown): Stabilizer {
      if (!held || !Object.is(held.owner, owner)) held = { owner, stabilizer: new Stabilizer() };
      return held.stabilizer;
    },
  };
}

export function useStableProps<P extends object>(
  props: P,
  eager?: { [K in keyof P]?: readonly unknown[][] },
  owner?: unknown,
): P {
  const [holder] = useState(createStabilizerHolder);
  const stabilizer = holder.forOwner(owner);
  const source = props as Record<string, unknown>;
  const results: Record<string, unknown[]> = {};
  let hasEager = false;
  if (eager) {
    const eagerMap = eager as Record<string, readonly unknown[][] | undefined>;
    for (const name in eagerMap) {
      if (!Object.prototype.hasOwnProperty.call(eagerMap, name) || name === "__proto__") continue;
      const calls = eagerMap[name];
      const fn = source[name];
      if (typeof fn !== "function" || !calls) continue;
      const values: unknown[] = [];
      for (let i = 0; i < calls.length; i += 1) values.push((fn as Fn)(...calls[i]!));
      results[name] = values;
      hasEager = true;
    }
  }
  const stable = stabilizer.run({ props: source, results });
  if (!hasEager) return stable.props as P;
  const out = { ...(stable.props as Record<string, unknown>) };
  const kept = stable.results as Record<string, unknown[]>;
  const eagerMap = eager as Record<string, readonly unknown[][] | undefined>;
  for (const name in eagerMap) {
    if (!Object.prototype.hasOwnProperty.call(eagerMap, name) || name === "__proto__") continue;
    const calls = eagerMap[name];
    if (!Object.prototype.hasOwnProperty.call(kept, name) || !calls) continue;
    out[name] = eagerCall(stabilizer, name, calls as unknown[][], kept[name]!);
  }
  return out as P;
}

/// One function per (eager prop, what it gave): a new one when what it gives changed, so the
/// component renders again. Each call reads the latest function again (the component may render for
/// its own state too, and then shows what it gives now), handed over as the parent's render's was:
/// its functions call the latest ones in the parent's reading.
const eagerCalls = new WeakMap<object, Fn>();
function eagerCall(stabilizer: Stabilizer, name: string, calls: unknown[][], results: unknown[]): Fn {
  let call = eagerCalls.get(results);
  if (!call) {
    call = (...args: unknown[]) => {
      const value = (valueAt(stabilizer.latest, ["props", name]) as Fn | undefined)?.(...args);
      let at = -1;
      for (let i = 0; i < calls.length; i += 1) {
        if (sameList(calls[i]!, args)) {
          at = i;
          break;
        }
      }
      return at >= 0 ? stabilizer.stabilize(value, ["results", name, at]) : value;
    };
    eagerCalls.set(results, call);
  }
  return call;
}

/// `rows` as given last time while each row says the same: a row is the same object, or a plain
/// object with the same own fields, each the same value or an array of the same values. A row field
/// that is a getter is never read here (the model picker's catalog reads its `models` lazily, only
/// once a menu opens: test/model-picker-idle.test.tsx), so a row with one counts as the same only
/// when it is the same object.
/// The kept rows live in state, not a ref, so the React Compiler still compiles this hook (a ref read
/// during render makes it skip the hook: scripts/check-compiler-bails.mjs); a real change stores the
/// new rows with React's "information from previous renders" update, one extra render per change.
export function useSameRows<R extends object>(rows: readonly R[]): readonly R[] {
  const [held, setHeld] = useState(rows);
  if (held === rows || sameRows(held, rows)) return held;
  setHeld(rows);
  return rows;
}

function sameRows<R extends object>(before: readonly R[], next: readonly R[]): boolean {
  if (before.length !== next.length) return false;
  for (let at = 0; at < next.length; at += 1) if (!sameRow(before[at]!, next[at]!)) return false;
  return true;
}

function sameRow(before: object, next: object): boolean {
  if (before === next) return true;
  if (!isPlainObject(before) || !isPlainObject(next)) return false;
  let nextCount = 0;
  for (const key in next) {
    if (!Object.prototype.hasOwnProperty.call(next, key)) continue;
    nextCount += 1;
    const a = Object.getOwnPropertyDescriptor(before, key);
    const b = Object.getOwnPropertyDescriptor(next, key);
    if (!a || !b || a.get || b.get || a.set || b.set) return false;
    if (Object.is(a.value, b.value)) continue;
    if (!Array.isArray(a.value) || !Array.isArray(b.value) || a.value.length !== b.value.length) return false;
    for (let index = 0; index < b.value.length; index += 1)
      if (!Object.is(a.value[index], b.value[index])) return false;
  }
  let beforeCount = 0;
  for (const key in before) {
    if (Object.prototype.hasOwnProperty.call(before, key)) beforeCount += 1;
  }
  return beforeCount === nextCount;
}
