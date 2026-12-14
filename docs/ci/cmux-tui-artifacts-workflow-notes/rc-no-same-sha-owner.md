# tree-preflight: an RC never defers to a same-sha owner

RC_NO_SAME_SHA_OWNER: an RC ref (rc/**, rc-dry/**) never defers to another branch's run of its commit: that
run builds arm64-only and its write-once commit manifest would leave the RC without x86_64.
