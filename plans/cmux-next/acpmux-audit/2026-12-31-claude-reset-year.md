# Claude weekly resets across New Year

The shared reset parser reads the year Claude reports before the clock.
It infers a year only for month-and-day hints. The existing 32-day bound
still applies. This adds no provider request, timer, disk access or RPC.

The fake desktop chat receives both forms of the weekly limit and checks
that each hold recognizes the reset before releasing the queued messages.
