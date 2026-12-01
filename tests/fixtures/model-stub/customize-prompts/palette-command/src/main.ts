import { command } from "cmux-extension-sdk"

export const note = command(async (args: { done?: string[] }, { cmux }) => {
  const done = args.done ?? []
  const note = done.length ? `Done: ${done.join("; ")}` : "Done: nothing yet"
  await cmux.toast({ title: "Stand-up", message: note, tone: "success" })
  return { note }
})
