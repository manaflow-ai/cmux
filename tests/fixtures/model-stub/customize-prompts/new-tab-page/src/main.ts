import { Button, cmux, newTab, Panel, Row, Text, VStack } from "cmux-extension-sdk"

export const renderNewTab = newTab(() =>
  VStack({ spacing: 12 }, [
    Panel([Text("Good morning").font("largeTitle").weight("semibold")]),
    Panel({ title: "Today's priorities" }, [
      Row({ title: "Ship the release", symbol: "1.circle" }),
      Row({ title: "Review the design", symbol: "2.circle" }),
      Row({ title: "Plan next week", symbol: "3.circle" }),
    ]),
    Button("Start the day", () => cmux.toast({ title: "Let's go", tone: "success" })),
  ])
)
