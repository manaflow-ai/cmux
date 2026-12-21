# nightly.yml, the nightly-next deltas jobs: note moved out of the workflow

RFD 0217, the signer only signs: the post-feed deltas in three jobs. The keyless half (the feed check, the DMG read, BinaryDelta) runs on the nightly build pool; the signer only signs what it hands over; a Linux job uploads.
