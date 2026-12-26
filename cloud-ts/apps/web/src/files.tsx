import { useCallback, useEffect, useRef, useState } from "react";
import { apiFetch } from "./api/http.ts";
import { watchEvents } from "./events.ts";
import "./io.css";
import { HOSTED } from "./mode.ts";
import type { FsEntry, FsListed } from "@cloud-ts/protocol/ext/index";

// A machine's files: browse, preview, edit a text file, upload (button or drop), download,
// new folder, rename, delete. The listing follows the machine live through the watch stream. Self-contained:
//
//   <Files machineId path? />      `path` is where to start (default: the machine's home)

const UPLOAD_SLICE = 32 << 20; // one request per slice, so no single request body is huge
const PREVIEW_BYTES = 256 * 1024;

function api(machineId: string, op: string, params: Record<string, string | undefined> = {}) {
  const q = new URLSearchParams(HOSTED ? "" : location.search); // the local app: carries ?token= when the page has one
  for (const [k, v] of Object.entries(params)) if (v !== undefined) q.set(k, v);
  return `/v1/machines/${encodeURIComponent(machineId)}/files/${op}?${q}`;
}

async function call<T>(r: Promise<Response>): Promise<T> {
  const res = await r;
  const j = (await res.json().catch(() => ({}))) as T & { error?: string };
  if (!res.ok) throw new Error(j.error ?? res.statusText);
  return j;
}

