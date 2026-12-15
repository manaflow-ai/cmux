import { describe, expect, test } from "bun:test";
import { compareModuleVersions, hashModuleSource } from "../scripts/interface-hash/hasher";
import { computeEarlyCutoffPlan, type TypedDepGraph } from "../scripts/interface-hash/propagation";
import { emitIsolatedDts, parseInterfaceHashArgs } from "../scripts/webviews-interface-hash";

const BASE_MODULE = `
import type { Foo } from "./foo";
import { helperDep } from "./dep";

type LocalAlias = { tag: string };

const INTERNAL_LIMIT = 10;
const LEAKED_CONFIG = { retries: 3 } as const;

function privateCompute(x: number): number {
  return x + INTERNAL_LIMIT;
}

export interface WidgetProps {
  title: string;
  count?: number;
}

export type WidgetConfig = typeof LEAKED_CONFIG;

export enum WidgetMode {
  Compact = 1,
  Full = 2,
}

export const TYPED_VERSION: number = 1;
export const INFERRED_VERSION = 1;
export const CONST_OBJ = { mode: "fast" } as const;

export function formatWidget(props: WidgetProps, suffix: string = "!"): string {
  const n = privateCompute(props.count ?? 0);
  return props.title + ":" + n + suffix;
}

export function inferredReturn(x: number) {
  return x + 1;
}

export const arrowTyped = (a: number, b: number): number => {
  return a + b + helperDep(a);
};

export const arrowInferred = (a: number) => a * 2;

export class WidgetStore {
  private secretState = 0;
  public label: string = "init";

  constructor(public readonly id: string) {
    this.secretState = 1;
  }

  public read(foo: Foo): string {
    return this.id + ":" + this.secretState + ":" + String(foo);
  }

  public inferredMethod() {
    return this.label;
  }

  private bump(): number {
    this.secretState += 1;
    return this.secretState;
  }
}

function reExportedLocal(x: number): LocalAlias {
  return { tag: String(x) };
}

export { reExportedLocal };
`;

