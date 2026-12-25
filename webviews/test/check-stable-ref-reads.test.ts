// check-stable-ref-reads.mjs: verifies the useState/useMemo fast-skip, render-time stable-ref
// detection, allow-comment opt-out, and worker-pool parity with single-threaded execution.
import { describe, expect, test } from "bun:test";
import { EventEmitter } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { parseSync } from "@babel/core";
import {
  findStableRefReads,
  findStableRefReadsBatch,
  hasStableBindingCandidate,
  shouldSkipStableRefCheck,
} from "../scripts/check-stable-ref-reads.mjs";
import { findBailsBatch } from "../scripts/check-compiler-bails.mjs";
import { resolveCompilerCheckCacheDir } from "../scripts/reactCompilerCheckCache.mjs";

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

describe("AST pre-filter edge cases and content-addressed disk cache", () => {
  test("hasStableBindingCandidate keeps stable/wrapped/unused-setter hooks and skips normal hooks", () => {
    const parse = (source: string) =>
      parseSync(source, {
        filename: fixtureFile("Sample.tsx"),
        babelrc: false,
        configFile: false,
        parserOpts: { plugins: ["typescript", "jsx"] },
      });

    const wrappedMemo = `import { useMemo } from "react";
export function BadMemo() {
  const store = useMemo(() => ({ getText: () => "hi" }), []) as { getText: () => string };
  return <div>{store.getText()}</div>;
}
`;
    const unusedSetter = `import { useState } from "react";
export function UnusedSetter() {
  const [store, _unusedSetter] = useState(() => ({ getText: () => "hi" }));
  return <div>{store.getText()}</div>;
}
`;
    const depMemo = `import { useMemo } from "react";
export function DepMemo({ dep }: { dep: string }) {
  const store = useMemo(() => ({ getText: () => dep }), [dep]);
  return <div>{store.getText()}</div>;
}
`;
    expect(hasStableBindingCandidate(parse(VIOLATION_USE_STATE))).toBe(true);
    expect(hasStableBindingCandidate(parse(wrappedMemo))).toBe(true);
    expect(hasStableBindingCandidate(parse(unusedSetter))).toBe(true);
    expect(hasStableBindingCandidate(parse(CLEAN_WITH_SETTER))).toBe(false);
    expect(hasStableBindingCandidate(parse(depMemo))).toBe(false);
    expect(findStableRefReads(fixtureFile("DepMemo.tsx"), depMemo)).toEqual([]);
  });

  test("catches let useState, rest-pattern setter, and unused setter shadowed in comments or sibling components", () => {
    const underscoreBesideOther = `import { useState } from "react";
export function UnderscoreSetter({ other_var }: { other_var: string }) {
  const [store, _] = useState(() => ({ getText: () => other_var }));
  return <div>{store.getText()}</div>;
}
`;
    const commentMentionedSetter = `import { useState } from "react";
export function CommentSetter() {
  // never call setStore here
  const [store, setStore] = useState(() => ({ getText: () => "hi" }));
  return <div>{store.getText()}</div>;
}
export function OtherComponent() {
  const [val, setStore] = useState("a");
  return <button onClick={() => setStore("b")}>{val}</button>;
}
`;
    const letState = `import { useState } from "react";
export function LetState() {
  let [store] = useState(() => ({ getText: () => "hi" }));
  return <div>{store.getText()}</div>;
}
`;
    const restSetter = `import { useState } from "react";
export function RestSetter() {
  const [store, ...rest] = useState(() => ({ getText: () => "hi" }));
  return <div>{store.getText()}</div>;
}
`;
    expect(findStableRefReads(fixtureFile("UnderscoreSetter.tsx"), underscoreBesideOther)).toHaveLength(1);
    expect(findStableRefReads(fixtureFile("CommentSetter.tsx"), commentMentionedSetter)).toHaveLength(1);
    expect(findStableRefReads(fixtureFile("LetState.tsx"), letState)).toHaveLength(1);
    expect(findStableRefReads(fixtureFile("RestSetter.tsx"), restSetter)).toHaveLength(1);

    const shadowedCallbackParam = `import { useState } from "react";
export function ShadowedParam({ items }: { items: string[] }) {
  const [store, _] = useState(() => ({ getText: () => "hi" }));
  const keys = items.map((_, i) => i);
  return <div data-keys={keys.length}>{store.getText()}</div>;
}
`;
    const shadowedCatchAndSecondDestructure = `import { useState } from "react";
export function ShadowedCatch() {
  const [store, _] = useState(() => ({ getText: () => "hi" }));
  const [_a, _unused] = [1, 2];
  try {
    void _a;
  } catch (_) {}
  return <div>{store.getText()}</div>;
}
`;
    expect(findStableRefReads(fixtureFile("ShadowedParam.tsx"), shadowedCallbackParam)).toHaveLength(1);
    expect(findStableRefReads(fixtureFile("ShadowedCatch.tsx"), shadowedCatchAndSecondDestructure)).toHaveLength(1);
  });

  test("resolveCompilerCheckCacheDir follows build-web-bundles precedence and empty-string opt-out", () => {
    expect(resolveCompilerCheckCacheDir({ CMUX_VITE_TRANSFORM_CACHE: "/custom/cache", CMUX_CI_CACHE_DIR: "/ci" })).toBe(
      "/custom/cache",
    );
    expect(resolveCompilerCheckCacheDir({ CMUX_VITE_TRANSFORM_CACHE: "", CMUX_CI_CACHE_DIR: "/ci" })).toBeNull();
    expect(resolveCompilerCheckCacheDir({ CMUX_CI_CACHE_DIR: "/ci" })).toBe("/ci/webviews-transform-cache");
    expect(resolveCompilerCheckCacheDir({ XDG_CACHE_HOME: "/xdg" })).toBe("/xdg/cmux/webviews-transform-cache");
  });

  test("findStableRefReadsBatch reuses disk cache on warm runs and invalidates on source edit", async () => {
    const cacheDir = mkdtempSync(path.join(tmpdir(), "stable-ref-cache-"));
    try {
      const items = [
        { file: fixtureFile("CacheBad.tsx"), source: VIOLATION_USE_STATE },
        { file: fixtureFile("CacheClean.tsx"), source: CLEAN_WITH_SETTER },
        { file: fixtureFile("CacheBad2.tsx"), source: VIOLATION_USE_STATE_LITERAL_ARG },
        { file: fixtureFile("CacheAllowed.tsx"), source: ALLOWED_USE_STATE },
        { file: fixtureFile("CacheBad3.tsx"), source: VIOLATION_USE_STATE },
      ];
      const cold = await findStableRefReadsBatch(items, { workers: 2, cacheDir });
      expect(cold[0]).toHaveLength(1);
      expect(cold[1]).toEqual([]);
      expect(cold[2]).toHaveLength(1);

      let spawned = 0;
      const warm = await findStableRefReadsBatch(items, {
        workers: 2,
        cacheDir,
        createWorker: () => {
          spawned += 1;
          throw new Error("should not spawn workers on a 100% cache hit");
        },
      });
      expect(warm).toEqual(cold);
      expect(spawned).toBe(0);

      const edited = [{ file: fixtureFile("CacheBad.tsx"), source: ALLOWED_USE_STATE }, ...items.slice(1)];
      const afterEdit = await findStableRefReadsBatch(edited, { workers: 2, cacheDir });
      expect(afterEdit[0]).toEqual([]);
      expect(afterEdit[2]).toEqual(cold[2]);
    } finally {
      rmSync(cacheDir, { recursive: true, force: true });
    }
  });

  test("findBailsBatch reuses disk cache on warm runs and invalidates on source edit", async () => {
    const cacheDir = mkdtempSync(path.join(tmpdir(), "compiler-bails-cache-"));
    try {
      const bailSource = `export function Bails() {
  "use no memo";
  return <div />;
}
`;
      const items = [
        { file: fixtureFile("BailA.tsx"), source: bailSource },
        { file: fixtureFile("BailB.tsx"), source: CLEAN_COMPONENT },
        { file: fixtureFile("BailC.tsx"), source: bailSource },
        { file: fixtureFile("BailD.tsx"), source: CLEAN_COMPONENT },
        { file: fixtureFile("BailE.tsx"), source: bailSource },
      ];
      const cold = await findBailsBatch(items, { workers: 2, cacheDir });
      expect(cold[0]).toHaveLength(1);
      expect(cold[1]).toEqual([]);
      expect(cold[2]).toHaveLength(1);

      let spawned = 0;
      const warm = await findBailsBatch(items, {
        workers: 2,
        cacheDir,
        createWorker: () => {
          spawned += 1;
          throw new Error("should not spawn workers on a 100% cache hit");
        },
      });
      expect(warm).toEqual(cold);
      expect(spawned).toBe(0);

      const edited = [{ file: fixtureFile("BailA.tsx"), source: CLEAN_COMPONENT }, ...items.slice(1)];
      const afterEdit = await findBailsBatch(edited, { workers: 2, cacheDir });
      expect(afterEdit[0]).toEqual([]);
      expect(afterEdit[2]).toEqual(cold[2]);
    } finally {
      rmSync(cacheDir, { recursive: true, force: true });
    }
  });
});