/** Gives the bytes to the browser to keep. As plain bytes: nothing of a machine may open as a page of this origin. */
function save(name: string, bytes: Blob) {
  const url = URL.createObjectURL(new Blob([bytes], { type: "application/octet-stream" }));
  const a = document.createElement("a");
  a.href = url;
  a.download = name;
  document.body.append(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

const size = (n: number) => (n < 1024 ? `${n} B` : n < 1 << 20 ? `${(n / 1024).toFixed(1)} KB` : n < 1 << 30 ? `${(n / (1 << 20)).toFixed(1)} MB` : `${(n / (1 << 30)).toFixed(2)} GB`);

export function Files(p: { machineId: string; path?: string }) {
  const [dir, setDir] = useState(p.path ?? "~");
  const [home, setHome] = useState<string | null>(null);
  const [list, setList] = useState<FsListed | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [preview, setPreview] = useState<{ entry: FsEntry; text: string; cut: boolean; binary: boolean } | null>(null);
  const [edit, setEdit] = useState<string | null>(null); // the edited text of the previewed file
  const [drop, setDrop] = useState(false);
  const picker = useRef<HTMLInputElement>(null);

  const load = useCallback(
    async (path: string) => {
      try {
        const l = await call<FsListed>(apiFetch(api(p.machineId, "list", { path })));
        setList(l);
        setError(null);
      } catch (e) {
        setError((e as Error).message);
      }
    },
    [p.machineId],
  );

  useEffect(() => {
    void call<FsEntry>(apiFetch(api(p.machineId, "stat", { path: "~" })))
      .then((e) => setHome(e.path))
      .catch(() => {});
  }, [p.machineId]);

  // Load the folder, then follow it: any change there reloads the listing.
  useEffect(() => {
    setPreview(null);
    setEdit(null);
    void load(dir);
    let timer: ReturnType<typeof setTimeout> | null = null;
    const changed = () => {
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => void load(dir), 80);
    };
    const url = api(p.machineId, "watch", { path: dir });
    let stop: () => void;
    if (HOSTED) stop = watchEvents(url, changed);
    else {
      const es = new EventSource(url);
      es.onmessage = changed;
      stop = () => es.close();
    }
    return () => {
      stop();
      if (timer) clearTimeout(timer);
    };
  }, [p.machineId, dir, load]);

  const cwd = list?.path ?? dir;
  const act = async (label: string, f: () => Promise<unknown>) => {
    setBusy(label);
    try {
      await f();
      setError(null);
    } catch (e) {
      setError((e as Error).message);
    }
    setBusy(null);
    void load(dir);
  };
  const post = (op: string, body: object) => call(apiFetch(api(p.machineId, op), { method: "POST", body: JSON.stringify(body) }));

  const upload = (files: File[]) =>
    act("Uploading…", async () => {
      for (const f of files) {
        const path = `${cwd}/${f.name}`;
        for (let at = 0, first = true; first || at < f.size; at += UPLOAD_SLICE, first = false) {
          setBusy(`Uploading ${f.name}${f.size > UPLOAD_SLICE ? ` ${Math.round((at / f.size) * 100)}%` : ""}…`);
          await call(apiFetch(api(p.machineId, "content", { path, append: first ? undefined : "1" }), { method: "PUT", body: f.slice(at, at + UPLOAD_SLICE) }));
        }
      }
    });

  const open = async (e: FsEntry) => {
    if (e.type === "dir" || (e.type === "symlink" && !(await isFile(e)))) return setDir(e.path);
    try {
      const r = await apiFetch(api(p.machineId, "content", { path: e.path, length: String(PREVIEW_BYTES) }));
      if (!r.ok) throw new Error(((await r.json().catch(() => ({}))) as { error?: string }).error ?? r.statusText);
      const bytes = new Uint8Array(await r.arrayBuffer());
      const binary = bytes.subarray(0, 4096).includes(0);
      setEdit(null);
      setPreview({ entry: e, text: binary ? "(binary file: download it to open)" : new TextDecoder().decode(bytes), cut: !binary && e.size > bytes.length, binary });
    } catch (err) {
      setError((err as Error).message);
    }
  };
  const download = async (e: FsEntry) => {
    setBusy(`Downloading ${e.name}…`);
    try {
      const r = await apiFetch(api(p.machineId, "content", { path: e.path, download: "1" }));
      if (!r.ok) throw new Error(((await r.json().catch(() => ({}))) as { error?: string }).error ?? r.statusText);
      save(e.name, await r.blob());
      setError(null);
    } catch (err) {
      setError((err as Error).message);
    }
    setBusy(null);
  };
  const saveEdit = () =>
    preview &&
    edit !== null &&
    act("Saving…", async () => {
      await call(apiFetch(api(p.machineId, "content", { path: preview.entry.path }), { method: "PUT", body: edit }));
      setPreview({ ...preview, text: edit });
      setEdit(null);
    });
  const newFile = () => {
    const name = prompt("New file name");
    if (!name) return;
    const path = `${cwd}/${name}`;
    void act("Creating…", async () => {
      await call(apiFetch(api(p.machineId, "content", { path }), { method: "PUT", body: "" }));
      setPreview({ entry: { name, path, type: "file", size: 0, mtime: Date.now() } as FsEntry, text: "", cut: false, binary: false });
      setEdit("");
    });
  };
  const isFile = (e: FsEntry) =>
    apiFetch(api(p.machineId, "content", { path: e.path, length: "0" })).then(
      (r) => r.ok,
      () => false,
    );

  // Breadcrumbs: under the home they start at "~".
  const underHome = !!home && (cwd === home || cwd.startsWith(`${home}/`));
  const rel = underHome ? cwd.slice(home!.length) : cwd;
  const parts = rel.split("/").filter(Boolean);
  const base = underHome ? home! : "";
  const up = cwd === home || cwd === "/" ? null : cwd.slice(0, cwd.lastIndexOf("/")) || "/";

  return (
    <div
      className={`io-files ${drop ? "drop" : ""}`}
      onDragOver={(e) => (e.preventDefault(), setDrop(true))}
      onDragLeave={() => setDrop(false)}
      onDrop={(e) => {
        e.preventDefault();
        setDrop(false);
        if (e.dataTransfer.files.length) void upload(Array.from(e.dataTransfer.files));
      }}
    >
      <div className="io-bar">
        <div className="io-crumbs">
          <a onClick={() => setDir(underHome ? home! : "/")}>{underHome ? "~" : "/"}</a>
          {parts.map((part, i) => (
            <span key={i}>
              {" / "}
              <a onClick={() => setDir(`${base}/${parts.slice(0, i + 1).join("/")}`)}>{part}</a>
            </span>
          ))}
        </div>
        <button disabled={!up} onClick={() => up && setDir(up)}>
          Up
        </button>
        <button
          onClick={() => {
            const name = prompt("New folder name");
            if (name) void act("Creating…", () => post("mkdir", { path: `${cwd}/${name}` }));
          }}
        >
          New folder
        </button>
        <button onClick={newFile}>New file</button>
        <button onClick={() => picker.current?.click()}>Upload</button>
        <input ref={picker} type="file" multiple hidden onChange={(e) => (e.target.files?.length && void upload(Array.from(e.target.files)), (e.target.value = ""))} />
      </div>
      {busy && <div className="io-note">{busy}</div>}
      {error && <div className="io-note error">{error}</div>}
      <div className="io-list">
        {list?.entries.map((e) => (
          <div key={e.path} className={`io-file ${preview?.entry.path === e.path ? "sel" : ""}`}>
            <span className="name" onClick={() => void open(e)}>
              {e.type === "dir" ? "▸ " : ""}
              {e.name}
              {e.type === "dir" ? "/" : e.type === "symlink" ? ` → ${e.target ?? "?"}` : ""}
            </span>
            <span className="meta">{e.type === "file" ? size(e.size) : ""}</span>
            <span className="meta">{new Date(e.mtime).toLocaleString()}</span>
            <span className="acts">
              {e.type === "file" && HOSTED && (
                <button disabled={!!busy} onClick={() => void download(e)}>
                  Download
                </button>
              )}
              {e.type === "file" && !HOSTED && (
                <a href={api(p.machineId, "content", { path: e.path, download: "1" })} download={e.name}>
                  Download
                </a>
              )}
              <button
                onClick={() => {
                  const name = prompt("Rename to", e.name);
                  if (name && name !== e.name) void act("Renaming…", () => post("rename", { from: e.path, to: `${cwd}/${name}` }));
                }}
              >
                Rename
              </button>
              <button
                onClick={() => {
                  if (confirm(`Delete ${e.name}${e.type === "dir" ? " and everything in it" : ""}?`))
                    void act("Deleting…", () => post("delete", { path: e.path, recursive: e.type === "dir" }));
                }}
              >
                Delete
              </button>
            </span>
          </div>
        ))}
        {list && !list.entries.length && <div className="io-note">Empty folder. Drop files here to upload.</div>}
        {list?.truncated && <div className="io-note">Showing the first {list.entries.length} entries.</div>}
      </div>
      {preview && (
        <div className="io-bar io-preview-bar">
          <span className="io-crumbs">{preview.entry.name}</span>
          {edit === null ? (
            // A file shown only in part cannot be saved back whole, so it is not editable here.
            !preview.binary &&
            !preview.cut && <button onClick={() => setEdit(preview.text)}>Edit</button>
          ) : (
            <>
              <button disabled={edit === preview.text || !!busy} onClick={() => void saveEdit()}>
                Save
              </button>
              <button onClick={() => setEdit(null)}>Cancel</button>
            </>
          )}
          <button onClick={() => (setPreview(null), setEdit(null))}>Close</button>
        </div>
      )}
      {preview && edit !== null && (
        <textarea
          className="io-preview io-edit"
          aria-label={`Edit ${preview.entry.name}`}
          spellCheck={false}
          value={edit}
          onChange={(e) => setEdit(e.target.value)}
          onKeyDown={(e) => {
            if ((e.metaKey || e.ctrlKey) && e.key === "s") {
              e.preventDefault();
              void saveEdit();
            }
          }}
        />
      )}
      {preview && edit === null && (
        <pre className="io-preview">
          {preview.text}
          {preview.cut ? `\n… (first ${size(PREVIEW_BYTES)} of ${size(preview.entry.size)})` : ""}
        </pre>
      )}
    </div>
  );
}
