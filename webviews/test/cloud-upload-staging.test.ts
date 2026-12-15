import { expect, jest, test } from "bun:test";
import { uploadToMachine } from "../src/agent-session/acpmux/cloudUploads";

function host(chunkSize = 4) {
  const calls: [string, Record<string, unknown>][] = [];
  const uploads = new Map<string, { name: string; size: number; offset: number; data: string }>();
  const call = async (method: string, params: Record<string, unknown>): Promise<unknown> => {
    calls.push([method, params]);
    if (method === "chat.upload.begin") {
      const token = String(uploads.size);
      uploads.set(token, { name: String(params.name), size: Number(params.size), offset: 0, data: "" });
      return { token, size: params.size, chunkSize, ...(params.batch ? { batchToken: "selected-files" } : {}) };
    }
    const upload = uploads.get(String(params.token))!;
    if (method === "chat.upload.chunk") {
      expect(params.offset).toBe(upload.offset);
      const bytes = atob(String(params.data));
      upload.data += bytes;
      upload.offset += bytes.length;
      return { offset: upload.offset };
    }
    if (method === "chat.upload.finish") {
      expect(upload.offset).toBe(upload.size);
      return { path: `/session/${String(params.token)}/${upload.name}` };
    }
    return {};
  };
  return { calls, uploads, call };
}

test("uploads bounded chunks with offsets and finishes the original file", async () => {
  const native = host();
  const file = new File(["0123456789"], "notes.txt");
  Object.defineProperty(file, "arrayBuffer", {
    value: () => {
      throw new Error("whole file read");
    },
  });
  expect(await uploadToMachine([file], native.call)).toEqual({ paths: ["/session/0/notes.txt"] });
  expect(native.uploads.get("0")?.data).toBe("0123456789");
  expect(native.calls.filter(([method]) => method === "chat.upload.chunk").map(([, params]) => params.offset)).toEqual([
    0, 4, 8,
  ]);
  expect(native.calls.some(([method]) => method === "chat.upload")).toBe(false);
});

test("reports each file's progress after every chunk, for its tile", async () => {
  const native = host();
  const reports: [number, number][] = [];
  const files = [new File(["0123456789"], "a.mov"), new File(["01234567"], "b.mov")];
  await uploadToMachine(files, native.call, undefined, (index, done) => reports.push([index, done]));
  expect(reports).toEqual([
    [0, 0.4],
    [0, 0.8],
    [0, 1],
    [1, 0.5],
    [1, 1],
  ]);
});

test("does not impose a 64 MiB file or request limit and never reads the whole file", async () => {
  const size = 80 * 1024 * 1024;
  const file = new File([], "large.bin");
  Object.defineProperty(file, "size", { value: size });
  Object.defineProperty(file, "arrayBuffer", {
    value: () => {
      throw new Error("whole file read");
    },
  });
  Object.defineProperty(file, "slice", { value: (from: number, to: number) => new Blob([new Uint8Array(to - from)]) });
  let offset = 0;
  let chunks = 0;
  expect(
    await uploadToMachine([file], async (method, params) => {
      if (method === "chat.upload.begin") return { token: "large", size, chunkSize: 512 * 1024 };
      if (method === "chat.upload.chunk") {
        expect(params.offset).toBe(offset);
        const length = atob(String(params.data)).length;
        expect(length).toBeLessThanOrEqual(512 * 1024);
        offset += length;
        chunks++;
        return { offset };
      }
      if (method === "chat.upload.finish") return { path: "/session/large.bin" };
      throw new Error(`Unexpected method ${method}`);
    }),
  ).toEqual({ paths: ["/session/large.bin"] });
  expect(offset).toBe(size);
  expect(chunks).toBe(160);
});

test("a selected batch keeps every file, including repeated names and more than ten files", async () => {
  const native = host();
  const files = Array.from({ length: 12 }, () => new File(["x"], "notes.txt"));
  expect(await uploadToMachine(files, native.call)).toEqual({
    paths: files.map((_, index) => `/session/${index}/notes.txt`),
  });
  const begins = native.calls.filter(([method]) => method === "chat.upload.begin").map(([, params]) => params);
  expect(begins[0]?.batch).toEqual(files.map(({ name, size }) => ({ name, size })));
  expect(begins.slice(1).every((params) => params.batchToken === "selected-files")).toBe(true);
});

