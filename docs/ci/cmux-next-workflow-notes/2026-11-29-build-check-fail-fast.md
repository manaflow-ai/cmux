# 2026-11-29-build-check-fail-fast

In `.github/workflows/cmux-next.yml`, above the line `- name: Merge the head onto the live base`.

Leo, 2026-11-27: "shouldn't a build check fail beforehand fast like fast-fail is useful ci all stuff" (cmux#51044: the checkout's merge commit was 73 min behind the base).
