# Chat states with history

Tours that put a chat with real-looking history into its loading and loaded
states, the same on every run, so a change to either state can be shown before
and after on two builds (`tour.py`'s `history` and `hold`).

    cargo build -p acpmux                       # in cmux-tui: the debug acpmux, which has the hold
    python3 scripts/cmux-next/media/tour.py --app "<DEV app>" --acpmux cmux-tui/target/debug/acpmux \
        --out /tmp/chat-states scripts/cmux-next/media/chat-states/chat-history-loading.json

`chat-history-loading.json`: a saved chat of 40 turns opened while its history
is held (loading), let in (loaded), then the app quit and reopened with it held
again (the reopened chat before it loads) and let in. `composer-motion.json`:
the loaded chat's composer gains and loses lines and an attachment, recorded
frame by frame. Each run writes `shots/` and `capture.mov` or `frames/`.

Two run with the app's own release acpmux (no `--acpmux`, no hold):
`chat-history-relaunch.json` opens the 40-turn chat, quits and reopens it, and
`chat-history-grown.json` grows the saved chat to 80 turns while the app is
closed (`grow`), so the reopened app shows its saved copy at 40 turns before the
live chat at 80. Chats open with `agent.openSessionTab`: a session link
(`link.open`) asks the person first, and synthetic input may only cancel that.

These are not in `tours/`: the media job runs those with the app's release
acpmux, which has no hold.
