// Stand-in for Stack's `GET /teams`, for scripts/fault-proof/remote.ts only (a preview Worker, deleted after the run).
// Stateless: the caller's token names the user (`sub`), and the user's name says how this stand-in treats them:
//   slow<ms>-...        answers after <ms>
//   fail<status>-...    always answers <status>
//   okuntil<epochms>-.. answers until that time, then 503
//   anything else       answers at once
// The answer is always one team whose id is the `sub` itself. No signature check: the Worker under test verified the
// token before it asked.
export default {
  async fetch(req) {
    if (new URL(req.url).pathname !== "/teams") return new Response("not found", { status: 404 })
    const tok = req.headers.get("x-stack-access-token") ?? ""
    let sub = ""
    try {
      sub = JSON.parse(atob((tok.split(".")[1] ?? "").replace(/-/g, "+").replace(/_/g, "/"))).sub ?? ""
    } catch {}
    const slow = sub.match(/^slow(\d+)-/)
    const fail = sub.match(/^fail(\d+)-/)
    const until = sub.match(/^okuntil(\d+)-/)
    if (fail) return new Response("stand-in failure", { status: Number(fail[1]) })
    if (until && Date.now() > Number(until[1])) return new Response("stand-in outage", { status: 503 })
    if (slow) await new Promise((r) => setTimeout(r, Number(slow[1])))
    return Response.json({ items: sub ? [{ id: sub }] : [] })
  }
}
