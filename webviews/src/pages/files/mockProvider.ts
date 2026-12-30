// l10n-allow-file: fixture file names and sample contents, not shipped UI.
// An in-memory `cmux.files.*` provider for the browser dev loop (`/files/?mock`) and the gallery.
import { utf8ByteLength } from "../../ui/utf8";
import { pageError, type PageClient, type PageHandler } from "../shared/pageClient";
import {
  FilesOps,
  type ChooseFolderResult,
  type FileEntry,
  type FileReadResult,
  type FileSaveResult,
  type GitBadge,
  type GitStatusResult,
  type Listing,
  type RecentFolderItem,
  type RecentFoldersResult,
  type RootInfo,
  type RootResponse,
} from "./types";

/** A folder tree: a folder is an object of its children, a file is `null`. */
export type MockTree = { [name: string]: MockTree | null };

export const sampleTree: MockTree = {
  ".github": { workflows: { "ci.yml": null } },
  docs: { "architecture.md": null, "setup.md": null },
  src: {
    components: { "Button.tsx": null, "Tree.tsx": null },
    "main.ts": null,
    "store.ts": null,
  },
  ".gitignore": null,
  "package.json": null,
  "README.md": null,
  "tsconfig.json": null,
};

const sampleContents: Record<string, string> = {
  "README.md": `# cmux File Viewer\n\nRight-side file tree with **Monaco Editor** and **Markdown Viewer**.\n\n## Features\n\n- Collapsible right-hand file explorer with folder hover actions.\n- Back/forward navigation history and quick search.\n- Instant Preview / Source switch for Markdown files.\n`,
  "docs/architecture.md": `# Architecture\n\nFiles open through \`FileTreePageProvider\` with path containment checks.\n`,
  "src/main.ts": `export function boot(root: HTMLElement): void {\n  root.dataset.ready = "true";\n}\n`,
  "src/components/Button.tsx": `export function Button({ label, onClick }: { label: string; onClick(): void }) {\n  return <button type="button" onClick={onClick}>{label}</button>;\n}\n`,
};

export class MockFilesProvider implements PageClient {
  readonly opened: string[] = [];
  readonly dragged: string[] = [];
  readonly truncated = new Set<string>();
  gitStatuses: Record<string, GitBadge> = {};
  recentFolders: RecentFolderItem[] = [];
  pickedFolder?: RootInfo;
  openFailure?: string;
  private readonly contents = new Map<string, string>(Object.entries(sampleContents));
  private currentRoot: RootResponse;

  constructor(
    private readonly tree: MockTree = sampleTree,
    root: RootResponse = { folder: "/Users/you/code/app", name: "app", home: "/Users/you" },
    private readonly failure?: { code: string; message: string },
  ) {
    this.currentRoot = root;
  }

  async call<R>(op: string, params: unknown): Promise<R> {
    if (this.failure) throw pageError(this.failure.code, this.failure.message);
    const body = (params ?? {}) as { path?: unknown; folderPath?: unknown; text?: unknown };
    const path = String(body.path ?? "");
    switch (op) {
      case FilesOps.root:
        return this.currentRoot as R;
      case FilesOps.list:
        return this.list(path) as R;
      case FilesOps.read:
        return this.read(path) as R;
      case FilesOps.save:
        return this.save(path, String(body.text ?? "")) as R;
      case FilesOps.mkdir:
        return this.mkdir(path) as R;
      case FilesOps.gitStatus:
        return { statuses: { ...this.gitStatuses } } as GitStatusResult as R;
      case FilesOps.recentFolders:
        return {
          home: this.currentRoot.home ?? "/Users/you",
          items: [...this.recentFolders],
        } as RecentFoldersResult as R;
      case FilesOps.chooseFolder: {
        if (!this.pickedFolder) return { cancelled: true } as ChooseFolderResult as R;
        this.currentRoot = { ...this.currentRoot, folder: this.pickedFolder.folder, name: this.pickedFolder.name };
        return { folder: this.pickedFolder.folder, name: this.pickedFolder.name } as ChooseFolderResult as R;
      }
      case FilesOps.openFolder: {
        const name = path.split("/").filter(Boolean).pop() ?? "/";
        this.currentRoot = { ...this.currentRoot, folder: path, name };
        return { folder: path, name } as RootInfo as R;
      }
      case FilesOps.startDrag: {
        const target = typeof body.folderPath === "string" ? body.folderPath : path;
        this.dragged.push(target);
        return { awaited: true } as R;
      }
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
    const entries: FileEntry[] = Object.entries(node).map(([name, child]) => ({
      name,
      kind: child ? "directory" : "file",
    }));
    entries.sort(
      (a, b) =>
        Number(b.kind === "directory") - Number(a.kind === "directory") ||
        a.name.toLowerCase().localeCompare(b.name.toLowerCase()),
    );
    return { entries, truncated: this.truncated.has(path) };
  }

  private read(path: string): FileReadResult {
    const name = path.split("/").pop() ?? path;
    const text = this.contents.get(path) ?? `// ${path}\n`;
    return {
      path,
      name,
      text,
      hash: `mock-${text.length}`,
      size: utf8ByteLength(text),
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

  private mkdir(path: string): null {
    const parts = path.split("/").filter(Boolean);
    if (!parts.length) throw pageError("cmux.files.open_failed", "Invalid folder path.");
    let node: MockTree = this.tree;
    for (let i = 0; i < parts.length - 1; i++) {
      const seg = parts[i]!;
      const next = node[seg];
      if (!next || typeof next !== "object") throw pageError("cmux.files.open_failed", "Parent folder not found.");
      node = next;
    }
    const leaf = parts[parts.length - 1]!;
    if (leaf in node) throw pageError("cmux.files.open_failed", "A folder with that name already exists.");
    node[leaf] = {};
    return null;
  }
}
