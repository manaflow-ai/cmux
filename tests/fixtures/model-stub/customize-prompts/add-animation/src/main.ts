import { Button, HStack, Icon, Particles, section, signal, Text, VStack, ZStack } from "cmux-extension-sdk"

const [streak, setStreak] = signal(3)
const [burst, setBurst] = signal(0)

export const renderSection = section(() =>
  ZStack([
    VStack([
      HStack([
        Text(streak).font("largeTitle").weight("bold").contentTransition("numericText").animation("bouncy"),
        Icon("star.fill").loop({ effect: "pulse" }),
      ]),
      Button("Celebrate", () => {
        setStreak((n) => n + 1)
        setBurst((n) => n + 1)
      }),
    ]),
    Particles({ preset: "confetti", burst }),
  ])
)
