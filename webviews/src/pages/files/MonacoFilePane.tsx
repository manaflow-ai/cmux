// Lazily mounts Monaco Editor (monaco-editor 0.57 + Monarch syntax grammars) edge-to-edge inside
// the Files main stage with transparent cmux themes, indent guides, and Cmd+S save.
import { getMediaQuery } from "../../ui/mediaQuery";
import { observeRootAttributes } from "../../ui/rootAttributeObserver";
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useEffect, useRef } from "react";
import type * as Monaco from "monaco-editor/editor/editor.api.js";
import { installStickyScrollClip } from "../editor/stickyScrollClip";
import type { ActiveFileState } from "./store";

let monacoPromise: Promise<typeof Monaco> | null = null;
function loadMonaco(): Promise<typeof Monaco> {
  if (!monacoPromise) {
    monacoPromise = (async () => {
      const scope = globalThis as typeof globalThis & { MonacoEnvironment?: Monaco.Environment };
      if (!scope.MonacoEnvironment) {
        scope.MonacoEnvironment = {
          getWorker: () =>
            ({
              postMessage() {},
              terminate() {},
              addEventListener() {},
              removeEventListener() {},
              dispatchEvent() {
                return false;
              },
              onmessage: null,
              onerror: null,
            }) as unknown as Worker,
        };
      }
      const mod = await import("monaco-editor/editor/editor.api.js");
      await import("monaco-editor/features/register.all.js");
      await import("monaco-editor/basic-languages/monaco.contribution.js");
      defineCmuxThemes(mod);
      return mod;
    })().catch((error) => {
      monacoPromise = null;
      throw error;
    });
  }
  return monacoPromise;
}

const DARK_THEME = "cmux-files-dark";
const LIGHT_THEME = "cmux-files-light";

function defineCmuxThemes(monaco: typeof Monaco): void {
  monaco.editor.defineTheme(DARK_THEME, {
    base: "vs-dark",
    inherit: true,
    rules: [],
    colors: {
      "editor.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorGutter.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorLineNumber.foreground": "#ffffff4d", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorLineNumber.activeForeground": "#ffffffcc", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editor.lineHighlightBackground": "#ffffff0c", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorIndentGuide.background1": "#ffffff18", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorIndentGuide.activeBackground1": "#ffffff33", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScroll.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScrollGutter.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScrollHover.background": "#ffffff0f", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorMarkerNavigation.background": "#1e1e1eff", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScroll.border": "#ffffff14", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScroll.shadow": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "minimap.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
    },
  });
  monaco.editor.defineTheme(LIGHT_THEME, {
    base: "vs",
    inherit: true,
    rules: [],
    colors: {
      "editor.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorGutter.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorLineNumber.foreground": "#0000004d", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorLineNumber.activeForeground": "#000000cc", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editor.lineHighlightBackground": "#00000009", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorIndentGuide.background1": "#00000018", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorIndentGuide.activeBackground1": "#00000033", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScroll.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScrollGutter.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScrollHover.background": "#0000000f", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorMarkerNavigation.background": "#ffffffff", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScroll.border": "#00000014", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "editorStickyScroll.shadow": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
      "minimap.background": "#00000000", // colour-allow: Monaco defineTheme requires literal #RRGGBBAA hex
    },
  });
}

function currentTheme(): string {
  const scheme = getComputedStyle(document.documentElement).colorScheme.trim();
  const dark =
    scheme === "dark"
      ? true
      : scheme === "light"
        ? false
        : (getMediaQuery("(prefers-color-scheme: dark)")?.matches ?? true);
  return dark ? DARK_THEME : LIGHT_THEME;
}

const EXT_LANG: Record<string, string> = {
  ts: "typescript",
  tsx: "typescript",
  mts: "typescript",
  js: "javascript",
  jsx: "javascript",
  mjs: "javascript",
  swift: "swift",
  rs: "rust",
  py: "python",
  go: "go",
  css: "css",
  scss: "scss",
  html: "html",
  xml: "xml",
  svg: "xml",
  json: "json",
  md: "markdown",
  mdx: "markdown",
  markdown: "markdown",
  sh: "shell",
  bash: "shell",
  zsh: "shell",
  yml: "yaml",
  yaml: "yaml",
  toml: "ini",
  sql: "sql",
  c: "c",
  h: "c",
  cpp: "cpp",
  cc: "cpp",
  dockerfile: "dockerfile",
};

function languageForPath(path: string): string {
  const base = path.split("/").pop()?.toLowerCase() ?? "";
  if (base === "dockerfile") return "dockerfile";
  const dot = base.lastIndexOf(".");
  const ext = dot > 0 ? base.slice(dot + 1) : "";
  return EXT_LANG[ext] ?? "plaintext";
}

