// l10n-allow-file: fixture file names and sample contents, not shipped UI.
// An in-memory `cmux.files.*` provider for the browser dev loop (`/files/?mock`) and the gallery.
import { pageError, type PageClient, type PageHandler } from "../shared/pageClient";
import {
  FilesOps,
  type FileEntry,
  type FileReadResult,
  type FileSaveResult,
  type GitBadge,
  type Listing,
  type RootInfo,
} from "./types";

/** A folder tree: a folder is an object of its children, a file is `null`. */
export type MockTree = { [name: string]: MockTree | null };

export const sampleTree: MockTree = {
  "color-playground": { "tokens.css": null },
  docs: { "architecture.md": null, "setup.md": null },
  src: {
    "app.ts": null,
    "imports.go": null,
    "only-imports.py": null,
  },
  "feature.md": null,
  "indent.py": null,
  "logo.png": null,
  "long.txt": null,
  "new-file.txt": null,
  "notes.txt": null,
  "page.html": null,
  "README.md": null,
  "wide.txt": null,
};

const sampleGit: Record<string, GitBadge> = {
  "src/app.ts": "M",
  "src/imports.go": "M",
  "src/only-imports.py": "M",
  "indent.py": "M",
  "logo.png": "M",
  "long.txt": "M",
  "new-file.txt": "U",
  "notes.txt": "M",
  "page.html": "M",
  "README.md": "M",
  "wide.txt": "M",
};

const sampleContents: Record<string, string> = {
  "feature.md": `Feature notes.\n\nThis file only exists on the feature branch.\n`,
  "README.md": `# cmux File Viewer\n\nRight-side file tree with **Monaco Editor** and **Markdown Viewer**.\n\n## Features\n\n- Collapsible right-hand file explorer with folder hover actions.\n- Back/forward navigation history and quick search.\n- Instant Preview / Source switch for Markdown files.\n`,
  "indent.py": `def greet(name):\n    if name:\n        return "hi " + name\n    return "hi"\n`,
  "src/app.ts": `export function boot(root: HTMLElement): void {\n  root.dataset.ready = "true";\n}\n`,
  "new-file.txt": `Draft notes for split surface exploration.\n`,
};

const samplePngDataUrl =
  "data:image/svg+xml;utf8," +
  encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="240"><rect width="240" height="240" fill="#3da35d"/></svg>',
  );

export class MockFilesProvider implements PageClient {
  readonly opened: string[] = [];
  readonly truncated = new Set<string>();
  openFailure?: string;
  private readonly contents = new Map<string, string>(Object.entries(sampleContents));

  constructor(
    private readonly tree: MockTree = sampleTree,
    private readonly root: RootInfo = { folder: "/Users/you/code/cmux-diff-test", name: "cmux-diff-test" },
    private readonly failure?: { code: string; message: string },
  ) {}

  async call<R>(op: string, params: unknown): Promise<R> {
    if (this.failure) throw pageError(this.failure.code, this.failure.message);
    const body = (params ?? {}) as { path?: unknown; text?: unknown };
    const path = String(body.path ?? "");
    switch (op) {
      case FilesOps.root:
        return this.root as R;
      case FilesOps.list:
        return this.list(path) as R;
      case FilesOps.read:
        return this.read(path) as R;
      case FilesOps.save:
        return this.save(path, String(body.text ?? "")) as R;
      case FilesOps.open:
        if (this.openFailure) throw pageError("cmux.files.open_failed", this.openFailure);
        this.opened.push(path);
        return undefined as R;
    }
    throw pageError("cmux.op.unknown", op);
  }

  async subscribe(): Promise<() => void> {
    return () => {};
  }

  handle(_op: string, _handler: PageHandler): () => void {
    return () => {};
  }

  private list(path: string): Listing {
    let node: MockTree | null | undefined = this.tree;
    for (const part of path ? path.split("/") : []) node = node?.[part];
    if (!node) throw pageError("cmux.files.not_found", path);
    const entries: FileEntry[] = Object.entries(node).map(([name, child]) => {
      const full = path ? `${path}/${name}` : name;
      const git = sampleGit[full];
      return {
        name,
        kind: child ? "directory" : "file",
        ...(git ? { git } : {}),
      };
    });
    entries.sort(
      (a, b) =>
        Number(b.kind === "directory") - Number(a.kind === "directory") ||
        a.name.toLowerCase().localeCompare(b.name.toLowerCase()),
    );
    return { entries, truncated: this.truncated.has(path) };
  }

  private read(path: string): FileReadResult {
    const name = path.split("/").pop() ?? path;
    if (path.endsWith(".png")) {
      return {
        path,
        name,
        text: "",
        hash: "mock-png",
        size: 1420,
        binary: true,
        readOnly: true,
        readOnlyReason: "binary",
        dataUrl: samplePngDataUrl,
      };
    }
    const text = this.contents.get(path) ?? `// ${path}\n`;
    return {
      path,
      name,
      text,
      hash: `mock-${text.length}`,
      size: new TextEncoder().encode(text).length,
      binary: false,
      readOnly: false,
    };
  }

  private save(path: string, text: string): FileSaveResult {
    this.contents.set(path, text);
    const parts = path.split("/").filter(Boolean);
    let node: MockTree = this.tree;
    for (let i = 0; i < parts.length - 1; i++) {
      const seg = parts[i]!;
      if (!node[seg] || typeof node[seg] !== "object") node[seg] = {};
      node = node[seg] as MockTree;
    }
    const leaf = parts[parts.length - 1];
    if (leaf && !(leaf in node)) node[leaf] = null;
    return { hash: `mock-${text.length}`, written: true };
  }
}
