# Terminal latency over the link (2026-12-11)

Branch `aziz/ios-terminal-latency`. What typing, a page of an editor, a flood and a ^C cost a
phone's terminal on good and bad links, where the time goes, and what one deflate stream over
the terminal's lines changes (PROTOCOL.md "Terminal output on the link").

## What a terminal sends today

- **Up.** A key is a `send` request on its own `daemon` channel on the link's input lane
  (PROTOCOL.md "Lanes"). It never waits for the reply to the key before it (up to 64
  unanswered). Nothing here changes it.
- **Down.** The terminal's attach channel is a bulk channel on the link's main stream, beside
  every chat, the Mac's events and files. Each PTY read is one `output` line: the bytes in base64
  inside JSON, 1.34 times what the terminal wrote, uncompressed. The per-message envelope
  (`compression: "deflate"`) starts at 16 KiB, and a read is at most 4 KiB.

## The bytes

Recorded terminal output (60 x 45, `script`), as the link would carry it:

| Output | PTY bytes | Lines today | One deflate stream | Fewer bytes |
| --- | --- | --- | --- | --- |
| A coloured `git diff` | 17,989 | 24,206 | 8,813 | 2.7x |
| `git log --stat --color` | 107,564 | 144,622 | 53,086 | 2.7x |
| `less` paging a file | 2,944 | 3,970 | 2,169 | 1.8x |
| `ls -laR` | 80,895 | 108,752 | 19,071 | 5.7x |
| vim paging 40 screens of a source file | 120,921 | 162,568 | 50,907 | 3.2x |

