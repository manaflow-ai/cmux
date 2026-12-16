# Shipped Mac apps against this build, before the channel moves

The two steps in the publish job ("Judge this commit against the shipped Mac apps" and "Link the shipped Mac apps with this build") check this build against the Mac apps people already have (cmuxterm-hq RFD 0247).

**Judge this commit against the shipped Mac apps** (Building row 1). Every NIGHTLY and stable Mac app still served talks to the Cloud machine's agent pane relay. This commit is judged as the server against each of them, with the channel's current commit as the base. The job summary names each refused build and the method or key. The point step reads this verdict and holds the channel on a refusal (it stays where it is). It is its own step, so every run shows the check ran.

**Link the shipped Mac apps with this build** (Building row "Mac<->cloud runtime pairs"). This is the same window at runtime. Each shipped Mac build's acpmux daemon adds this build's acpmux as a machine over loopback WebSocket. This build's Mac side adds the running channel's build. A pair that does not reach connected holds the channel; the point step reads the verdict from `CLOUD_CHANNEL_PAIRS_RESULT`. A shipped build with no published binary is red in the summary, not a hold.
