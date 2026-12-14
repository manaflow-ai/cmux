import { cmux, ForEach, Row, section, signal, VStack } from "cmux-extension-sdk"

const [items] = signal(["Write the spec", "Review the open pull requests", "Reply to the design thread"])

export const renderSection = section(() =>
  VStack([
    ForEach({ items, key: (title) => title }, (title) =>
      Row({ title: () => title(), symbol: "circle" }).onTap(() => cmux.toast({ title: title(), tone: "success" }))
    ),
  ])
)
