import { Button, ForEach, Panel, pane, Row, signal, Text, VStack } from "cmux-extension-sdk"

type Message = { subject: string; sender: string; body: string }

const [messages] = signal<Message[]>([
  { subject: "Welcome to cmux", sender: "The cmux team", body: "Thanks for trying cmux. Open a tab and start an agent." },
  { subject: "Lunch on Friday?", sender: "Sam", body: "There is a new place around the corner. Noon works?" },
  { subject: "Design review notes", sender: "Alex", body: "The notes from today's review are in the shared folder." },
])
const [picked, setPicked] = signal<Message | null>(null)

export const renderPane = pane(() =>
  VStack([
    () => {
      const message = picked()
      if (message) {
        return Panel({ title: message.subject }, [
          Text(message.subject).font("title2").weight("semibold"),
          Text(`From ${message.sender}`).color("secondary"),
          Text(message.body),
          Button("Back", () => setPicked(null)),
        ])
      }
      return Panel({ title: "Inbox" }, [
        ForEach({ items: messages, key: (m) => m.subject }, (message) =>
          Row({ title: () => message().subject, subtitle: () => message().sender, symbol: "envelope" }).onTap(() =>
            setPicked(message())
          )
        ),
      ])
    },
  ])
)