describe("Salsa early-cutoff AST semantic & public-interface hasher", () => {
  describe("semantic-cutoff (must cut off both runtime and typecheck)", () => {
    const semanticNoOpMutations: Array<{ name: string; mutate: (src: string) => string }> = [
      {
        name: "adding line comments and JSDoc comments",
        mutate: (s) => `/** Module doc comment */\n// Leading note\n${s}\n// Trailing note\n`,
      },
      {
        name: "adding blank lines and changing indentation",
        mutate: (s) => `\n\n${s.replace(/\n/g, "\n\n  ")}\n\n`,
      },
      {
        name: "switching string quote style (double vs single)",
        mutate: (s) => s.replace('"init"', "'init'"),
      },
      {
        name: "adding inline block comments inside function body",
        mutate: (s) => s.replace("return a + b + helperDep(a);", "return /* sum */ a + b + helperDep(a);"),
      },
    ];

    for (const tc of semanticNoOpMutations) {
      test(`semantic-cutoff on: ${tc.name}`, () => {
        const after = tc.mutate(BASE_MODULE);
        const cmp = compareModuleVersions("src/widget.ts", BASE_MODULE, after);
        expect(cmp.verdict).toBe("semantic-cutoff");
        expect(cmp.before.semanticHash).toBe(cmp.after.semanticHash);
        expect(cmp.before.interfaceHash).toBe(cmp.after.interfaceHash);
        expect(emitIsolatedDts("src/widget.ts", BASE_MODULE)).toBe(emitIsolatedDts("src/widget.ts", after));
      });
    }
  });

  describe("interface-cutoff (implementation changed, public .d.ts surface identical)", () => {
    const interfaceCutoffMutations: Array<{ name: string; mutate: (src: string) => string }> = [
      {
        name: "changing private helper function body",
        mutate: (s) => s.replace("return x + INTERNAL_LIMIT;", "return x * 2 + INTERNAL_LIMIT + 7;"),
      },
      {
        name: "changing unexported non-leaked constant value",
        mutate: (s) => s.replace("const INTERNAL_LIMIT = 10;", "const INTERNAL_LIMIT = 999;"),
      },
      {
        name: "changing body of explicitly return-typed exported function",
        mutate: (s) =>
          s.replace(
            'return props.title + ":" + n + suffix;',
            "return `${props.title.toUpperCase()}-${n * 3}${suffix}`;",
          ),
      },
      {
        name: "changing default value of an explicitly type-annotated parameter",
        mutate: (s) => s.replace('suffix: string = "!"', 'suffix: string = "?"'),
      },
      {
        name: "changing body of explicitly return-typed exported arrow function",
        mutate: (s) => s.replace("return a + b + helperDep(a);", "const tmp = a - b; return tmp + helperDep(b);"),
      },
      {
        name: "changing initializer of explicitly type-annotated exported const",
        mutate: (s) => s.replace("export const TYPED_VERSION: number = 1;", "export const TYPED_VERSION: number = 42;"),
      },
      {
        name: "changing class constructor body and private method body",
        mutate: (s) =>
          s
            .replace("this.secretState = 1;", "this.secretState = 42;")
            .replace("this.secretState += 1;", "this.secretState += 99;"),
      },
      {
        name: "changing class explicitly-typed public method body and explicitly-typed property initializer",
        mutate: (s) =>
          s
            .replace('public label: string = "init";', 'public label: string = "changed";')
            .replace(
              'return this.id + ":" + this.secretState + ":" + String(foo);',
              "return `${this.id}#${String(foo)}`;",
            ),
      },
      {
        name: "changing body of locally-defined then re-exported explicitly-typed function",
        mutate: (s) => s.replace("return { tag: String(x) };", "return { tag: `v${x}` };"),
      },
      {
        name: "adding an unexported private helper function",
        mutate: (s) => `${s}\nfunction extraPrivateHelper(v: string) { return v.trim(); }\n`,
      },
    ];

    for (const tc of interfaceCutoffMutations) {
      test(`interface-cutoff on: ${tc.name} (and matches tsc .d.ts oracle)`, () => {
        const after = tc.mutate(BASE_MODULE);
        const cmp = compareModuleVersions("src/widget.ts", BASE_MODULE, after);
        expect(cmp.verdict).toBe("interface-cutoff");
        expect(cmp.before.semanticHash).not.toBe(cmp.after.semanticHash);
        expect(cmp.before.interfaceHash).toBe(cmp.after.interfaceHash);
        // Differential proof: real TypeScript .d.ts output MUST be byte-for-byte identical!
        expect(emitIsolatedDts("src/widget.ts", BASE_MODULE)).toBe(emitIsolatedDts("src/widget.ts", after));
      });
    }
  });

  describe("interface-changed (MUST invalidate — zero false cutoffs!)", () => {
    const invalidatingMutations: Array<{ name: string; mutate: (src: string) => string }> = [
      {
        name: "adding property to exported interface",
        mutate: (s) => s.replace("count?: number;", "count?: number;\n  active: boolean;"),
      },
      {
        name: "making optional interface property required",
        mutate: (s) => s.replace("count?: number;", "count: number;"),
      },
      {
        name: "renaming exported function",
        mutate: (s) => s.replace("export function formatWidget(", "export function renderWidget("),
      },
      {
        name: "changing exported function return type annotation",
        mutate: (s) => s.replace('suffix: string = "!"): string', 'suffix: string = "!"): string | null'),
      },
      {
        name: "changing exported function parameter type",
        mutate: (s) => s.replace("a: number, b: number", "a: number, b: string"),
      },
      {
        name: "changing body of function with INFERRED return type",
        mutate: (s) => s.replace("return x + 1;", "return String(x + 1);"),
      },
      {
        name: "changing body of arrow function with INFERRED return type",
        mutate: (s) =>
          s.replace(
            "export const arrowInferred = (a: number) => a * 2;",
            "export const arrowInferred = (a: number) => String(a);",
          ),
      },
      {
        name: "changing unannotated exported const literal value",
        mutate: (s) => s.replace("export const INFERRED_VERSION = 1;", "export const INFERRED_VERSION = 2;"),
      },
      {
        name: "changing `as const` exported object literal",
        mutate: (s) =>
          s.replace(
            'export const CONST_OBJ = { mode: "fast" } as const;',
            'export const CONST_OBJ = { mode: "slow" } as const;',
          ),
      },
      {
        name: "changing local constant referenced via `typeof` in exported type",
        mutate: (s) =>
          s.replace("const LEAKED_CONFIG = { retries: 3 } as const;", "const LEAKED_CONFIG = { retries: 5 } as const;"),
      },
      {
        name: "changing exported enum member value",
        mutate: (s) => s.replace("Full = 2,", "Full = 3,"),
      },
      {
        name: "changing local type alias referenced by exported function",
        mutate: (s) => s.replace("type LocalAlias = { tag: string };", "type LocalAlias = { tag: number };"),
      },
      {
        name: "changing class constructor parameter property visibility/name",
        mutate: (s) => s.replace("public readonly id: string", "public readonly key: string"),
      },
      {
        name: "changing class method with INFERRED return type",
        mutate: (s) => s.replace("return this.label;", "return this.label.length;"),
      },
      {
        name: "adding a @ts-expect-error directive comment",
        mutate: (s) => `// @ts-expect-error intentional check\n${s}`,
      },
      {
        name: "adding a /// <reference> triple-slash directive",
        mutate: (s) => `/// <reference types="vite/client" />\n${s}`,
      },
      {
        name: "adding a new exported symbol",
        mutate: (s) => `${s}\nexport const NEW_FLAG = true;\n`,
      },
      {
        name: "changing an imported type binding",
        mutate: (s) => s.replace('import type { Foo } from "./foo";', 'import type { Foo } from "./foo-v2";'),
      },
    ];

    for (const tc of invalidatingMutations) {
      test(`invalidates interfaceHash on: ${tc.name}`, () => {
        const after = tc.mutate(BASE_MODULE);
        const cmp = compareModuleVersions("src/widget.ts", BASE_MODULE, after);
        expect(cmp.verdict).toBe("interface-changed");
        expect(cmp.before.interfaceHash).not.toBe(cmp.after.interfaceHash);
      });
    }
  });

  test("preserves directive comments in semanticHash and never confuses comment-like strings", () => {
    const withLintDirective = `export const url: string = "https://example.com/*not-comment*/";\n`;
    const addedOxlint = `// oxlint-disable-next-line no-unused-vars\n${withLintDirective}`;
    const cmp = compareModuleVersions("src/url.ts", withLintDirective, addedOxlint);
    expect(cmp.before.semanticHash).not.toBe(cmp.after.semanticHash);
    // Non-type lint directive does not alter the TypeScript public interface surface.
    expect(cmp.verdict).toBe("interface-cutoff");

    // Changing a string containing comment markers MUST change semanticHash!
    const changedUrl = `export const url: string = "https://changed.com/*not-comment*/";\n`;
    const cmpUrl = compareModuleVersions("src/url.ts", withLintDirective, changedUrl);
    expect(cmpUrl.before.semanticHash).not.toBe(cmpUrl.after.semanticHash);
  });

  test("handles JSX/TSX text significance vs whitespace formatting outside JSX", () => {
    const beforeJsx = `export function Pill(props: { label: string }): unknown { return <span>hello world</span>; }\n`;
    const commentJsx = `// comment\nexport function Pill(props: { label: string }): unknown {\n  return <span>hello world</span>;\n}\n`;
    const textChangedJsx = `export function Pill(props: { label: string }): unknown { return <span>hello  world</span>; }\n`;

    expect(compareModuleVersions("src/Pill.tsx", beforeJsx, commentJsx).verdict).toBe("semantic-cutoff");
    expect(compareModuleVersions("src/Pill.tsx", beforeJsx, textChangedJsx).verdict).toBe("interface-cutoff");
    expect(hashModuleSource("src/Pill.tsx", beforeJsx).semanticHash).not.toBe(
      hashModuleSource("src/Pill.tsx", textChangedJsx).semanticHash,
    );
  });
});