The real daemon, one PTY surface of 200 x 50, attached as the phone attaches (cmux-tui-core
`attach_mode_bench`, 10 s a workload; "Deflate" is the same lines through one deflate stream at
the fast level with a sync flush per message, which is this change's encoding):

| Workload | Mode | s | Wire KB/s | Deflate KB/s | Msgs/s | Msg p50 B | Msg p95 B | Apply CPU ms/s | Attach KB | Events |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| idle-shell | bytes | 60 | 0.0 | 0.0 | 0.0 | 0 | 0 | 0.00 | 0.9 |  |
| yes-flood | bytes | 10 | 24895.9 | 294.6 | 498.1 | 44409 | 87425 | 83.54 | 340.4 | output 3997, scroll-changed 984 |
| build-log | bytes | 10 | 33.1 | 7.9 | 197.4 | 257 | 269 | 2.71 | 0.9 | output 1000, scroll-changed 974 |
| tui-repaint | bytes | 10 | 433.9 | 20.6 | 37.9 | 14453 | 14453 | 1.97 | 0.9 | output 379, colors-changed 1 |
| tui-diff | bytes | 10 | 29.1 | 1.5 | 30.1 | 925 | 925 | 0.27 | 0.9 | output 301, colors-changed 1 |
| slow-shell | bytes | 10 | 0.1 | 0.0 | 0.5 | 105 | 105 | 0.01 | 0.9 | output 5 |
| keypress-echo | bytes | 10 | 0.2 | 0.0 | 4.0 | 45 | 45 | 0.02 | 0.9 | output 40 |
| yes-head-5m | bytes | 10 | 1003.3 | 8.4 | 69.3 | 9437 | 49193 | 183.21 | 0.9 | output 565, scroll-changed 128 |
| tui-repaint-80x24 | bytes | 10 | 93.8 | 3.5 | 30.1 | 3125 | 3125 | 3.61 | 0.7 | output 300, colors-changed 1 |
| keypress-1hz | bytes | 10 | 0.0 | 0.0 | 1.0 | 45 | 45 | 0.01 | 0.9 | output 10 |

A TUI that repaints every row is 434 KB/s of lines and 21 KB/s deflated; a build log 33 and
8 KB/s; `yes` 24.9 MB/s and 0.3 MB/s. The daemon's own key to `output` time is 4 ms (p50) and
11 ms (p95) of 40 keys.

## The link bench

`cargo run --release -p cmux-mobile-link --features testing --example link_term_bench`, driven by
`rust/scripts/term-bench-matrix.sh` (fleet Linux, `RUNS=3`): a real WireGuard link in one process
(fake signaling, loopback TURN, the tunnels' own underlays), shaped as `link_flood_bench` shapes
it. The Mac side writes what the daemon writes (`output` lines of at most 4 KiB reads). The phone
types 80 keys at 10 a second, pages 24 full screens (45 rows of source with colours and cursor
moves) at 2 a second, asks for 512 KB of log lines and waits for the prompt after them, then
starts an endless flood and sends ^C after 2 s. A time is from the key leaving the phone until the
last byte it caused is read (and inflated) there: the link's share of key to paint. "Chat" is
140 KB/s of bytes that do not compress on the main stream, the chat traffic measured on a real
Mac. "Own stream" puts the terminal's channel on a second TCP stream of the tunnel (the input
lane's, for the measurement), away from the chat. Each cell is the median of 3 runs; the last
column has every run.

| Link | Terminal's lines | Idle ping ms | Echo ms p50 / p95 / p99 | Page redraw ms p50 / p95 / max | 512 KB flood to prompt, s | ^C to prompt, s | Chat delivered KB/s | Each run: redraw p50 ms / flood s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Wi-Fi (6 ms) | text, main stream (today) | 8 | 8 / 8 / 9 | 9 / 12 / 12 | 0.1 | 0.0 | 0 | 9 9 9 / 0.1 0.1 0.1 |
| Wi-Fi (6 ms) | deflate stream, main stream | 8 | 8 / 9 / 10 | 9 / 9 / 10 | 0.1 | 0.0 | 0 | 9 9 9 / 0.1 0.1 0.1 |
| Wi-Fi, chat beside it | text, main stream (today) | 8 | 8 / 9 / 10 | 8 / 9 / 9 | 0.1 | 0.0 | 140 | 8 8 8 / 0.1 0.1 0.1 |
| Wi-Fi, chat beside it | deflate stream, main stream | 9 | 8 / 10 / 11 | 9 / 9 / 9 | 0.1 | 0.0 | 140 | 9 9 8 / 0.1 0.1 0.1 |
| Cellular (60 ms, 8 Mbit) | text, main stream (today) | 65 | 65 / 65 / 66 | 75 / 78 / 80 | 1.2 | 0.4 | 0 | 75 75 75 / 1.2 1.2 1.2 |
| Cellular (60 ms, 8 Mbit) | deflate stream, main stream | 65 | 65 / 66 / 66 | 68 / 69 / 71 | 0.6 | 0.4 | 0 | 68 68 68 / 0.6 0.6 0.6 |
| Cellular, chat beside it | text, main stream (today) | 65 | 65 / 78 / 80 | 74 / 76 / 76 | 1.0 | 0.4 | 140 | 74 74 74 / 1.0 1.0 1.1 |
| Cellular, chat beside it | deflate stream, main stream | 65 | 65 / 78 / 80 | 67 / 69 / 69 | 0.5 | 0.4 | 140 | 67 67 67 / 0.4 0.5 0.5 |
| Cellular, chat beside it | text, own stream | 66 | 65 / 66 / 67 | 75 / 79 / 79 | 1.2 | 0.5 | 140 | 75 75 75 / 1.2 1.2 1.2 |
| Cellular, chat beside it | deflate stream, own stream | 65 | 64 / 66 / 67 | 67 / 69 / 71 | 0.6 | 0.4 | 140 | 67 67 67 / 0.6 0.6 0.6 |
| TLS relay (300 ms, 1.5 Mbit) | text, main stream (today) | 303 | 302 / 304 / 304 | 358 / 370 / 373 | 5.5 | 2.2 | 0 | 358 358 358 / 5.5 5.5 5.5 |
| TLS relay (300 ms, 1.5 Mbit) | deflate stream, main stream | 302 | 302 / 304 / 304 | 320 / 322 / 323 | 2.6 | 7.5 | 0 | 320 320 320 / 2.6 2.6 2.6 |
| TLS relay, chat beside it | text, main stream (today) | 367 | 322 / 342 / 343 | 360 / 373 / 383 | 13.1 | 4.2 | 110 | 358 360 1339 / 13.1 12.9 27.3 |
| TLS relay, chat beside it | deflate stream, main stream | 426 | 322 / 343 / 344 | 343 / 356 / 359 | 8.1 | 7.9 | 128 | 342 343 345 / 8.1 8.1 9.2 |
| TLS relay, chat beside it | text, own stream | 426 | 316 / 329 / 331 | 390 / 399 / 408 | 10.1 | 4.0 | 116 | 386 390 392 / 9.5 10.6 10.1 |
| TLS relay, chat beside it | deflate stream, own stream | 382 | 317 / 329 / 331 | 344 / 352 / 353 | 4.5 | 3.9 | 121 | 344 345 344 / 4.5 4.5 4.4 |
| Measured-bad, nothing else on the link | text, main stream (today) | 70 | 69 / 70 / 70 | 95 / 104 / 105 | 13.9 | 4.7 | 0 | 95 95 95 / 13.9 14.2 13.7 |
| Measured-bad, nothing else on the link | deflate stream, main stream | 70 | 69 / 70 / 71 | 79 / 80 / 81 | 4.2 | 6.4 | 0 | 79 79 78 / 5.6 4.1 4.2 |
| Measured-bad (65 ms, 1.25 Mbit, chat 140 KB/s) | text, main stream (today) | 100 | 92 / 123 / 126 | 1419 / 2589 / 3070 | 47.9 | 19.5 | 36 | 1419 1340 1574 / 47.9 45.7 56.7 |
| Measured-bad (65 ms, 1.25 Mbit, chat 140 KB/s) | deflate stream, main stream | 100 | 92 / 120 / 123 | 114 / 121 / 121 | 7.4 | 8.8 | 126 | 112 114 114 / 7.4 7.4 7.4 |
| Measured-bad (65 ms, 1.25 Mbit, chat 140 KB/s) | text, own stream | 100 | 88 / 103 / 105 | 270 / 655 / 712 | 13.0 | 5.9 | 50 | 450 251 270 / 12.8 13.0 14.9 |
| Measured-bad (65 ms, 1.25 Mbit, chat 140 KB/s) | deflate stream, own stream | 100 | 92 / 104 / 107 | 95 / 104 / 106 | 5.6 | 8.2 | 94 | 90 95 98 / 5.6 5.8 5.3 |
| Measured-bad with 2% loss | text, main stream (today) | 1087 | 3839 / 8055 / 11294 | 8709 / 10149 / 10650 | 73.9 | 26.6 | 19 | 8709 2765 9394 / 53.4 73.9 93.3 |
| Measured-bad with 2% loss | deflate stream, main stream | 993 | 4204 / 4900 / 5438 | 1856 / 3039 / 3084 | 33.2 | 39.8 | 31 | 1587 1856 2104 / 22.5 33.2 42.7 |
| Measured-bad with 2% loss | text, own stream | 1004 | 104 / 327 / 377 | 408 / 647 / 692 | 12.5 | 5.8 | 24 | 408 403 410 / 13.1 10.1 12.5 |
| Measured-bad with 2% loss | deflate stream, own stream | 1114 | 115 / 324 / 334 | 120 / 422 / 452 | 4.7 | 4.5 | 31 | 120 97 130 / 5.3 4.7 4.6 |

## Reading it

1. **Typing is the link's round trip, before and after.** Echo p50 equals the idle ping in every
   cell without loss: 8 ms on Wi-Fi, 65 ms on cellular, 303 ms on the TLS relay. The echo's bytes
   (66 on the link today, 34 in the stream) were never the cost, and nothing short of showing
   the key before the Mac answers removes a round trip (not built: everything the phone's
   terminal shows is what the Mac sent).
2. **A page of an editor is 4,722 bytes today and 1,617 in the stream.** On the measured-bad link
   beside a streaming chat that is 1.3 to 1.6 s a page today (p95 2.6 s) and 0.11 s in the stream:
   the terminal's lines and the chat together no longer exceed the link. The chat is better off
   too (36 KB/s delivered beside today's terminal, 126 KB/s beside the stream).
3. **A flood ends sooner by the ratio of the bytes:** 512 KB of log to the prompt in 47.9 s today
   and 7.4 s in the stream on the measured-bad link; 13.9 and 4.2 s with nothing else on it;
   5.5 and 2.6 s on the TLS relay.
4. **^C is not fixed by this, and it is the worst number here.** The prompt after ^C waits for
   what was already queued towards the phone (the channel's 256 KiB queue, the stream's queue and
   its TCP buffers). Text against stream, median of 3: TLS relay 2.2 and 7.5 s; measured-bad
   quiet 4.7 and 6.4 s; measured-bad with the chat 19.5 and 8.8 s; with 2% loss 26.6 and 39.8 s.
   The stream does not shrink that queue in bytes, so it is no better on average, and single
   runs differ by 3x (the TLS relay's stream runs were 2.3, 7.5 and 7.6 s; six later runs of the
   same cell alone on the host were all 2.2 to 2.4 s, so part of the spread is the bench host
   under three cells at once). Bounding it needs the Mac to drop what a viewer has not read and
   send the current screen instead. Not built here.
5. **With loss on the main stream, even the echo waits.** Measured-bad with 2% loss and the chat:
   echo p50 3.8 s today and 4.2 s in the stream, because the echo is behind the chat's bytes in
   one TCP stream that is resending. On a stream of its own it is 0.10 s (text) and 0.12 s
   (stream), and a page 0.41 s and 0.12 s. That is the terminal lane (its own PR, on top of the
   chat and body lanes); this change is independent of it and the two add up.
6. **Lines batched several to a link message change nothing** (TLS relay, 1 against 4 lines a
   message: 5.9 and 5.9 s text, 2.7 and 2.7 s stream).

## Correctness

- 200 random streams of random messages (terminal-like lines, bytes that do not compress, empty,
  longer than a frame) cut at random places read back byte for byte, each message whole as soon
  as its own frames arrived. This test found a real fault while the change was written: a
  compressor that ran out of room mid-message did not flush, so the end of a message waited
  inside it for the next message.
- The same over a real link beside a channel that did not ask (it gets text).
- A frame over 1 MiB, one that inflates past 4 MiB, and garbage are refused; the channel closes.
- The host frames per `args`: `deflate-stream`, `deflate` (envelopes, unchanged) or text.

## Not measured

- Nothing here ran in the app: no simulator on this Mac, and the fleet pair step did not start in
  time. The phone's parse and draw time is not in these numbers (`verify/terminal-flood.md` has
  the phone's side of a flood).
- No real phone and no real network; the shaped link has no jitter beyond what its queue makes.
