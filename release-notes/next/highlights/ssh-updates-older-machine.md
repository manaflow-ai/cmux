title: SSH connects to machines running an older cmux
category: fixed
docs: https://cmux.com/docs/next/remote

`cmux ssh` updates an older cmux on the machine and then connects, even when that machine already has a cmux session open. The open session keeps running.
