// check-stable-ref-reads.mjs: verifies the useState/useMemo fast-skip, render-time stable-ref
// detection, allow-comment opt-out, and worker-pool parity with single-threaded execution.
import { describe, expect, test } from "bun:test";
import { EventEmitter } from "node:events";
import path from "node:path";
import {
  findStableRefReads,
  findStableRefReadsBatch,
  shouldSkipStableRefCheck,
} from "../scripts/check-stable-ref-reads.mjs";

const fixtureFile = (name: string) => path.resolve(import.meta.dir, `../src/agent-session/acpmux/${name}`);

const VIOLATION_USE_STATE = `import { useState } from "react";
export function BadState({ label }: { label: string }) {
  const [store] = useState(() => ({ getText: () => label }));
  return <div>{store.getText()}</div>;
}
`;

const VIOLATION_USE_STATE_LITERAL_ARG = `import { useState } from "react";
export function BadStateArg() {
  const [store] = useState(() => ({ read: (k: string) => k }));
  return <div>{store.read("active")}</div>;
}
`;

const CLEAN_WITH_SETTER = `import { useState } from "react";
export function WithSetter() {
  const [store, setStore] = useState(() => ({ getText: () => "hi" }));
  return <button onClick={() => setStore({ getText: () => "next" })}>{store.getText()}</button>;
}
`;

const ALLOWED_USE_STATE = `import { useState } from "react";
export function AllowedState() {
  const [store] = useState(() => ({ getText: () => "ok" }));
  // stable-ref-read: pure immutable constant
  return <div>{store.getText()}</div>;
}
`;

const CLEAN_COMPONENT = `export function Clean({ text }: { text: string }) {
  return <div>{text}</div>;
}
`;

describe("shouldSkipStableRefCheck", () => {
  test("skips files mentioning neither useState nor useMemo", () => {
    expect(shouldSkipStableRefCheck(CLEAN_COMPONENT)).toBe(true);
    expect(shouldSkipStableRefCheck("export const add = (a: number, b: number) => a + b;")).toBe(true);
  });

  test("does not skip files mentioning useState or useMemo", () => {
    expect(shouldSkipStableRefCheck(VIOLATION_USE_STATE)).toBe(false);
    expect(shouldSkipStableRefCheck("const x = useMemo(() => new Map(), []);")).toBe(false);
    expect(shouldSkipStableRefCheck("const [x] = React.useState(0);")).toBe(false);
  });
});

describe("findStableRefReads and findStableRefReadsBatch", () => {
  test("detects render-time stable-ref calls and honors allow comments and setters", () => {
    const stateFindings = findStableRefReads(fixtureFile("BadState.tsx"), VIOLATION_USE_STATE);
    expect(stateFindings).toHaveLength(1);
    expect(stateFindings[0]).toContain("store.getText() cached by the compiler (store: useState with no setter)");

    const argFindings = findStableRefReads(fixtureFile("BadStateArg.tsx"), VIOLATION_USE_STATE_LITERAL_ARG);
    expect(argFindings).toHaveLength(1);
    expect(argFindings[0]).toContain("store.read() cached by the compiler (store: useState with no setter)");

    expect(findStableRefReads(fixtureFile("WithSetter.tsx"), CLEAN_WITH_SETTER)).toEqual([]);
    expect(findStableRefReads(fixtureFile("AllowedState.tsx"), ALLOWED_USE_STATE)).toEqual([]);
    expect(findStableRefReads(fixtureFile("Clean.tsx"), CLEAN_COMPONENT)).toEqual([]);
  });

  test("worker-pool batch results match single-threaded execution in exact input order", async () => {
    const items = [
      { file: fixtureFile("Clean1.tsx"), source: CLEAN_COMPONENT },
      { file: fixtureFile("BadState1.tsx"), source: VIOLATION_USE_STATE },
      { file: fixtureFile("BadStateArg1.tsx"), source: VIOLATION_USE_STATE_LITERAL_ARG },
      { file: fixtureFile("Allowed1.tsx"), source: ALLOWED_USE_STATE },
      { file: fixtureFile("WithSetter1.tsx"), source: CLEAN_WITH_SETTER },
      { file: fixtureFile("BadState2.tsx"), source: VIOLATION_USE_STATE },
      { file: fixtureFile("BadStateArg2.tsx"), source: VIOLATION_USE_STATE_LITERAL_ARG },
    ];
    const single = await findStableRefReadsBatch(items, { workers: 1 });
    const parallel = await findStableRefReadsBatch(items, { workers: 3 });
    expect(parallel).toEqual(single);
    expect(parallel[0]).toEqual([]);
    expect(parallel[1]).toHaveLength(1);
    expect(parallel[2]).toHaveLength(1);
    expect(parallel[3]).toEqual([]);
    expect(parallel[4]).toEqual([]);
    expect(parallel[5]).toHaveLength(1);
    expect(parallel[6]).toHaveLength(1);
  });

  test("drains all remaining candidates in-process if every worker fails mid-batch", async () => {
    const items = [
      { file: fixtureFile("BadState1.tsx"), source: VIOLATION_USE_STATE },
      { file: fixtureFile("BadStateArg1.tsx"), source: VIOLATION_USE_STATE_LITERAL_ARG },
      { file: fixtureFile("Allowed1.tsx"), source: ALLOWED_USE_STATE },
      { file: fixtureFile("WithSetter1.tsx"), source: CLEAN_WITH_SETTER },
      { file: fixtureFile("BadState2.tsx"), source: VIOLATION_USE_STATE },
      { file: fixtureFile("BadStateArg2.tsx"), source: VIOLATION_USE_STATE_LITERAL_ARG },
      { file: fixtureFile("BadState3.tsx"), source: VIOLATION_USE_STATE },
    ];
    const failingWorker = () => {
      const emitter = new EventEmitter() as EventEmitter & {
        postMessage: () => void;
        terminate: () => Promise<number>;
      };
      emitter.postMessage = () => {
        queueMicrotask(() => emitter.emit("error", new Error("simulated worker failure")));
      };
      emitter.terminate = async () => 0;
      return emitter;
    };
    const expected = await findStableRefReadsBatch(items, { workers: 1 });
    const recovered = await findStableRefReadsBatch(items, { workers: 2, createWorker: failingWorker });
    expect(recovered).toEqual(expected);
    expect(recovered.filter((r) => r.length > 0)).toHaveLength(5);
  });
});
