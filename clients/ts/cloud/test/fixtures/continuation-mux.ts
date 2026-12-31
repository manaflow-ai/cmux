// Standalone, opt-in cross-repository check. Only the guest is a test double.
// The real mux starts with an empty environment and its in-memory freeze controller.
import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { once } from "node:events"
import { chmodSync, mkdtempSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs"
import { createServer } from "node:net"
import { tmpdir } from "node:os"
import { createInterface } from "node:readline"
import {
  CloudV3HttpError, IdempotencyConflictError, PromptOutbox, ReadCursorSync, StaleFencingEpochError,
  TailReplayClient, type CloudV3AuthContext
} from "../../src/index.ts"

function frame(value: unknown) {
  const body = Buffer.from(JSON.stringify(value))
  const prefix = Buffer.alloc(4)
  prefix.writeUInt32BE(body.length)
  return Buffer.concat([prefix, body])
}

async function check(ctx: CloudV3AuthContext, calls: string[]) {
  const request = { clientMsgId: "original", prompt: "continue" }
  const desktop = new PromptOutbox(ctx, { maxAttempts: 1 })
  const started = performance.now()
  const first = await desktop.send(request)
  const replyMs = Math.round(performance.now() - started)
  assert.equal(first.idempotent_replay, false)
  assert.equal(first.client_msg_id, request.clientMsgId)
  assert.equal(first.vm_id, ctx.vmId)
  assert.deepEqual(first.chunks.map(c => (c as { text: string }).text), ["reply 1", "complete"])

  // The second client knows the intent ID but has no response, local cache or ledger.
  const phone = new PromptOutbox(ctx, { maxAttempts: 1 })
  const replay = await phone.send(request)
  assert.equal(replay.idempotent_replay, true)
  assert.equal(replay.request_hash, first.request_hash)
  assert.deepEqual(replay.chunks, first.chunks)
  assert.deepEqual(calls, [request.clientMsgId])
  await assert.rejects(phone.send({ ...request, prompt: "different" }), IdempotencyConflictError)

  // Even a cached result must be fenced. Also deny a new intent before guest dispatch.
  for (const [bad, status] of [
    [{ ...ctx, fencingEpoch: () => ctx.fencingEpoch() - 1 }, 409],
    [{ ...ctx, tenantId: "outside" }, 403]
  ] as const) {
    await assert.rejects(new TailReplayClient(bad).hydrateTail(),
      e => e instanceof CloudV3HttpError && e.status === status)
    for (const clientMsgId of [request.clientMsgId, "refused"]) {
      await assert.rejects(new PromptOutbox(bad, { maxAttempts: 1 }).send({ ...request, clientMsgId }),
        e => status === 409 ? e instanceof StaleFencingEpochError : e instanceof CloudV3HttpError && e.status === 401)
    }
  }

  const history = new TailReplayClient(ctx)
  const tail = await history.hydrateTail(1)
  assert.equal(tail.vm_id, ctx.vmId)
  assert.deepEqual(tail.frames.map(f => f.seq), [2])
  await history.loadOlder(1)
  assert.deepEqual(history.getState().frames.map(f => f.payload), first.chunks)
  const read = new ReadCursorSync(ctx)
  read.markRead(2)
  await read.flush()
  assert.equal((await new ReadCursorSync(ctx).fetchCursor()).last_read_seq, 2)
  assert.deepEqual(calls, [request.clientMsgId])

  const next = await phone.send({ ...request, clientMsgId: "fresh" })
  assert.equal(next.idempotent_replay, false)
  assert.deepEqual(next.chunks.map(c => (c as { text: string }).text), ["reply 2", "complete"])
  await history.catchUpAfter(2)
  await history.catchUpAfter(2)
  assert.deepEqual(history.getState().frames.map(f => f.seq), [1, 2, 3, 4])
  assert.deepEqual(history.getState().frames.map(f => f.payload), [...first.chunks, ...next.chunks])
  assert.deepEqual(calls, [request.clientMsgId, "fresh"])
  return { replyMs, guestCalls: calls.length, bunVersion: Bun.version }
}

const path = process.argv[2]
assert(path, "pass the path to the local cmux-acpmux-v3-mux executable")
const mux = realpathSync(path)
const dir = mkdtempSync(realpathSync(tmpdir()) + "/cmux-v3-")
const calls: string[] = []
const listener = createServer(socket => {
  let input = Buffer.alloc(0)
  socket.on("data", chunk => {
    input = Buffer.concat([input, Buffer.from(chunk)])
    if (input.length < 4 || input.length < 4 + input.readUInt32BE()) return
    const { id, params } = JSON.parse(input.subarray(4).toString())
    calls.push(params.prompt === "continue" ? id : "unexpected prompt")
    socket.write(frame({ jsonrpc: "2.0", id, event: "chunk", seq: 0, done: false, text: "reply " + calls.length }))
    socket.end(frame({ jsonrpc: "2.0", id, event: "done", seq: 1, done: true, text: "complete" }))
  })
})

try {
  const guest = dir + "/guest"
  listener.listen(guest)
  await once(listener, "listening")
  chmodSync(guest, 0o600)
  const hub = crypto.randomUUID()
  const token = crypto.randomUUID()
  writeFileSync(dir + "/hub", hub, { mode: 0o600 })
  const server = spawn(mux, [
    "serve", "--socket-dir", dir, "--health-listen", "127.0.0.1:0", "--hub-token-file", dir + "/hub"
  ], { env: { HOME: dir }, stdio: ["ignore", "ignore", "pipe"] })
  const exited = once(server, "exit")
  const timeout = setTimeout(() => server.kill("SIGKILL"), 15000)
  let result
  try {
    let baseUrl = ""
    for await (const line of createInterface({ input: server.stderr })) {
      const ready = line.match(/ ready uds=.* health=(127\.0\.0\.1:\d+) /)
      if (ready) {
        baseUrl = "http://" + ready[1]
        break
      }
    }
    assert(baseUrl, "local mux did not become ready")
    if (process.platform === "linux") {
      // A native launcher could exec another image after the initial file check.
      const running = statSync(`/proc/${server.pid}/exe`, { bigint: true })
      const supplied = statSync(mux, { bigint: true })
      assert.deepEqual([running.dev, running.ino], [supplied.dev, supplied.ino], "different running mux image")
    }
    const vmId = "home-1", tenantId = "owner", epoch = 7
    const registered = await fetch(baseUrl + "/v1/homes/register", {
      method: "POST",
      headers: { "content-type": "application/json", authorization: "Bearer " + hub },
      body: JSON.stringify({
        vm_id: vmId, tenant_id: tenantId, machine_name: "fixture", bearer_token: token,
        initial_fencing_epoch: epoch, initially_frozen: false, endpoint: { kind: "uds", socket_path: guest }
      })
    })
    assert.equal(registered.status, 201)
    result = await check({ baseUrl, vmId, tenantId, token: () => token, rpcBearerToken: () => hub, fencingEpoch: () => epoch }, calls)
  } finally {
    server.kill()
    await exited
    clearTimeout(timeout)
  }
  assert.equal(server.exitCode, 0, "mux did not shut down cleanly")
  console.log(JSON.stringify(result))
} finally {
  listener.close()
  rmSync(dir, { recursive: true, force: true })
}