test("an invalid acknowledgement cancels staging and never finishes or falls back", async () => {
  const native = host();
  const result = await uploadToMachine([new File(["hello"], "notes.txt")], (method, params) =>
    method === "chat.upload.chunk" ? Promise.resolve({ offset: 99 }) : native.call(method, params),
  );
  expect(result).toEqual({ error: "The upload could not be completed." });
  expect(native.calls.map(([method]) => method)).toEqual(["chat.upload.begin", "chat.upload.cancel"]);
});

test("a failed chunk cancels once, preserving the native error", async () => {
  const native = host();
  const result = await uploadToMachine([new File(["hello"], "notes.txt")], (method, params) =>
    method === "chat.upload.chunk" ? Promise.reject(new Error("Disconnected")) : native.call(method, params),
  );
  expect(result).toEqual({ error: "Disconnected" });
  expect(native.calls.at(-1)?.[0]).toBe("chat.upload.cancel");
});

test("keeps completed paths when a later file fails to begin", async () => {
  const native = host();
  const result = await uploadToMachine(
    [new File(["one"], "one.txt"), new File(["two"], "two.txt")],
    async (method, params) => {
      if (method === "chat.upload.begin" && params.name === "two.txt") throw new Error("Disconnected");
      return native.call(method, params);
    },
  );
  expect(result).toEqual({ paths: ["/session/0/one.txt", ""], error: "Disconnected" });
});

test("only an unavailable staging method chooses legacy upload", async () => {
  const calls: string[] = [];
  const result = await uploadToMachine([new File(["hello"], "notes.txt")], async (method) => {
    calls.push(method);
    if (method === "chat.upload.begin") throw { code: "unsupported" };
    return { uploads: [{ path: "/session/notes.txt" }] };
  });
  expect(result).toEqual({ paths: ["/session/notes.txt"] });
  expect(calls).toEqual(["chat.upload.begin", "chat.upload"]);
});

test("a storage quota refusal stays a refusal, with no legacy bypass", async () => {
  const calls: string[] = [];
  const result = await uploadToMachine([new File(["hello"], "notes.txt")], async (method) => {
    calls.push(method);
    throw new Error("Storage quota exceeded");
  });
  expect(result).toEqual({ error: "Storage quota exceeded" });
  expect(calls).toEqual(["chat.upload.begin"]);
});

test("removing a chip during finish cancels the native transfer before finish answers", async () => {
  let subscriber: (() => void) | undefined;
  let removed = false;
  let subscriptions = 0;
  const cancelled = Object.assign(() => removed, {
    subscribe: (_index: number, listener: () => void) => {
      subscriber = listener;
      subscriptions++;
      return () => {
        subscriptions--;
      };
    },
  });
  let finishStarted!: () => void;
  const finishing = new Promise<void>((resolve) => {
    finishStarted = resolve;
  });
  let releaseFinish!: (value: unknown) => void;
  const finish = new Promise<unknown>((resolve) => {
    releaseFinish = resolve;
  });
  const calls: string[] = [];
  const uploading = uploadToMachine(
    [new File([], "empty.bin")],
    async (method) => {
      calls.push(method);
      if (method === "chat.upload.begin") return { token: "active", size: 0, chunkSize: 4 };
      if (method === "chat.upload.finish") {
        finishStarted();
        return finish;
      }
      return {};
    },
    cancelled,
  );
  try {
    await finishing;
    expect(subscriber).toBeDefined();
    removed = true;
    subscriber?.();
    expect(await uploading).toEqual({ paths: [""] });
    expect(calls).toEqual(["chat.upload.begin", "chat.upload.finish", "chat.upload.cancel"]);
    expect(subscriptions).toBe(0);
  } finally {
    releaseFinish({ path: "/session/empty.bin" });
    await uploading;
  }
});

