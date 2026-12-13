The fallback for publish's "Request the Cloud VM image roll": only when that dispatch failed, after the
read-back of the same commit manifests point-machine-channel reads. The roll's plan decides whether the
build changes what the image carries; its concurrency keeps one roll running and replaces a waiting one.
It also asks for a push whose tree another run already published (publish skipped, adopt-commit-manifest
wrote or found this commit's manifest): 2026-11-28 10:21-11:20Z every feat-cmux-next window run reused a
tree its PR run had published, so no roll was asked for after 09:00Z and production's image fell 39
commits behind (run 46137991047: tree preflight ready, publish and both roll requests skipped).
