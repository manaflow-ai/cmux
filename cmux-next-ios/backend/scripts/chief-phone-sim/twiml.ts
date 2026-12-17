// The TwiML the simulator understands: a flat list of verbs, each with its attributes, text and children.
// Enough for what the Worker answers (Say, Pause, Gather, Record, Connect/Stream, Hangup, Reject); not a general
// XML parser.

export interface Verb {
  readonly name: string
  readonly attrs: Readonly<Record<string, string>>
  readonly text: string
  readonly children: ReadonlyArray<Verb>
}

const unescape = (s: string) => s.replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&amp;/g, "&")

const attrsOf = (raw: string): Record<string, string> => {
  const out: Record<string, string> = {}
  for (const m of raw.matchAll(/([A-Za-z_:][\w:.-]*)\s*=\s*"([^"]*)"/g)) out[m[1]!] = unescape(m[2]!)
  return out
}

/** The verbs inside `<Response>`, in order. */
export const parseTwiml = (doc: string): Array<Verb> => {
  const body = /<Response>([\s\S]*)<\/Response>/.exec(doc)?.[1]
  if (body === undefined) throw new Error(`not TwiML: ${doc.slice(0, 120)}`)
  return parseVerbs(body)
}

const parseVerbs = (s: string): Array<Verb> => {
  const out: Array<Verb> = []
  let rest = s.trim()
  while (rest.length) {
    const open = /^<([A-Za-z]+)((?:\s+[^>]*?)?)(\/?)>/.exec(rest)
    if (!open) throw new Error(`unexpected TwiML near: ${rest.slice(0, 60)}`)
    const [whole, name, rawAttrs, selfClosing] = open
    rest = rest.slice(whole.length)
    if (selfClosing) {
      out.push({ name: name!, attrs: attrsOf(rawAttrs ?? ""), text: "", children: [] })
    } else {
      const close = `</${name}>`
      // Verbs of the same name never nest in what the Worker sends.
      const end = rest.indexOf(close)
      if (end < 0) throw new Error(`unclosed <${name}>`)
      const inner = rest.slice(0, end)
      rest = rest.slice(end + close.length)
      const nested = inner.trim().startsWith("<")
      out.push({ name: name!, attrs: attrsOf(rawAttrs ?? ""), text: nested ? "" : unescape(inner), children: nested ? parseVerbs(inner) : [] })
    }
    rest = rest.trim()
  }
  return out
}
