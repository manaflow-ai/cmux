# nightly.yml: rc-too-a-cmux-next-rc-runs-the-same-lice

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

rc/** too: a cmux NEXT RC runs the same license check, and without ghostty-next it fails
"ghostty-next/build.zig.zon: missing" after Apple accepted the build (run 48045073524). A classic
rc/** branch (from main) has no ghostty-next gitlink, so the step skips there.