test("native progress-owned finish can outlive an hour without a page elapsed cap", async () => {
  let entered!: () => void;
  const finishing = new Promise<void>((resolve) => {
    entered = resolve;
  });
  let release!: (value: unknown) => void;
  const finish = new Promise<unknown>((resolve) => {
    release = resolve;
  });
  const calls: string[] = [];
  jest.useFakeTimers();
  const uploading = uploadToMachine([new File([], "long.bin")], async (method) => {
    calls.push(method);
    if (method === "chat.upload.begin") return { token: "long", size: 0, chunkSize: 4 };
    if (method === "chat.upload.finish") {
      entered();
      return finish;
    }
    return {};
  });
  try {
    await finishing;
    // Native owns bounded idle/per-chunk failure. Elapsed time while it is active is not a cap.
    jest.advanceTimersByTime(2 * 60 * 60 * 1_000);
    release({ path: "/session/long.bin" });
    expect(await uploading).toEqual({ paths: ["/session/long.bin"] });
    expect(calls).toEqual(["chat.upload.begin", "chat.upload.finish"]);
  } finally {
    release({ path: "/session/long.bin" });
    await uploading;
    jest.useRealTimers();
  }
});

test("overlaps next-chunk slice encoding while the current chunk IPC is in flight", async () => {
  const sliced: [number, number][] = [];
  const file = new File(["abcdefghijkl"], "stream.bin");
  const origSlice = file.slice.bind(file);
  Object.defineProperty(file, "slice", {
    value: (start: number, end: number) => {
      sliced.push([start, end]);
      return origSlice(start, end);
    },
  });

  let releaseFirst!: () => void;
  const firstInFlight = new Promise<void>((resolve) => {
    releaseFirst = resolve;
  });
  let firstChunkArrived!: () => void;
  const arrived = new Promise<void>((resolve) => {
    firstChunkArrived = resolve;
  });

  const chunks: { offset: number; data: string }[] = [];
  const uploading = uploadToMachine([file], async (method, params) => {
    if (method === "chat.upload.begin") return { token: "pipe", size: 12, chunkSize: 4 };
    if (method === "chat.upload.chunk") {
      const offset = Number(params.offset);
      const bytes = atob(String(params.data));
      chunks.push({ offset, data: bytes });
      if (offset === 0) {
        firstChunkArrived();
        await firstInFlight;
      }
      return { offset: offset + bytes.length };
    }
    if (method === "chat.upload.finish") return { path: "/session/pipe/stream.bin" };
    return {};
  });

  await arrived;
  // While chunk 0 is still awaiting its host IPC reply, chunk 1 ([4, 8]) was already sliced for encoding,
  // and chunk 2 ([8, 12]) has not been touched yet (bounded to 1 slice of read-ahead).
  expect(sliced).toEqual([
    [0, 4],
    [4, 8],
  ]);
  expect(chunks).toEqual([{ offset: 0, data: "abcd" }]);

  releaseFirst();
  expect(await uploading).toEqual({ paths: ["/session/pipe/stream.bin"] });
  expect(sliced).toEqual([
    [0, 4],
    [4, 8],
    [8, 12],
  ]);
  expect(chunks.map((c) => c.data).join("")).toBe("abcdefghijkl");
});

test("cleans up buffered read-ahead cleanly when an earlier chunk fails", async () => {
  const file = new File(["abcdefgh"], "short.bin");
  const origSlice = file.slice.bind(file);
  Object.defineProperty(file, "slice", {
    value: (start: number, end: number) => {
      // Second slice returns truncated blob (would reject with upload.notRead if awaited).
      if (start === 4) return new Blob(["x"]);
      return origSlice(start, end);
    },
  });
  const calls: string[] = [];
  const result = await uploadToMachine([file], async (method) => {
    calls.push(method);
    if (method === "chat.upload.begin") return { token: "err", size: 8, chunkSize: 4 };
    if (method === "chat.upload.chunk") throw new Error("bridge reset");
    return {};
  });
  expect(result).toEqual({ error: "bridge reset" });
  expect(calls).toEqual(["chat.upload.begin", "chat.upload.chunk", "chat.upload.cancel"]);
});
