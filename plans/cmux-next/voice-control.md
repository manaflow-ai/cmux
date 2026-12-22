# Voice control on iPhone

Chief's voice mode moves around the app like a phone call you give directions to. It listens, understands and
does; it never speaks. What it heard and did shows on a bar at the top of the screen.

It is off by default behind the developer switch `features.voiceControl`, in Debug and Demo builds only, as every
microphone use in this app is (`VoiceBuild`).

## Path of a sentence

1. `MicrophoneVoiceListener` records with the `.record` audio session, which cannot play sound, at 16 kHz mono.
   Sound stays in memory.
2. `ParakeetSpeechModel` turns it into text on the phone. Nothing is sent anywhere.
3. `cmux-voice-command` (Rust, through `voice_command_resolve`) matches the text against what the screen offers
   now: the commands and the names of the workspaces, tabs, settings, Macs and conversations there. The answer is
   one command, a short choice, a refusal, or nothing.
4. `VoiceControl` checks the answer against the allowlist again and hands it to `ShellVoiceNavigator`, which calls
   the app's own navigation.

When it is offline, or the model or the microphone does not start, the bar says why and `VoiceControl` tries again by
itself, waiting longer each time, for about five minutes. There is no button for it. Only a denied microphone waits
for the person, with a button to iOS Settings.

New speech cuts off whatever is being said or done. The background, the app lock, a phone call and Chief's own
calls hold it.

How a sentence is read:

- A thing's own name counts a little more than its search words, so "open terminal settings" is the Terminal page
  and not a row that lists "terminal". Two equally good names are a question, never a guess.
- "Open cmux and show the last tab" is two commands. If either half is refused, neither runs.
- "Scroll to transport" stays on the page: in a chat or a terminal it looks for the words there and says when they
  are not there. "Open" is the word that goes to another place.

The bar takes its own strip at the top: the app's bars, titles and full-height sheets move below it. A page with
words typed on it stays open until a finger closes it, so voice never loses a draft.

## What it may do

`VoiceCommand` is the whole list, a closed enum: open, show, search and scroll. A new case fails
`VoiceAllowlistTests` until the list there is changed too. The matcher only ever sees these commands, and the
navigator can only perform them, so a misheard word cannot reach anything else.

Refused, with the word shown on the bar: closing workspaces or tabs, deleting, renaming, moving, stopping agents,
sending, replying, approving, merging, running, signing out, pairing, resetting. "Turn on haptic feedback" opens
Settings at that row and leaves it for a finger. A question on screen (an alert, a sheet that must be answered) is
never answered or put away.

Three commands do create or remember something, because they were asked for: a new tab (terminal, browser or agent,
always after asking which when the kind was not said), the Mac filter and the Feed filter.

Settings are listed from the Settings search index plus each Mac's own pages (`SettingsPlaces`), so a setting added
to search is reachable by voice with no more code. Scrolling, Back and putting a sheet away work on any screen.

Left to touch: anything that is itself an edit (choosing a workspace's icon, moving a tab, editing Chief's name,
customizing terminal keys), the pages the app hides for now (Screens, Panes, Cloud, Automations), and pickers that
ask for a permission.

## The speech model

**Parakeet Ultra 0.6B on the phone, through FluidAudio 0.18.8 on the Neural Engine**, with Parakeet TDT v3 when a
phone's Neural Engine cannot load Ultra, and Silero VAD for when speech starts and stops.

Measured 2026-12-21 on an Apple M5 Max Mac, not on an iPhone: 60 commands in two synthetic voices, clean and with
noise at 10 dB, and 100 LibriSpeech clips. "Right command" is the share of clips whose text led to the right one of
the 60. Latency is from the end of the sound to the text, the model warm. The Mac was busy, so latencies are high.

| Model | Right command, clean / noisy | Exact text, clean / noisy | LibriSpeech errors | Latency p50 / p95 | Download |
|---|---|---|---|---|---|
| **Parakeet Ultra 0.6B** (Core ML) | 99 / 93 % | 89 / 70 % | 1.45 % | 47 / 55 ms | 632 MB |
| Parakeet TDT v3 0.6B (Core ML) | 99 / 85 % | 91 / 62 % | 1.52 % | 52 / 70 ms | 483 MB |
| Parakeet Unified, 320 ms streaming (Core ML) | 98 / 86 % | 78 / 55 % | 2.09 % | 26 / 85 ms | 608 MB |
| Parakeet EOU 120M, 320 ms streaming (Core ML) | 97 / 65 % | 63 / 33 % | 3.61 % | 8 / 16 ms | 224 MB |
| Whisper large-v3-turbo (GPU) | 100 / 93 % | 87 / 70 % | 1.71 % | 126 / 156 ms | 1614 MB |
| Whisper small.en (GPU) | 98 / 89 % | 79 / 61 % | 2.85 % | 45 / 66 ms | 481 MB |
| Whisper base.en (GPU) | 97 / 84 % | 69 / 50 % | 3.86 % | 19 / 31 ms | 144 MB |
| Moonshine base (CPU) | 97 / 82 % | 73 / 40 % | 3.10 % | 26 / 47 ms | 141 MB |
| Moonshine medium, streaming (CPU) | 98 / 73 % | 79 / 43 % | 2.66 % | 95 / 252 ms | 271 MB |

One clip is 0.8 points, so Ultra and Whisper turbo are tied on accuracy; Ultra is faster and a third of the size.

**The wait is the end of the sentence, not the model.** With 0.25 s of quiet as the end, the sentence ends 680 ms
(p50) after the last word and reading it takes about 50 ms more. With other people talking nearby the detector
never hears quiet, so words that stand still for a second end the sentence too (1015 ms p50).

**On the phone, not on the Mac.** Hosting the model on the Mac would save some tens of milliseconds of reading and
spend as much on the network, and voice would stop working whenever the Mac is out of reach.

Not measured: speed, memory, heat and battery on an iPhone; real voices, accents and Bluetooth microphones; the
oldest phones (a sibling model does not load on A16, hence the fallback to v3).