export function MonacoFilePane({
  file,
  wordWrap = false,
  minimap = false,
  onChange,
  onSave,
}: {
  file: ActiveFileState;
  wordWrap?: boolean;
  minimap?: boolean;
  onChange(text: string): void;
  onSave(): void;
}) {
  const hostRef = useRef<HTMLDivElement | null>(null);
  const editorRef = useRef<Monaco.editor.IStandaloneCodeEditor | null>(null);
  const monacoRef = useRef<typeof Monaco | null>(null);
  const loadedKeyRef = useRef<string>("");
  const applyingRef = useRef(false);
  const initialRef = useRef({ file, wordWrap, minimap });
  const callbacksRef = useRef({ onChange, onSave });

  useEffect(() => {
    callbacksRef.current = { onChange, onSave };
  }, [onChange, onSave]);

  useEffect(() => {
    initialRef.current = { file, wordWrap, minimap };
  }, [file, wordWrap, minimap]);

  useEffect(() => {
    const el = hostRef.current;
    if (!el) return;
    let cancelled = false;
    const disposables: Monaco.IDisposable[] = [];

    const scheme = getMediaQuery("(prefers-color-scheme: dark)");
    const syncTheme = () => monacoRef.current?.editor.setTheme(currentTheme());
    scheme?.addEventListener("change", syncTheme);
    const stopRoot = observeRootAttributes(
      typeof document !== "undefined" ? document : undefined,
      ["style", "class", "data-theme"],
      syncTheme,
    );

    void loadMonaco()
      .then((monaco) => {
        if (cancelled || !hostRef.current) return;
        monacoRef.current = monaco;
        const snapshot = initialRef.current;
        const model = monaco.editor.createModel(snapshot.file.text, languageForPath(snapshot.file.path));
        const editor = monaco.editor.create(hostRef.current, {
          model,
          theme: currentTheme(),
          readOnly: snapshot.file.readOnly,
          automaticLayout: false,
          fontSize: 13,
          lineHeight: 21,
          fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Monaco, "SF Mono", monospace',
          wordWrap: snapshot.wordWrap ? "on" : "off",
          minimap: { enabled: snapshot.minimap },
          stickyScroll: { enabled: true, maxLineCount: 4 },
          fixedOverflowWidgets: true,
          scrollBeyondLastLine: false,
          renderLineHighlight: "line",
          guides: { indentation: true, highlightActiveIndentation: true },
          padding: { top: 8, bottom: 24 },
          overviewRulerLanes: 0,
          overviewRulerBorder: false,
          hideCursorInOverviewRuler: true,
          scrollbar: { verticalScrollbarSize: 8, horizontalScrollbarSize: 8 },
        });
        editorRef.current = editor;
        loadedKeyRef.current = `${snapshot.file.path}::${snapshot.file.loadSeq}`;

        // Drive Monaco layout synchronously pre-paint via the shared ResizeObserver hub instead of
        // Monaco's automaticLayout (which defers subsequent resizes to the next animation frame).
        const host = hostRef.current;
        const doc = host.ownerDocument;
        let lastWidth = -1;
        let lastHeight = -1;
        let pendingLayout = false;
        // Phase 1 reads dimensions cleanly; Phase 2 applies `editor.layout` before paint.
        const syncLayout = (entry?: ResizeObserverEntry): (() => void) | undefined => {
          if (isPageHidden(doc)) {
            pendingLayout = true;
            return;
          }
          const rawW = entry?.contentRect?.width;
          const rawH = entry?.contentRect?.height;
          const width = Math.round(rawW && rawW > 0 ? rawW : host.clientWidth);
          const height = Math.round(rawH && rawH > 0 ? rawH : host.clientHeight);
          if (width <= 0 || height <= 0) return;
          if (width === lastWidth && height === lastHeight) return;
          lastWidth = width;
          lastHeight = height;
          return () => {
            if (!cancelled) editor.layout({ width, height });
          };
        };
        const stopResize = observeElementResize(host, syncLayout);
        const stopVisibility = onPageVisibilityChange((hidden) => {
          if (!hidden && pendingLayout) {
            pendingLayout = false;
            syncLayout()?.();
          }
        }, doc);
        syncLayout()?.();

        disposables.push(
          { dispose: stopResize },
          { dispose: stopVisibility },
          { dispose: installStickyScrollClip(editor.getContainerDomNode()) },
          editor.onDidChangeModelContent(() => {
            if (applyingRef.current) return;
            callbacksRef.current.onChange(editor.getValue());
          }),
        );
        editor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyS, () => {
          callbacksRef.current.onSave();
        });
      })
      .catch(() => {
        // Transient chunk/init failure already cleared monacoPromise for the next mount.
      });

    return () => {
      cancelled = true;
      scheme?.removeEventListener("change", syncTheme);
      stopRoot();
      for (const d of disposables) d.dispose();
      const editor = editorRef.current;
      const model = editor?.getModel();
      editor?.dispose();
      model?.dispose();
      editorRef.current = null;
      loadedKeyRef.current = "";
    };
  }, []);

  useEffect(() => {
    const editor = editorRef.current;
    const monaco = monacoRef.current;
    if (!editor || !monaco || file.loading) return;
    const key = `${file.path}::${file.loadSeq}`;
    if (loadedKeyRef.current === key) return;
    loadedKeyRef.current = key;
    const prev = editor.getModel();
    const next = monaco.editor.createModel(file.text, languageForPath(file.path));
    applyingRef.current = true;
    editor.setModel(next);
    editor.updateOptions({ readOnly: file.readOnly });
    applyingRef.current = false;
    prev?.dispose();
  }, [file.path, file.loadSeq, file.text, file.readOnly, file.loading]);

  useEffect(() => {
    editorRef.current?.updateOptions({
      wordWrap: wordWrap ? "on" : "off",
      minimap: { enabled: minimap },
    });
  }, [wordWrap, minimap]);

  return (
    <div className="fv-monaco">
      <div className="fv-monaco-host" ref={hostRef} />
    </div>
  );
}
