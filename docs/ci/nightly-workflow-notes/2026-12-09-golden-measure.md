# nightly.yml: golden-measure

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `build-nightly-app`, before `- name: "Shadow: compare with the golden Release compile"`.

Measurement only: is this fresh build byte-identical to the golden compile of the same commit? Changes nothing.