describe("Salsa early-cutoff dependency propagation", () => {
  const graph: TypedDepGraph = {
    reverseValueEdges: new Map([
      ["src/core.ts", new Set(["src/runtimeUser.ts"])],
      ["src/runtimeUser.ts", new Set(["test/runtime.test.ts"])],
      ["src/typeUser.ts", new Set(["test/type-user.test.ts"])],
    ]),
    reverseTypeEdges: new Map([["src/core.ts", new Set(["src/typeUser.ts"])]]),
  };

  test("semantic-cutoff (comment/whitespace edit) saves 100% of downstream typechecks and runtime tests", () => {
    const plan = computeEarlyCutoffPlan(
      [
        {
          filePath: "src/core.ts",
          beforeText: "export type ID = string;\nexport function inc(x: number): number { return x + 1; }\n",
          afterText: "// doc\nexport type ID = string;\nexport function inc(x: number): number {\n  return x + 1;\n}\n",
        },
      ],
      graph,
    );

    expect(plan.semanticCutoffFiles).toEqual(["src/core.ts"]);
    expect(plan.runtimeInvalidatedModules).toEqual([]);
    expect(plan.typeInvalidatedModules).toEqual([]);
    expect(plan.savedRuntimeModules).toEqual([
      "src/core.ts",
      "src/runtimeUser.ts",
      "src/typeUser.ts",
      "test/runtime.test.ts",
      "test/type-user.test.ts",
    ]);
  });

  test("interface-cutoff cuts off type-only dependents and downstream typechecks while keeping runtime value tests", () => {
    const plan = computeEarlyCutoffPlan(
      [
        {
          filePath: "src/core.ts",
          beforeText: "export type ID = string;\nexport function inc(x: number): number { return x + 1; }\n",
          afterText: "export type ID = string;\nexport function inc(x: number): number { return x + 2; }\n",
        },
      ],
      graph,
    );

    expect(plan.interfaceCutoffFiles).toEqual(["src/core.ts"]);
    // Value dependent + its test MUST run at runtime; type-only dependent is early-cut-off!
    expect(plan.runtimeInvalidatedModules).toEqual(["src/core.ts", "src/runtimeUser.ts", "test/runtime.test.ts"]);
    expect(plan.savedRuntimeModules).toEqual(["src/typeUser.ts", "test/type-user.test.ts"]);
    // Only src/core.ts itself needs typechecking; all downstream dependents early-cut-off!
    expect(plan.typeInvalidatedModules).toEqual(["src/core.ts"]);
    expect(plan.savedTypecheckModules).toEqual([
      "src/runtimeUser.ts",
      "src/typeUser.ts",
      "test/runtime.test.ts",
      "test/type-user.test.ts",
    ]);
  });

  test("interface-changed propagates to both value and type-only transitive dependents", () => {
    const plan = computeEarlyCutoffPlan(
      [
        {
          filePath: "src/core.ts",
          beforeText: "export type ID = string;\nexport function inc(x: number): number { return x + 1; }\n",
          afterText: "export type ID = number;\nexport function inc(x: number): number { return x + 1; }\n",
        },
      ],
      graph,
    );

    expect(plan.interfaceChangedFiles).toEqual(["src/core.ts"]);
    expect(plan.runtimeInvalidatedModules).toEqual([
      "src/core.ts",
      "src/runtimeUser.ts",
      "src/typeUser.ts",
      "test/runtime.test.ts",
      "test/type-user.test.ts",
    ]);
    expect(plan.typeInvalidatedModules).toEqual(plan.runtimeInvalidatedModules);
    expect(plan.savedTypecheckModules).toEqual([]);
  });

  test("CLI parser handles flags cleanly", () => {
    const args = parseInterfaceHashArgs(["--base", "HEAD~1", "--head", "HEAD", "--verify-tsc", "25", "--json"]);
    expect(args.base).toBe("HEAD~1");
    expect(args.head).toBe("HEAD");
    expect(args.verifyTsc).toBe(25);
    expect(args.json).toBe(true);
  });
});
